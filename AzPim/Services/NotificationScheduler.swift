import AzPimCore
import Foundation
import os
import UserNotifications

/// A local notification as plain values: a `UNNotificationRequest` is built only where it is added (Swift 6.1 rejects
/// sending one across actors).
struct LocalNotification: Sendable, Equatable {
    var id: String
    var title: String
    var body: String
    var sound = false
    var category: String?
    var roleId: String?
    /// Seconds from now; nil delivers at once.
    var delay: TimeInterval?
}

/// The notification center the scheduler talks to (faked in tests).
protocol NotificationCenterClient: Sendable {
    @MainActor func setUp(delegate: any UNUserNotificationCenterDelegate, categories: Set<UNNotificationCategory>)
    func pendingIdentifiers() async -> [String]
    func removePending(withIdentifiers ids: [String])
    func removeDelivered(withIdentifiers ids: [String])
    /// Throws when the system refuses it (notifications not allowed, limit reached).
    func add(_ notification: LocalNotification) async throws
    /// The user lets AzPim post alerts (authorized or provisional, alerts enabled).
    func isAuthorized() async -> Bool
}

/// `UNUserNotificationCenter.current()`, read on each call: the center itself never crosses actors.
struct SystemNotificationCenter: NotificationCenterClient {
    @MainActor func setUp(delegate: any UNUserNotificationCenterDelegate, categories: Set<UNNotificationCategory>) {
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        center.setNotificationCategories(categories)
    }

    func pendingIdentifiers() async -> [String] {
        await withCheckedContinuation { done in
            UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
                done.resume(returning: requests.map(\.identifier))
            }
        }
    }

    func removePending(withIdentifiers ids: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    func removeDelivered(withIdentifiers ids: [String]) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }

    func add(_ notification: LocalNotification) async throws {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        if notification.sound { content.sound = .default }
        if let category = notification.category { content.categoryIdentifier = category }
        if let roleId = notification.roleId { content.userInfo = [NotificationScheduler.roleKey: roleId] }
        let trigger = notification.delay.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }
        let request = UNNotificationRequest(identifier: notification.id, content: content, trigger: trigger)
        try await UNUserNotificationCenter.current().add(request)
    }

    func isAuthorized() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        // Allowed but with banners and Notification Center off: nothing would be seen.
        return [.authorized, .provisional].contains(settings.authorizationStatus) && settings.alertSetting == .enabled
    }
}

/// Expiry Notification (T3.9, T4.1): one local notification per activation, `lead` minutes before its end,
/// with Extend / Dismiss actions. The eligible role id travels in `userInfo`: assignment rows are recreated on
/// every refresh and their instance id changes after an extension.
@MainActor
final class NotificationScheduler: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let category = "EXPIRY"
    nonisolated static let extendAction = "EXTEND"
    nonisolated static let dismissAction = "DISMISS"
    nonisolated static let prefix = "expiry-"
    nonisolated static let roleKey = "eligibleRoleId"
    /// Results of an action (activation, favorite run): never removed by `reschedule`, which only owns `prefix`.
    nonisolated static let resultPrefix = "result-"
    /// iPhone: Extend opens AzPim and runs there. In the background its time is not guaranteed: an Extend deactivates,
    /// then re-activates with waits of 3, 6 and 12 s while Azure still reports the old activation, plus a policy read,
    /// up to four activation requests and a refresh (`RoleStore.reactivate`): iOS gives a notification action launched
    /// in the background a limited time it does not specify. Suspended between its two halves, an Extend would leave the
    /// role deactivated.
    /// The token is not what decides: MSAL's cache is readable while the iPhone is locked (`MSIDKeychainTokenCache.m`
    /// in IdentityCore 2.17.1 stores items `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`), and the action already
    /// requires an unlocked device. Mac: runs where it is, the app is not suspended.
    #if os(iOS)
    nonisolated static let extendOpensApp = true
    #else
    nonisolated static let extendOpensApp = false
    #endif
    nonisolated private static let log = Logger(subsystem: "fr.vincentlauriat.azpim", category: "Notifications")
    private let center: any NotificationCenterClient
    private var hasRescheduled = false
    /// Opens the app on the notification's role (eligible role id, nil for follow-ups).
    var onOpen: ((String?) -> Void)?
    /// Runs the extension and returns the follow-up text.
    var onExtend: ((String) async -> String)?

    init(center: any NotificationCenterClient = SystemNotificationCenter()) {
        self.center = center
        super.init()
        let extend = UNNotificationAction(identifier: Self.extendAction, title: String(localized: "Extend"),
                                          options: Self.extendOptions(opensApp: Self.extendOpensApp))
        let dismiss = UNNotificationAction(identifier: Self.dismissAction, title: String(localized: "Dismiss"), options: [.destructive])
        center.setUp(delegate: self, categories: [UNNotificationCategory(identifier: Self.category, actions: [extend, dismiss],
                                                                         intentIdentifiers: [])])
    }

    /// Changes privileges: needs an unlocked device (security review I1); `opensApp` brings AzPim to the foreground.
    nonisolated static func extendOptions(opensApp: Bool) -> UNNotificationActionOptions {
        opensApp ? [.authenticationRequired, .foreground] : [.authenticationRequired]
    }

    private struct ReminderPlan {
        let row: ActiveAssignment
        let end: Date
        let fireAt: Date
        let reminder: LocalNotification
    }

    /// Brings the reminders in line with the activations: one already planned as it should be stays, one whose role is no
    /// longer active goes, the others are added (same identifier: the system replaces the old one).
    /// `notifiedAt` holds the planned fire date, written only once the system took the reminder: after a refusal the next
    /// refresh tries again. A date already passed means delivered, or about to be (a reminder due now is planned 1 s
    /// ahead): never posted twice.
    func reschedule(activations: [ActiveAssignment], leadMinutes: Int) async {
        // Decided before any `await`: the rows may be deleted meanwhile (account removed).
        let now = Date.now
        var plans: [ReminderPlan] = []
        var wanted = Set<String>(), kept: [String: Date] = [:]
        for assignment in activations {
            guard let end = assignment.endAt, end > now else { continue }
            let roleId = assignment.eligibleRole?.id
            let id = Self.prefix + (roleId ?? assignment.id)
            wanted.insert(id)
            let planned = assignment.notifiedAt
            var fireAt = end.addingTimeInterval(-Double(leadMinutes) * 60)
            if fireAt <= now {
                // Already inside the lead window (short activation, late launch): notify now, once.
                if let planned, planned <= now { continue }
                fireAt = now
            } else if planned == fireAt {
                kept[id] = fireAt
            }
            let time = end.appFormatted(date: .omitted, time: .shortened), lead = ISODuration.label(Double(leadMinutes) * 60)
            plans.append(ReminderPlan(row: assignment, end: end, fireAt: fireAt, reminder: LocalNotification(
                id: id, title: "\(assignment.displayRoleName) — \(assignment.displayScopeName)",
                body: String(localized: "Expires at \(time) (\(lead))."), sound: true,
                category: roleId == nil ? nil : Self.category, roleId: roleId, delay: max(1, fireAt.timeIntervalSince(now)))))
        }
        let pending = Set(await center.pendingIdentifiers().filter { $0.hasPrefix(Self.prefix) })
        center.removePending(withIdentifiers: pending.subtracting(wanted).sorted())
        // The first pass of a launch writes them all again: the language may have changed since they were planned.
        let refreshTexts = !hasRescheduled
        hasRescheduled = true
        for plan in plans {
            let id = plan.reminder.id
            // Planned as it should be: left alone while it waits, and never posted twice once it fired.
            let planned = kept[id] == plan.fireAt
            if planned && (plan.fireAt <= .now || (!refreshTexts && pending.contains(id))) { continue }
            let accepted = await post(plan.reminder)
            let isCurrent = plan.row.modelContext != nil && !plan.row.isDeleted && plan.row.endAt == plan.end
            if accepted {
                if isCurrent { plan.row.notifiedAt = plan.fireAt }
            } else if isCurrent, plan.row.notifiedAt == nil {
                center.removePending(withIdentifiers: [id])   // a reminder of the activation this one replaced
            }
        }
    }

    /// False when the system refused it; the log holds the error code only.
    private func post(_ notification: LocalNotification) async -> Bool {
        do {
            try await center.add(notification)
            return true
        } catch {
            let code = error as NSError
            Self.log.error("Notification refused: \(code.domain, privacy: .public) \(code.code, privacy: .public)")
            return false
        }
    }

    /// Immediate notification (follow-ups, approval decisions). False when notifications are not allowed (nothing shows).
    @discardableResult
    func notify(title: String, body: String) async -> Bool {
        guard await post(LocalNotification(id: UUID().uuidString, title: title, body: body)) else { return false }
        return await center.isAuthorized()
    }

    /// Result of an action, posted only when notifications are allowed: false when not posted (the caller's inline
    /// status is then the only feedback, never a modal). `roleId`: a tap opens the role. No category: Extend belongs to
    /// the expiry reminder.
    @discardableResult
    func notifyResult(title: String, body: String, roleId: String? = nil) async -> Bool {
        guard await center.isAuthorized() else { return false }
        return await post(LocalNotification(id: Self.resultPrefix + UUID().uuidString, title: title, body: body, roleId: roleId))
    }

    // The completion handler versions, not the async ones: Swift calls the handler of an async method off the main thread,
    // and UIKit then stops the app (tap on a notification, iPhone 2.1).

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler:
                                                @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        let roleId = response.notification.request.content.userInfo[Self.roleKey] as? String
        let title = response.notification.request.content.title
        let handled = MainThreadHandler(call: completionHandler)
        Task { @MainActor in
            await handle(action: action, roleId: roleId, title: title)
            handled.call()
        }
    }

    /// The system's handler: not `Sendable`, called once, on the main actor.
    private struct MainThreadHandler: @unchecked Sendable {
        let call: () -> Void
    }

    private func handle(action: String, roleId: String?, title: String) async {
        switch action {
        case Self.extendAction:
            // Awaited: the system treats the response as handled once its handler is called.
            guard let roleId else { return }
            await extend(roleId: roleId, title: title)
        case Self.dismissAction, UNNotificationDismissActionIdentifier:
            break
        default:
            onOpen?(roleId)
        }
    }

    private func extend(roleId: String, title: String) async {
        guard let onExtend else { return }
        let text = await onExtend(roleId)
        center.removeDelivered(withIdentifiers: [Self.prefix + roleId])
        await notify(title: title, body: text)
    }
}
