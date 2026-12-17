import AzPimCore
import Foundation

/// Favorites sync with the user's iCloud (`FavoriteSyncEngine`), shared by the Mac and the iPhone. Started by the apps'
/// production launch only: the demo, the snapshots and the test host never create an engine, so they never read or
/// write the user's iCloud key-value store.
extension RoleStore {
    /// `syncStore` nil: no iCloud key-value store in this build (unsigned Debug Mac app); Settings says so.
    func startFavoriteSync(store syncStore: (any FavoriteSyncStore)?, defaults: UserDefaults = .standard) {
        let engine = FavoriteSyncEngine(store: syncStore, context: context, defaults: defaults)
        engine.onApplied = { [weak self] in self?.favoritesPulled() }
        favoriteSync = engine
        engine.activate()
    }

    /// After a pull changed favorites: items found only by key point at this device's roles at once, then the widgets'
    /// snapshot, the Control Center control and the Live Activity follow (`favoritesDidChange`, as after a local edit).
    func favoritesPulled() {
        reconcileFavorites()
        do {
            try context.save()
        } catch {
            context.rollback()   // the next pull or refresh reconciles again
            return
        }
        NotificationCenter.default.post(name: Self.favoritesDidChange, object: self)
    }

    /// Settings' line under the toggle for a state that needs the user's attention; nil when syncing normally or off.
    nonisolated static func favoriteSyncMessage(_ status: FavoriteSyncEngine.Status) -> String? {
        switch status {
        case .syncing, .off:
            nil
        case .quotaExceeded:
            String(localized: "iCloud storage for AzPim is full: some activation groups are not synced.")
        case .accountChanged:
            String(localized: """
                The iCloud account changed: activation groups on this device were kept and are not sent to the new account. \
                Turn sync off and on to sync them with it.
                """)
        case .unavailable:
            String(localized: "iCloud sync is not available in this build.")
        }
    }
}
