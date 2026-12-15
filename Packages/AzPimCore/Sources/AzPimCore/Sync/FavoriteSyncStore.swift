import CryptoKit
import Foundation
#if os(macOS)
import Security
#endif

/// Why the key-value store changed under the app (`NSUbiquitousKeyValueStoreChangeReasonKey`).
public enum FavoriteSyncChangeReason: Sendable, Equatable {
    /// Another device wrote values.
    case server
    /// First download after the account was set up, or after the app was installed.
    case initialSync
    /// The app's iCloud key-value storage is over its quota (1 MB, 1,024 keys): some writes were refused.
    case quotaViolation
    /// The user signed in to another iCloud account.
    case accountChange
    case unknown

    /// From the notification's raw reason (`NSUbiquitousKeyValueStoreServerChange`…).
    public init(rawReason: Int?) {
        switch rawReason {
        case NSUbiquitousKeyValueStoreServerChange: self = .server
        case NSUbiquitousKeyValueStoreInitialSyncChange: self = .initialSync
        case NSUbiquitousKeyValueStoreQuotaViolationChange: self = .quotaViolation
        case NSUbiquitousKeyValueStoreAccountChange: self = .accountChange
        default: self = .unknown
        }
    }
}

/// A change notified by the store: its reason and the keys it touched.
public struct FavoriteSyncChange: Sendable, Equatable {
    public let reason: FavoriteSyncChangeReason
    public let keys: [String]

    public init(reason: FavoriteSyncChangeReason, keys: [String] = []) {
        self.reason = reason
        self.keys = keys
    }
}

/// The key-value store favorites sync through: iCloud key-value storage in the apps (`UbiquitousFavoriteStore`), a fake
/// in the tests. Values are `Data` (JSON records, `FavoriteRecord`).
@MainActor
public protocol FavoriteSyncStore: AnyObject {
    func data(forKey key: String) -> Data?
    func set(_ data: Data, forKey key: String)
    func removeObject(forKey key: String)
    /// Every key in the store (the favorites' and any other).
    var keys: [String] { get }
    /// An opaque hash of the signed-in iCloud account (nil: none, or it cannot be told): an account change to another
    /// account holds pushes, the same account signing in again does not.
    var identity: Data? { get }
    /// Asks the store to exchange with iCloud; false when it cannot (no entitlement, no account).
    @discardableResult func synchronize() -> Bool
    /// Starts delivering external changes to `handler` on the main actor. Must be called before `synchronize()`: the
    /// first sync's change would otherwise be lost.
    func startObserving(_ handler: @escaping @MainActor @Sendable (FavoriteSyncChange) -> Void)
    func stopObserving()
}

/// `NSUbiquitousKeyValueStore.default`: the store shared by the Mac and iPhone apps (entitlement
/// `com.apple.developer.ubiquity-kvstore-identifier` = `KFLACS69T9.fr.vincentlauriat.azpim` in both).
@MainActor
public final class UbiquitousFavoriteStore: FavoriteSyncStore {
    private let store: NSUbiquitousKeyValueStore
    private var observer: (any NSObjectProtocol)?

    public init(store: NSUbiquitousKeyValueStore = .default) {
        self.store = store
    }

    public func data(forKey key: String) -> Data? { store.data(forKey: key) }
    public func set(_ data: Data, forKey key: String) { store.set(data, forKey: key) }
    public func removeObject(forKey key: String) { store.removeObject(forKey: key) }
    public var keys: [String] { Array(store.dictionaryRepresentation.keys) }
    @discardableResult public func synchronize() -> Bool { store.synchronize() }

    public var identity: Data? {
        guard let token = FileManager.default.ubiquityIdentityToken,
              let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false) else { return nil }
        return Data(SHA256.hash(data: data))
    }

    public func startObserving(_ handler: @escaping @MainActor @Sendable (FavoriteSyncChange) -> Void) {
        stopObserving()
        // Posted on a background thread: delivered on the main queue, the values read before the hop (a Notification
        // is not Sendable).
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: store, queue: .main) { note in
            let reason = note.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
            let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            let change = FavoriteSyncChange(reason: FavoriteSyncChangeReason(rawReason: reason), keys: keys)
            MainActor.assumeIsolated { handler(change) }
        }
    }

    public func stopObserving() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    #if os(macOS)
    /// True when this process is signed with the key-value store entitlement. Unsigned Debug builds are not: they
    /// never touch iCloud (the Settings toggle says sync is unavailable in this build).
    public static var isEntitled: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.ubiquity-kvstore-identifier" as CFString, nil)
        return (value as? String)?.isEmpty == false
    }
    #else
    /// The iPhone app is always signed with the entitlement.
    public static var isEntitled: Bool { true }
    #endif
}
