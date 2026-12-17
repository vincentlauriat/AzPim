import Foundation
import SwiftData

/// The pull's merge (`FavoriteSyncEngine.pull`): iCloud's records and tombstones applied to the local favorites.
extension FavoriteSyncEngine {
    /// What a pull changed: whether local favorites changed, and the local ids a twin gave up (their iCloud keys go).
    struct MergeResult {
        var changed: Bool
        var retired: [UUID]
    }

    /// The merge, on the fetched local favorites. Rows are updated by id; a favorite new to this device is inserted
    /// once; the same favorite made on both devices before they synced (same name, same roles) converges on the smaller
    /// id; an incoming name taken by another favorite is made unique (the unique `name` would otherwise merge two rows
    /// at save). Each applied favorite keeps the remote `modifiedAt`: nothing is pushed back.
    /// `seen`: ids this device saw in iCloud or pushed there. One of them gone from iCloud with no tombstone (pruned
    /// after 30 days) was deleted elsewhere: it is deleted here too, never pushed back.
    static func apply(_ remote: RemoteFavorites, to locals: [Favorite], localTombstones: [UUID: Int64],
                      seen: Set<UUID> = [], context: ModelContext) -> MergeResult {
        let deleted = applyTombstones(remote, to: locals, seen: seen, context: context)
        let alive = locals.filter { !deleted.contains($0.id) }
        let (updates, retired) = matches(remote, alive: alive, localTombstones: localTombstones, context: context)
        guard !updates.isEmpty else { return MergeResult(changed: !deleted.isEmpty || !retired.isEmpty, retired: retired) }
        // Names checked against the final state: the favorites this pull leaves alone, then each one already named
        // (two favorites swapping names both get theirs).
        let updating = Set(updates.map { ObjectIdentifier($0.favorite) })
        var taken = alive.filter { !updating.contains(ObjectIdentifier($0)) }.map(\.name)
        for (favorite, record) in updates {
            favorite.name = name(record.name, taken: taken)
            taken.append(favorite.name)
            favorite.sortOrder = record.sortOrder
            favorite.items = items(record.items, keeping: favorite.items)
            favorite.modifiedAt = FavoriteRecord.date(record.modified)
        }
        return MergeResult(changed: true, retired: retired)
    }

    /// Deletes the local favorites a newer tombstone removed (unless a still newer record brought them back), and the
    /// ones once in iCloud that vanished from it (their tombstone was pruned).
    private static func applyTombstones(_ remote: RemoteFavorites, to locals: [Favorite], seen: Set<UUID>,
                                        context: ModelContext) -> Set<UUID> {
        var deleted = Set<UUID>()
        for favorite in locals {
            if seen.contains(favorite.id), remote.records[favorite.id] == nil, remote.tombstones[favorite.id] == nil,
               !remote.unknownVersion.contains(favorite.id) {
                deleted.insert(favorite.id)
                context.delete(favorite)
                continue
            }
            guard !remote.unknownVersion.contains(favorite.id), let deletedAt = remote.tombstones[favorite.id] else { continue }
            if let record = remote.records[favorite.id], record.modified > deletedAt { continue }
            guard FavoriteRecord.milliseconds(favorite.modifiedAt) <= deletedAt else { continue }
            deleted.insert(favorite.id)
            context.delete(favorite)
        }
        return deleted
    }

    /// Each record newer than its local row, paired with that row: by id, else a twin (same favorite made on both
    /// devices), else a new row inserted once. Twins converge on the smaller id whatever reached iCloud first: the
    /// twin holding the larger id takes the record's and retires its own (returned: its iCloud keys are tombstoned);
    /// a record whose twin here holds the smaller id is skipped (the other device converges).
    private static func matches(_ remote: RemoteFavorites, alive: [Favorite], localTombstones: [UUID: Int64],
                                context: ModelContext) -> (updates: [(favorite: Favorite, record: FavoriteRecord)], retired: [UUID]) {
        var updates: [(favorite: Favorite, record: FavoriteRecord)] = []
        var retired: [UUID] = []
        for record in remote.records.values.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            let deletedAt = max(remote.tombstones[record.id] ?? .min, localTombstones[record.id] ?? .min)
            guard deletedAt < record.modified else { continue }
            var local = alive.first { $0.id == record.id }
            var newest = record
            if local == nil, let twin = alive.first(where: { isTwin($0, of: record, remote: remote) }) {
                guard record.id.uuidString < twin.id.uuidString else { continue }
                // The twin's own record may carry a later edit (a third device): the newer of the two is kept.
                if let own = remote.records[twin.id], own.modified > record.modified { newest = own }
                retired.append(twin.id)
                twin.id = record.id
                local = twin
            }
            if let local {
                if newest.modified > FavoriteRecord.milliseconds(local.modifiedAt) { updates.append((local, newest)) }
                continue
            }
            let favorite = Favorite(name: record.name, items: [], sortOrder: record.sortOrder)
            favorite.id = record.id
            context.insert(favorite)
            updates.append((favorite, record))
        }
        return (updates, retired)
    }

    /// The same favorite made on another device: same name (whatever the case) and exactly the same roles.
    private static func isTwin(_ favorite: Favorite, of record: FavoriteRecord, remote: RemoteFavorites) -> Bool {
        guard favorite.id != record.id, !remote.unknownVersion.contains(favorite.id),
              favorite.name.caseInsensitiveCompare(record.name) == .orderedSame else { return false }
        let keys = favorite.items.compactMap(\.roleKey)
        return keys.count == favorite.items.count && Set(keys) == Set(record.items.map(\.roleKey))
    }

    static func name(_ raw: String, taken: [String]) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // The fallback name of a group received without one, in the app's language (2.1 and earlier: « Favorite »).
        let base = trimmed.isEmpty ? L10n.string("Activation group", locale: nil) : String(trimmed.prefix(40))
        if case .success(let valid) = Validation.favoriteName(base, existing: taken) { return valid }
        return Validation.uniqueFavoriteName(String(base.prefix(34)), existing: taken, maxIndex: 1000)
    }

    /// The record's items, each with a distinct local id: the local one of an item already holding that role, else the
    /// key itself until `FavoriteResolution` finds the role here (the views edit and remove items by id).
    static func items(_ wire: [FavoriteRecord.Item], keeping existing: [FavoriteItem]) -> [FavoriteItem] {
        var seen = Set<String>()
        return wire.compactMap { entry in
            guard seen.insert(entry.roleKey).inserted else { return nil }
            let localId = existing.first { $0.roleKey == entry.roleKey }?.eligibleRoleId ?? entry.roleKey
            var item = FavoriteItem(eligibleRoleId: localId, duration: entry.duration, justification: entry.justification)
            item.roleKey = entry.roleKey
            item.roleName = entry.roleName
            item.scopeName = entry.scopeName
            item.source = entry.source
            return item
        }
    }
}
