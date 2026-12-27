import AzPimCore
import Observation
import SwiftData

/// The services the app runs on: the user's (persistent store, Microsoft sign-in), or the demo's (`DemoMode`), one at
/// a time. « Try the demo » (onboarding) switches to a new demo; « Exit demo » (Settings) drops it, with its in-memory
/// store, and returns to the user's services: onboarding again, nothing of the demo kept. A relaunch never resumes it.
@MainActor
@Observable
final class MobileSession {
    struct Services {
        let container: ModelContainer
        let accounts: AccountService
        let store: RoleStore
        let liveActivity: LiveActivityController
        /// The widgets' App Group snapshot: written from the user's store only (nil for the demo).
        let widgetSnapshots: WidgetSnapshotWriter?
        let navigation: MobileNavigation
    }

    private(set) var current: Services
    /// The demo is running: the Demo strip shows, Settings offers Exit demo instead of the accounts.
    private(set) var isDemo = false
    /// Changes on every switch: the root view is rebuilt (its selection, sheets and queries belong to the old store).
    private(set) var generation = 0
    private let user: Services

    init(_ services: Services) {
        user = services
        current = services
        Self.registerControl(navigation: services.navigation)
    }

    func enterDemo() {
        guard !isDemo, let demo = DemoMode.makeEnvironment() else { return }
        switchTo(Self.demoServices(demo), demo: true)
        Task { @MainActor in demo.store.start() }   // the first refresh reads the demo tenant, then the countdowns run
    }

    func exitDemo() {
        guard isDemo else { return }
        current.store.stop()
        let fresh = Services(container: user.container, accounts: user.accounts, store: user.store,
                             liveActivity: user.liveActivity, widgetSnapshots: user.widgetSnapshots,
                             navigation: MobileNavigation())
        switchTo(fresh, demo: false)
    }

    private func switchTo(_ services: Services, demo: Bool) {
        current = services
        isDemo = demo
        generation += 1
        Self.registerControl(navigation: services.navigation)
    }

    /// A demo environment as app services: no Live Activity and no widget snapshot with fictional roles.
    static func demoServices(_ demo: DemoMode.Environment, navigation: MobileNavigation = MobileNavigation(),
                             liveActivity: Bool = false, widgets: Bool = false) -> Services {
        let controller = LiveActivityController(store: demo.store)
        controller.demoAllowed = liveActivity
        let writer = widgets ? WidgetSnapshotWriter(store: demo.store) : nil
        return Services(container: demo.container, accounts: demo.accounts, store: demo.store, liveActivity: controller,
                        widgetSnapshots: writer, navigation: navigation)
    }

    /// The Control Center control « Run Favorite » opens the favorite chooser; a favorite runs only from its sheet.
    private static func registerControl(navigation: MobileNavigation) {
        OpenFavoritesIntent.handler = { [weak navigation] in navigation?.chooseFavorite() }
    }
}
