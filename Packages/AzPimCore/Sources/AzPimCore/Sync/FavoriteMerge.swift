import Foundation
import SwiftData

/// The pull's merge (`FavoriteSyncEngine.pull`): iCloud's records and tombstones applied to the local favorites.
extension FavoriteSyncEngine {
    /// The merge, on the fetched local favorites. Rows are updated by id; a favorite new to this device is inserted
    /// once; the same favorite made on both devices before they synced (same name, same roles) adopts the remote id;
    /// an incoming name taken by another favorite is made unique (the unique `name` would otherwise merge two rows at
    /// save). Each applied favorite keeps the remote `modifiedAt`: no push follows.
    static func apply(_ remote: RemoteFavorites, to locals: [Favorite], localTombstones: [UUID: Int64],
                      context: ModelContext) -> Bool {
        let deleted = applyTombstones(remote, to: locals, context: context)
        let alive = locals.filter { !deleted.contains($0.id) }
        let (updates, adopted) = matches(remote, alive: alive, localTombstones: localTombstones, context: context)
        guard !updates.isEmpty else { return !deleted.isEmpty || adopted }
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
        return true
    }

    /// Deletes the local favorites a newer tombstone removed (unless a still newer record brought them back).
    private static func applyTombstones(_ remote: RemoteFavorites, to locals: [Favorite], context: ModelContext) -> Set<UUID> {
        var deleted = Set<UUID>()
        for favorite in locals {
            guard !remote.unknownVersion.contains(favorite.id), let deletedAt = remote.tombstones[favorite.id] else { continue }
            if let record = remote.records[favorite.id], record.modified > deletedAt { continue }
            guard FavoriteRecord.milliseconds(favorite.modifiedAt) <= deletedAt else { continue }
            deleted.insert(favorite.id)
            context.delete(favorite)
        }
        return deleted
    }

    /// Each record newer than its local row, paired with that row: by id, else a never-synced twin that takes the
    /// record's id, else a new row inserted once. `adopted`: a twin changed its id (a change even with no update).
    private static func matches(_ remote: RemoteFavorites, alive: [Favorite], localTombstones: [UUID: Int64],
                                context: ModelContext) -> (updates: [(favorite: Favorite, record: FavoriteRecord)], adopted: Bool) {
        let byId = Dictionary(alive.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var updates: [(favorite: Favorite, record: FavoriteRecord)] = []
        var adopted = Set<UUID>()
        for record in remote.records.values.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            let deletedAt = max(remote.tombstones[record.id] ?? .min, localTombstones[record.id] ?? .min)
            guard deletedAt < record.modified else { continue }
            let local = byId[record.id]
                ?? alive.first { isTwin($0, of: record, remote: remote) && !adopted.contains($0.id) }
            if let local {
                if local.id != record.id {
                    local.id = record.id
                    adopted.insert(record.id)
                }
                if record.modified > FavoriteRecord.milliseconds(local.modifiedAt) { updates.append((local, record)) }
                continue
            }
            let favorite = Favorite(name: record.name, items: [], sortOrder: record.sortOrder)
            favorite.id = record.id
            context.insert(favorite)
            updates.append((favorite, record))
        }
        return (updates, !adopted.isEmpty)
    }

    /// A local favorite never synced (its id unknown to iCloud) with the record's name and exactly its roles.
    private static func isTwin(_ favorite: Favorite, of record: FavoriteRecord, remote: RemoteFavorites) -> Bool {
        guard remote.records[favorite.id] == nil, remote.tombstones[favorite.id] == nil,
              !remote.unknownVersion.contains(favorite.id),
              favorite.name.caseInsensitiveCompare(record.name) == .orderedSame else { return false }
        let keys = favorite.items.compactMap(\.roleKey)
        return keys.count == favorite.items.count && Set(keys) == Set(record.items.map(\.roleKey))
    }

    static func name(_ raw: String, taken: [String]) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "Favorite" : String(trimmed.prefix(40))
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
