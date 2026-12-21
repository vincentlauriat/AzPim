import Foundation
import SwiftData

extension FavoriteSyncEngine {
    /// After a refresh, the roles just read from Azure: a favorite in step with its iCloud copy whose names differ from
    /// it is nudged (`Favorite.nudge`), then pushed, so a device without the role shows the current names. Compared with
    /// iCloud rather than with the previous local names: a pull's reconcile already rewrote them from this device's roles.
    /// Never after a pull (roles maybe older than the record): two devices could send stale names back and forth.
    /// `readFresh`: portable keys of the roles read from Azure in this refresh. A group is sent only when every item whose
    /// names differ is one of them: a source that failed leaves cached names, which must not overwrite newer ones.
    public func pushRenamed(readFresh: Set<String>) {
        guard let store, observing, !accountChanged else { return }
        let remote = RemoteFavorites(store)
        for favorite in (try? context.fetch(FetchDescriptor<Favorite>())) ?? [] {
            guard let record = FavoriteRecord(favorite), let current = remote.records[record.id],
                  current.modified == record.modified else { continue }
            let theirs = Dictionary(current.items.map { ($0.roleKey, $0.names) }, uniquingKeysWith: { first, _ in first })
            let differing = record.items.filter { theirs[$0.roleKey] != $0.names }
            guard !differing.isEmpty, differing.allSatisfy({ readFresh.contains($0.roleKey) }) else { continue }
            favorite.nudge()
        }
        push()
    }
}
