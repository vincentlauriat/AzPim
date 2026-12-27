#if DEBUG
import ActivityKit
import AzPimCore
import SwiftData
import SwiftUI
import UIKit

/// Debug only: `AZPIM_DEMO=<screen>` runs the app on the demo mode's environment (`DemoMode`: the Mac snapshots'
/// fixtures, Microsoft account only, in an in-memory store), so the UI can be checked without a tenant. Nothing reaches
/// Microsoft or the Keychain, and the store is never refreshed (screenshots stay as the fixtures). Unlike the demo
/// opened from onboarding, no Demo strip shows. From the command line:
/// `SIMCTL_CHILD_AZPIM_DEMO=roles xcrun simctl launch <device> fr.vincentlauriat.azpim.ios`.
/// Screens: `roles` (default), `eligible` (scrolled to the eligible roles), `onboarding`, `activate` (Activation
/// Sheet open), `settings`, `history`, `detail` (Contributor selected: its detail, pushed in compact width, in the
/// detail column in regular width), `fold` (Contributor selected and the Activation Sheet open, then the app turns to
/// landscape after 4 s: on a Max that is a real compact → regular size-class change, as unfolding the iPhone Duo).
/// `empty` (no active role: the panel's empty dial).
/// `liveactivity` (the roles screen, and the Live Activity of the activation that ends first: go home or lock to see it;
/// `AZPIM_LIVEACTIVITY_TAP=1` then opens its Extend link).
/// `favorite` (the favorite chooser that the Control Center control « Run Favorite » opens).
/// `widgets` (writes the widgets' snapshot to the App Group, then shows the widgets drawn from it: `WidgetGallery`).
/// `favorites` (the Favorites screen), `favoritedetail` (« Morning deploy » pushed in it), `favoritesempty` (no favorite:
/// the Favorites screen's empty state). `retry` (« Morning deploy » after a run that Azure refused for one role: its
/// « Retry failed roles » button really runs, on the demo tenant).
/// `AZPIM_ORIENTATION=landscape` turns the app to landscape at launch (the regular layout on a Max).
@MainActor
enum MobileDemo {
    static var screen: String? {
        ProcessInfo.processInfo.environment["AZPIM_DEMO"].map { $0.isEmpty || $0 == "1" ? "roles" : $0 }
    }

    /// The demo mode's environment (`DemoMode`), frozen: the screens show the fixtures as they are, never refreshed.
    static func makeEnvironment() -> DemoMode.Environment? {
        guard let screen, let demo = DemoMode.makeEnvironment(signedIn: screen != "onboarding",
                                                             activeRoles: screen != "empty") else { return nil }
        let store = demo.store
        // `favoritesempty`: no favorite, the Favorites tab's empty state.
        if screen == "favoritesempty" {
            for favorite in (try? store.context.fetch(FetchDescriptor<Favorite>())) ?? [] { store.context.delete(favorite) }
            try? store.context.save()
        }
        if screen == "retry" { refuseOneRole(in: store) }
        store.snapshotFrozen = screen != "retry"
        store.snapshotRefreshed(at: .now)
        Task { @MainActor in store.start() }   // the countdown clock (the refresh loop does nothing when frozen)
        return demo
    }

    /// The selection and sheets of the screen asked for.
    static func navigation(in store: RoleStore) -> MobileNavigation {
        guard screen != nil else { return MobileNavigation() }   // no demo: no fetch on every App body evaluation
        let roles = (try? store.context.fetch(FetchDescriptor<EligibleRole>())) ?? []
        let named = { (name: String) in roles.first { $0.roleName == name && $0.account?.mode == .msal } }
        return switch screen {
        case "activate": MobileNavigation(activating: named("Global Reader"))
        case "settings": MobileNavigation(showSettings: true)
        case "history": MobileNavigation(showHistory: true)
        case "detail": MobileNavigation(selection: named("Contributor")?.id)
        case "fold": MobileNavigation(selection: named("Contributor")?.id, activating: named("Global Reader"))
        case "favorite": choosingFavorite()
        case "favorites", "favoritesempty": showingFavorites(nil)
        case "favoritedetail", "retry":
            showingFavorites(morningDeploy(in: store, adding: [named("License Administrator"), named("Reader")])?.id)
        default: MobileNavigation()
        }
    }

    /// `favorite`: the chooser the Control Center control « Run Favorite » opens.
    private static func choosingFavorite() -> MobileNavigation {
        let navigation = MobileNavigation()
        navigation.choosingFavorite = true
        return navigation
    }

    /// « Morning deploy » with more roles than the fixtures give it: a group of several roles for the App Store.
    private static func morningDeploy(in store: RoleStore, adding roles: [EligibleRole?]) -> Favorite? {
        let favorite = (try? store.context.fetch(FetchDescriptor<Favorite>()))?.first { $0.name == "Morning deploy" }
        guard let favorite, favorite.items.count == 1 else { return favorite }   // once only
        favorite.items += roles.compactMap { $0.map { FavoriteItem(eligibleRoleId: $0.id, duration: "PT1H") } }
        return favorite
    }

    /// `retry`: a run of « Morning deploy » where Contributor was already active and Global Reader was refused.
    private static func refuseOneRole(in store: RoleStore) {
        let roles = (try? store.context.fetch(FetchDescriptor<EligibleRole>())) ?? []
        guard let refused = roles.first(where: { $0.roleName == "Global Reader" }),
              let favorite = morningDeploy(in: store, adding: [refused]) else { return }
        store.favoriteToast = (favorite.id, FavoriteRun.summary([
            .init(roleName: "Contributor", status: .provisioned),
            .init(roleName: "Global Reader", status: nil, error: ErrorKind.timedOut.message)
        ]))
        store.favoriteRetry = FavoriteRetry(favoriteId: favorite.id, roleIds: [refused.id],
                                            answers: FavoriteAnswers(justification: "Morning deploy"))
    }

    /// `favorites`, `favoritedetail`, `retry`, `favoritesempty`: the Favorites screen, with this favorite's detail pushed.
    private static func showingFavorites(_ id: UUID?) -> MobileNavigation {
        let navigation = MobileNavigation()
        navigation.showFavorites = true
        navigation.favoritePath = id.map { [$0] } ?? []
        return navigation
    }

    /// `liveactivity`: the Live Activity of the fixtures' activation that ends first, started once the app is in the
    /// foreground (the only time ActivityKit allows it). Go home or lock the screen to see it. Other screens: none.
    static func startLiveActivity(_ controller: LiveActivityController) async {
        guard screen == "liveactivity" else { return }
        for _ in 0..<20 where UIApplication.shared.applicationState != .active {
            try? await Task.sleep(for: .milliseconds(250))
        }
        controller.sync()
        await tapLiveActivityExtend()
    }

    /// `AZPIM_LIVEACTIVITY_TAP=1` (with `liveactivity`): opens the activity's Extend link as a tap would, through the
    /// app's `onOpenURL` (a link the app opens itself is not confirmed by the system). The role's detail shows;
    /// nothing is extended until Extend there.
    private static func tapLiveActivityExtend() async {
        guard ProcessInfo.processInfo.environment["AZPIM_LIVEACTIVITY_TAP"] != nil else { return }
        try? await Task.sleep(for: .seconds(2))
        guard let roleId = Activity<RoleActivityAttributes>.activities.first?.attributes.eligibleRoleId,
              let url = WidgetSnapshot.roleURL(roleId) else { return }
        await UIApplication.shared.open(url)
    }

    /// Turns the app to landscape (`AZPIM_ORIENTATION=landscape` at launch, `fold` after 4 s); simctl cannot rotate.
    static func applyOrientation() async {
        let asked = ProcessInfo.processInfo.environment["AZPIM_ORIENTATION"] == "landscape"
        guard asked || screen == "fold" else { return }
        if screen == "fold" { try? await Task.sleep(for: .seconds(4)) }
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
    }
}
#endif
