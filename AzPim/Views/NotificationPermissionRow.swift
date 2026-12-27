import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// What the system lets AzPim show, as Settings needs it.
enum NotificationPermission: Equatable {
    /// Never asked: on the Mac when onboarding's toggle was off, on iPhone when the first sign-in did not finish.
    case notAsked
    case allowed
    /// Denied, or allowed with banners and Notification Center off: expiry reminders would not be seen.
    case off

    init(status: UNAuthorizationStatus, alerts: UNNotificationSetting) {
        switch status {
        case .notDetermined: self = .notAsked
        case .authorized, .provisional: self = alerts == .enabled ? .allowed : .off
        default: self = .off
        }
    }

    /// Read off the main actor: `UNNotificationSettings` is not `Sendable` (Swift 6.1), only this value crosses.
    static func current() async -> NotificationPermission {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return NotificationPermission(status: settings.authorizationStatus, alerts: settings.alertSetting)
    }
}

/// Settings row for the expiry reminders' permission: onboarding asks only once, and a choice made there was final.
/// Read again whenever the app comes back, since the user may change it in the system's settings meanwhile.
struct NotificationPermissionRow: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(RoleStore.self) private var store
    @State private var permission: NotificationPermission?

    /// `shown`: a fixed state, for the Debug snapshots (their renderer runs no task).
    init(shown: NotificationPermission? = nil) {
        _permission = State(initialValue: shown)
    }

    var body: some View {
        Group {
            switch permission {
            case .notAsked:
                LabeledContent {
                    Button("Allow Notifications", action: ask)
                } label: {
                    Text("Notifications")
                    Text("Not allowed yet: no reminder before an activation expires.")
                }
            case .off:
                LabeledContent {
                    Button("Open Settings", action: openSystemSettings)
                } label: {
                    Text("Notifications")
                    Text("Off for AzPim: no reminder before an activation expires.")
                }
            case .allowed:
                LabeledContent("Notifications") {
                    Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.active)
                }
            case nil:
                // A row, not EmptyView: a list draws nothing for an empty view, and the task below would never run.
                LabeledContent("Notifications") { ProgressView().controlSize(.small) }
            }
        }
        // Read on first appear whatever the phase (a menu bar app's Settings window may open inactive), then on each return.
        .task(id: scenePhase) { if permission == nil || scenePhase != .background { await read() } }
    }

    /// Just allowed (here or in the system's settings): the active roles' reminders are planned at once.
    private func read() async {
        let now = await NotificationPermission.current()
        let granted = now == .allowed && permission != nil && permission != .allowed
        permission = now
        if granted { await store.rescheduleReminders() }
    }

    private func ask() {
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            await read()
        }
    }

    private func openSystemSettings() {
        #if os(iOS)
        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
        #else
        let id = Bundle.main.bundleIdentifier ?? ""
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") else {
            return
        }
        #endif
        openURL(url)
    }
}
