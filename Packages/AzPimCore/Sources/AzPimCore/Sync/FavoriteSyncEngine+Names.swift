import Foundation
import SwiftData

extension FavoriteSyncEngine {
    /// After a refresh, the roles just read from Azure: a favorite in step with its iCloud copy whose names differ from
    /// it is nudged (`Favorite.nudge`), then pushed, so a device without the role shows the current names. Compared with
    /// iCloud rather than with the previous local names: a pull's reconcile already rewrote them from this device's roles.
    /// Never after a pull (roles maybe older than the record): two devices could send stale names back and forth.
    public func pushRenamed() {
        guard let store, observing, !accountChanged else { return }
        let remote = RemoteFavorites(store)
        for favorite in (try? context.fetch(FetchDescriptor<Favorite>())) ?? [] {
            guard let record = FavoriteRecord(favorite), let current = remote.records[record.id],
                  current.modified == record.modified, current.items.map(\.names) != record.items.map(\.names) else { continue }
            favorite.nudge()
        }
        push()
    }
}
