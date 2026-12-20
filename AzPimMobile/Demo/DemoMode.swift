import AzPimCore
import SwiftData
import UserNotifications

/// Demo mode (App Store review, Guideline 2.1: usable without a Microsoft tenant), opened from onboarding with « Try
/// the demo ». The app runs on fictional data (`DemoFixtures`: the Contoso sample tenant) in an in-memory store, against
/// the demo tenant (`DemoPIMBackend`) plugged into the store's own seams (`tokenProvider`, `makeSources`): activation,
/// deactivation, Extend and History run their real paths, offline. Nothing reaches Microsoft, MSAL or the Keychain, the
/// persistent store is never opened, no notification is scheduled and the duration and ticket memories stay in memory.
/// The Live Activity and the widgets' App Group snapshot are left alone (`MobileSession.demoServices`).
/// The Debug screens (`MobileDemo`, `AZPIM_DEMO`) are built here too.
@MainActor
enum DemoMode {
    struct Environment {
        let container: ModelContainer
        let accounts: AccountService
        let store: RoleStore
    }

    /// `signedIn` false: no account (onboarding). `activeRoles` false: no role active (the panel's empty dial).
    /// `provisioningDelay`: how long an activation takes in the demo tenant.
    static func makeEnvironment(signedIn: Bool = true, activeRoles: Bool = true,
                                provisioningDelay: Duration = .milliseconds(1500)) -> Environment? {
        guard let container = try? AzPimStore.makeContainer(inMemory: true) else { return nil }
        let context = container.mainContext
        if signedIn {
            (try? AzPimStore.settings(in: context))?.onboardingCompleted = true
            DemoFixtures.add(context: context, azureCLI: false)
            // Policies known, as after a refresh: the Activation Sheet asks for a ticket on Security Reader only.
            for role in (try? context.fetch(FetchDescriptor<EligibleRole>())) ?? [] {
                role.policy = RolePolicy(maxDuration: "PT8H", requiresTicket: role.roleName == "Security Reader")
            }
            if !activeRoles {
                for assignment in (try? context.fetch(FetchDescriptor<ActiveAssignment>())) ?? [] { context.delete(assignment) }
            }
        }
        try? context.save()
        let accounts = AccountService(context: context)
        let notifications = NotificationScheduler(center: SilentNotificationCenter())
        let store = RoleStore(context: context, accounts: accounts, notifications: notifications)
        store.durationMemory = .inMemory()
        store.ticketMemory = .inMemory()
        store.extendJournal = .inMemory()
        store.loadTimes = .inMemory()
        store.descriptions = RoleDescriptions(url: nil)
        // The demo account's sources never ask for a token; the provider refuses if anything did.
        store.tokenProvider = { _ in DemoTokenProvider() }
        let account = (try? context.fetch(FetchDescriptor<Account>()))?.first
        let tenant = account.map { DemoPIMBackend.mirroring($0, provisioningDelay: provisioningDelay) }
            ?? DemoPIMBackend(eligibilities: [], provisioningDelay: provisioningDelay)
        store.makeSources = { _, _, _ in tenant.sources() }
        return Environment(container: container, accounts: accounts, store: store)
    }
}

/// The notification center of the demo: schedules nothing, and never takes the system center's delegate from the
/// user's scheduler.
struct SilentNotificationCenter: NotificationCenterClient {
    @MainActor func setUp(delegate: any UNUserNotificationCenterDelegate, categories: Set<UNNotificationCategory>) {}
    func pendingIdentifiers() async -> [String] { [] }
    func removePending(withIdentifiers ids: [String]) {}
    func removeDelivered(withIdentifiers ids: [String]) {}
    func add(_ notification: LocalNotification) async {}
    func isAuthorized() async -> Bool { false }
}
