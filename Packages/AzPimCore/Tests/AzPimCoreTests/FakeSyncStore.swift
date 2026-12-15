import Foundation
@testable import AzPimCore

/// In-memory key-value store: keeps encoded `Data` (as iCloud does), counts writes and records the call order.
@MainActor
final class FakeSyncStore: FavoriteSyncStore {
    var values: [String: Data] = [:]
    var writes = 0
    /// Writes and removals not yet delivered to the other device (`exchange`).
    var outbox: [(key: String, data: Data?)] = []
    var calls: [String] = []
    var handler: (@MainActor @Sendable (FavoriteSyncChange) -> Void)?
    var identity: Data?

    func data(forKey key: String) -> Data? { values[key] }
    func set(_ data: Data, forKey key: String) {
        values[key] = data
        outbox.append((key, data))
        writes += 1
    }
    func removeObject(forKey key: String) {
        values[key] = nil
        outbox.append((key, nil))
        writes += 1
    }

    /// iCloud delivering each device's pending writes to the other, then notifying both. False when nothing was pending.
    @discardableResult
    static func exchange(_ first: FakeSyncStore, _ second: FakeSyncStore) -> Bool {
        let fromFirst = first.outbox, fromSecond = second.outbox
        first.outbox = []
        second.outbox = []
        for (key, data) in fromFirst { second.values[key] = data }
        for (key, data) in fromSecond { first.values[key] = data }
        first.handler?(FavoriteSyncChange(reason: .server))
        second.handler?(FavoriteSyncChange(reason: .server))
        return !fromFirst.isEmpty || !fromSecond.isEmpty
    }
    var keys: [String] { Array(values.keys) }
    func synchronize() -> Bool {
        calls.append("synchronize")
        return true
    }
    func startObserving(_ handler: @escaping @MainActor @Sendable (FavoriteSyncChange) -> Void) {
        calls.append("observe")
        self.handler = handler
    }
    func stopObserving() {
        calls.append("stop")
        handler = nil
    }

    /// Another device's write, then its notification.
    func receive(_ record: FavoriteRecord, reason: FavoriteSyncChangeReason = .server) throws {
        values[FavoriteRecord.key(record.id)] = try record.encoded()
        handler?(FavoriteSyncChange(reason: reason, keys: [FavoriteRecord.key(record.id)]))
    }

    func record(_ id: UUID) -> FavoriteRecord? {
        values[FavoriteRecord.key(id)].flatMap { try? JSONDecoder().decode(FavoriteRecord.self, from: $0) }
    }
}
