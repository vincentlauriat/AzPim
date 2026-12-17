import AzPimCore
import MSAL
import SwiftData
import SwiftUI
import WidgetKit

/// AzPim for iPhone (2.0): the Mac app's store and services (`AzPim/Services`) under a compact SwiftUI UI.
/// Microsoft sign-in only (MSAL with the Microsoft Authenticator broker); no Azure CLI, no Sparkle.
@main
struct AzPimMobileApp: App {
    /// The user's services, or the demo's (« Try the demo »): the store, its accounts, the Live Activity, the widgets'
    /// snapshot (2.0 step 4b) and the navigation. The navigation is owned there, not by the root view: the Control
    /// Center control's intent can run on a cold launch, before any view.
    @State private var session: MobileSession

    init() {
        // The widgets speak the language the app runs in (a pick made in the app or in iOS Settings applies at launch).
        if AppLanguageChoice.shareRunningLanguage() { WidgetCenter.shared.reloadAllTimelines() }
        #if DEBUG
        // Debug screens (`AZPIM_DEMO`): fixture data in memory, nothing sent to Microsoft.
        if let screen = MobileDemo.screen, let demo = MobileDemo.makeEnvironment() {
            let services = MobileSession.demoServices(demo, navigation: MobileDemo.navigation(in: demo.store),
                                                      liveActivity: screen == "liveactivity", widgets: screen == "widgets")
            _session = State(initialValue: MobileSession(services))
            return
        }
        #endif
        let container: ModelContainer
        do {
            container = try AzPimStore.makeContainer()
        } catch {
            // The local store is required; failing silently to memory would lose favorites and history.
            fatalError("AzPim could not open its local store at \(AzPimStore.defaultURL.path): \(error)")
        }
        let accountService = AccountService(context: container.mainContext)
        let notifications = NotificationScheduler()
        let roleStore = RoleStore(context: container.mainContext, accounts: accountService, notifications: notifications)
        // Extend opens the app on iPhone (`NotificationScheduler.extendOpensApp`): the role is shown while it runs, and
        // a cold launch first waits for the launch refresh, as the Live Activity's Extend link does.
        notifications.onExtend = { roleId in
            roleStore.focusedRoleId = roleId
            do {
                try await roleStore.intentReady()
            } catch {
                return (error as? RoleStore.IntentFailure)?.message ?? error.localizedDescription
            }
            return await roleStore.extendFromNotification(eligibleRoleId: roleId)
        }
        notifications.onOpen = { roleId in roleStore.focusedRoleId = roleId }
        // The Live Activity follows every refresh; its Extend button opens the role's detail (`MobileNavigation.openRole`).
        let services = MobileSession.Services(container: container, accounts: accountService, store: roleStore,
                                              liveActivity: LiveActivityController(store: roleStore),
                                              widgetSnapshots: WidgetSnapshotWriter(store: roleStore),
                                              navigation: MobileNavigation())
        _session = State(initialValue: MobileSession(services))
        // Favorites sync with iCloud (the demo's store never syncs: it gets no engine). Back in the foreground, iCloud is
        // asked for news, then pulled.
        #if DEBUG
        // Debug builds leave the user's iCloud alone unless asked (scheme environment AZPIM_SYNC_DEBUG=1).
        let syncStore: UbiquitousFavoriteStore? =
            ProcessInfo.processInfo.environment["AZPIM_SYNC_DEBUG"] == "1" ? UbiquitousFavoriteStore() : nil
        #else
        let syncStore: UbiquitousFavoriteStore? = UbiquitousFavoriteStore()
        #endif
        roleStore.startFavoriteSync(store: syncStore)
        _ = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                                   queue: .main) { _ in
            MainActor.assumeIsolated { roleStore.favoriteSync?.refreshFromCloud() }
        }
        Task { @MainActor in roleStore.start() }
    }

    var body: some Scene {
        WindowGroup {
            let services = session.current
            root(services)
                // A switch to or from the demo rebuilds the views: their selection, sheets and queries were the old store's.
                .id(session.generation)
                // Microsoft Authenticator (broker) and the system web session return through the msauth redirect URI.
                .onOpenURL { url in
                    _ = MSALPublicClientApplication.handleMSALResponse(url, sourceApplication: nil)
                }
                .environment(session)
                .environment(services.accounts)
                .environment(services.store)
                .environment(services.liveActivity)
                .modelContainer(services.container)
        }
    }

    private func root(_ services: MobileSession.Services) -> some View {
        #if DEBUG
        MobileRootView(navigation: services.navigation)
            .task { await MobileDemo.applyOrientation() }
            .task { await MobileDemo.startLiveActivity(services.liveActivity) }
            .overlay { if MobileDemo.screen == "widgets" { WidgetGallery() } }
        #else
        MobileRootView(navigation: services.navigation)
        #endif
    }
}
