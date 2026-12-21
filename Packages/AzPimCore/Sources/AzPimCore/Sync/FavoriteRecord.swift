import Foundation

/// A favorite as it travels through iCloud key-value storage, under `fav.<uuid>`: compact JSON, short keys. The local
/// `eligibleRoleId` stays home (it embeds this device's account id); items travel by portable key (`roleKey`).
/// Dates are integer milliseconds since 1970: they round-trip exactly, so last-writer-wins compares equal values equal
/// on both devices (a `Date` through JSON can lose its last bit and push the same favorite back and forth).
public struct FavoriteRecord: Codable, Equatable, Sendable {
    /// Wire format version. A record with a higher version (a later app) is never applied nor overwritten.
    public static let version = 1

    public typealias Item = FavoriteRecordItem

    public var version: Int
    public var id: UUID
    public var name: String
    public var sortOrder: Int
    public var items: [Item]
    /// `Favorite.modifiedAt` in milliseconds.
    public var modified: Int64

    enum CodingKeys: String, CodingKey {
        case version = "v", id, name = "n", sortOrder = "o", items = "i", modified = "m"
    }

    public init(id: UUID, name: String, sortOrder: Int, items: [Item], modified: Int64) {
        self.version = Self.version
        self.id = id
        self.name = name
        self.sortOrder = sortOrder
        self.items = items
        self.modified = modified
    }

    /// The favorite's record; nil while an item has no portable key (an item written before 2.1 whose role was not
    /// seen again yet): pushing it without that item would leave the other device short of it for good.
    public init?(_ favorite: Favorite) {
        var items: [Item] = []
        for item in favorite.items {
            guard let key = item.roleKey else { return nil }
            items.append(Item(roleKey: key, roleName: item.roleName, scopeName: item.scopeName, source: item.source,
                              duration: item.duration, justification: item.justification))
        }
        self.init(id: favorite.id, name: favorite.name, sortOrder: favorite.sortOrder, items: items,
                  modified: Self.milliseconds(favorite.modifiedAt))
    }

    public static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    public static func date(_ milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }

    public static let favoritePrefix = "fav."
    public static let tombstonePrefix = "tomb."
    public static func key(_ id: UUID) -> String { favoritePrefix + id.uuidString.lowercased() }
    public static func tombstoneKey(_ id: UUID) -> String { tombstonePrefix + id.uuidString.lowercased() }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }
}

/// A role inside a `FavoriteRecord`, by portable key.
public struct FavoriteRecordItem: Codable, Equatable, Sendable {
    /// `FavoriteItem.roleKey`.
    public var roleKey: String
    public var roleName: String?
    public var scopeName: String?
    public var source: String?
    public var duration: String
    public var justification: String?

    /// What the other device shows for an item whose role it lacks (`FavoriteSyncEngine.pushRenamed`).
    var names: [String?] { [roleKey, roleName, scopeName] }

    public init(roleKey: String, roleName: String?, scopeName: String?, source: String?, duration: String,
                justification: String?) {
        self.roleKey = roleKey
        self.roleName = roleName
        self.scopeName = scopeName
        self.source = source
        self.duration = duration
        self.justification = justification
    }

    enum CodingKeys: String, CodingKey {
        case roleKey = "k", roleName = "n", scopeName = "s", source = "t", duration = "d", justification = "j"
    }
}

/// A deleted favorite, under `tomb.<uuid>`: a concurrent edit older than the deletion cannot bring it back. Pruned
/// after `FavoriteSyncEngine.tombstoneLifetime`.
public struct FavoriteTombstone: Codable, Equatable, Sendable {
    public var version: Int
    /// Deletion date, milliseconds since 1970.
    public var deleted: Int64

    enum CodingKeys: String, CodingKey { case version = "v", deleted = "d" }

    public init(deleted: Int64) {
        self.version = FavoriteRecord.version
        self.deleted = deleted
    }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }
}

/// The store's favorites as read: records and tombstones of the known version by id, and the ids whose value has an
/// unknown (later) version, left alone.
public struct RemoteFavorites: Sendable {
    public var records: [UUID: FavoriteRecord] = [:]
    public var tombstones: [UUID: Int64] = [:]
    public var unknownVersion: Set<UUID> = []
    /// Keys and bytes the app's values take in the store (quota: 1,024 keys, 1 MB).
    public var keyCount = 0
    public var byteCount = 0

    @MainActor
    public init(_ store: any FavoriteSyncStore) {
        let decoder = JSONDecoder()
        for key in store.keys {
            let isRecord = key.hasPrefix(FavoriteRecord.favoritePrefix)
            guard isRecord || key.hasPrefix(FavoriteRecord.tombstonePrefix),
                  let id = UUID(uuidString: String(key.drop(while: { $0 != "." }).dropFirst())),
                  let data = store.data(forKey: key) else { continue }
            keyCount += 1
            byteCount += key.utf8.count + data.count
            // Unreadable: treated as absent (the next write replaces it).
            guard let version = try? decoder.decode(WireVersion.self, from: data).version else { continue }
            guard version <= FavoriteRecord.version else {
                unknownVersion.insert(id)
                continue
            }
            if isRecord {
                if let record = try? decoder.decode(FavoriteRecord.self, from: data), record.id == id { records[id] = record }
            } else if let tombstone = try? decoder.decode(FavoriteTombstone.self, from: data) {
                tombstones[id] = tombstone.deleted
            }
        }
    }

    public init() {}
}

/// The version field alone, read before the rest of a value.
private struct WireVersion: Decodable {
    let version: Int
    enum CodingKeys: String, CodingKey { case version = "v" }
}
