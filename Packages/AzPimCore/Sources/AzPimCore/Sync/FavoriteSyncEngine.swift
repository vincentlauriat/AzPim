import Foundation
import Observation
import os
import SwiftData

/// Favorites sync between the Mac and iPhone apps through iCloud key-value storage (PLAN.md › Favorites sync).
///
/// - One key per favorite (`fav.<uuid>`, `FavoriteRecord`) and one per deletion (`tomb.<uuid>`, `FavoriteTombstone`).
///   Last writer wins per favorite, on `Favorite.modifiedAt` (milliseconds). Tombstones are pruned after 30 days.
/// - Pull (launch, external change, foreground): records newer than the local copy are applied by id (the row is
///   updated, never inserted twice) with their remote `modifiedAt`, so applying never causes a push back. Deletions
///   newer than the local copy delete it. Then `onApplied` (the app reconciles the items and refreshes the widgets).
/// - Push (after every local edit, after each reconcile, at start): local favorites newer than their remote copy, and the
///   local deletions (kept in `defaults` even while sync is off, so a favorite deleted meanwhile does not come back).
///   A favorite with an item that has no portable key yet (written before 2.1, role not seen again) waits for it.
/// - Records of a later wire version are neither applied nor overwritten.
/// - iCloud account change: local favorites are kept and the new account's favorites merged in, but nothing local is
///   pushed into the new account until the user turns sync off and on again (`Status.accountChanged`).
@MainActor
@Observable
public final class FavoriteSyncEngine {
    public enum Status: Equatable, Sendable {
        /// Turned off in Settings.
        case off
        case syncing
        /// iCloud refused writes (quota): some favorites are not synced.
        case quotaExceeded
        /// The iCloud account changed: pull only, until sync is turned off and on again.
        case accountChanged
        /// No key-value store in this build (unsigned Debug Mac app).
        case unavailable
    }

    public static let tombstoneLifetime: TimeInterval = 30 * 86_400
    /// iCloud key-value storage limits: 1,024 keys and 1 MB per app (a little margin kept under 1 MiB).
    public static let maxKeys = 1024
    public static let maxBytes = 1_000_000
    /// Local deletions waiting to be pushed: `[uuid: deleted milliseconds]`.
    public static let tombstonesKey = "favoritesSync.tombstones"
    /// Set by an iCloud account change, cleared when sync is turned off.
    public static let accountChangedKey = "favoritesSync.accountChanged"

    public private(set) var status: Status = .off

    @ObservationIgnored private let store: (any FavoriteSyncStore)?
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var observing = false
    /// The last push stopped short of the limits.
    @ObservationIgnored private var quotaExceeded = false
    /// iCloud reported a quota violation: shown until sync is turned off (iCloud never says it is resolved).
    @ObservationIgnored private var quotaNotified = false
    /// Called after a pull changed the local favorites (saved): the app reconciles them and refreshes its widgets.
    @ObservationIgnored public var onApplied: (@MainActor () -> Void)?
    @ObservationIgnored private let logger = Logger(subsystem: "fr.vincentlauriat.azpim", category: "FavoriteSync")

    /// `store` nil: sync unavailable in this build. Nothing starts before `activate()`.
    public init(store: (any FavoriteSyncStore)?, context: ModelContext, defaults: UserDefaults = .standard,
                now: @escaping () -> Date = { .now }) {
        self.store = store
        self.context = context
        self.defaults = defaults
        self.now = now
        status = store == nil ? .unavailable : .off
    }

    /// The Settings toggle, on by default.
    public var isEnabled: Bool { defaults.object(forKey: PreferenceKeys.favoritesSync) as? Bool ?? true }

    /// At launch: starts when the toggle is on.
    public func activate() {
        if isEnabled { start() } else { updateStatus() }
    }

    /// Settings › Sync favorites with iCloud. Off: stops observing and pushing, keeps the local favorites and leaves
    /// iCloud alone. On: merges both sides (last writer wins), never overwrites one with the other.
    public func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: PreferenceKeys.favoritesSync)
        if enabled { start() } else { stop() }
    }

    private func start() {
        guard let store, !observing else { return updateStatus() }
        // The observer first: the initial sync's change, delivered after `synchronize()`, must not be missed.
        store.startObserving { [weak self] change in self?.handle(change) }
        observing = true
        store.synchronize()
        pull()
        push()
        updateStatus()
    }

    private func stop() {
        store?.stopObserving()
        observing = false
        quotaExceeded = false
        quotaNotified = false
        // Turning sync off and on is the consent to push this device's favorites into the current account.
        defaults.removeObject(forKey: Self.accountChangedKey)
        updateStatus()
    }

    /// Foreground: asks iCloud for news, then pulls.
    public func refreshFromCloud() {
        guard let store, observing else { return }
        store.synchronize()
        pull()
    }

    func handle(_ change: FavoriteSyncChange) {
        guard observing else { return }
        switch change.reason {
        case .quotaViolation:
            logger.error("iCloud key-value storage quota exceeded: some favorites are not synced")
            quotaNotified = true
        case .accountChange:
            // Never push this device's favorites into another person's (or another) account, never wipe them: pull
            // the new account's favorites in and hold local ones back until the user turns sync off and on.
            logger.notice("iCloud account changed: favorites kept locally, pushing paused")
            defaults.set(true, forKey: Self.accountChangedKey)
        case .server, .initialSync, .unknown:
            break
        }
        pull()
        updateStatus()
    }

    private var accountChanged: Bool { defaults.bool(forKey: Self.accountChangedKey) }

    private func updateStatus() {
        if store == nil {
            status = .unavailable
        } else if !observing {
            status = .off
        } else if accountChanged {
            status = .accountChanged
        } else {
            status = quotaExceeded || quotaNotified ? .quotaExceeded : .syncing
        }
    }

    // MARK: - Local deletions

    private var localTombstones: [UUID: Int64] {
        get {
            let raw = defaults.dictionary(forKey: Self.tombstonesKey) ?? [:]
            return Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in
                guard let id = UUID(uuidString: key), let number = value as? NSNumber else { return nil }
                return (id, number.int64Value)
            })
        }
        set {
            defaults.set(Dictionary(uniqueKeysWithValues: newValue.map { ($0.key.uuidString, NSNumber(value: $0.value)) }),
                         forKey: Self.tombstonesKey)
        }
    }

    /// Records deleted favorites (kept while sync is off too); the next push writes their tombstones.
    public func recordDeletion(_ ids: [UUID]) {
        guard store != nil, !ids.isEmpty else { return }
        let deleted = FavoriteRecord.milliseconds(now())
        var tombstones = localTombstones
        for id in ids { tombstones[id] = deleted }
        localTombstones = tombstones
    }

    // MARK: - Pull

    /// Applies what iCloud holds that is newer than the local copies. True when the local favorites changed.
    @discardableResult
    public func pull() -> Bool {
        guard let store, observing else { return false }
        let remote = RemoteFavorites(store)
        guard let locals = try? context.fetch(FetchDescriptor<Favorite>()) else { return false }
        let result = Self.apply(remote, to: locals, localTombstones: localTombstones, context: context)
        guard result.changed else { return false }
        try? context.save()
        if !result.retired.isEmpty {
            // A twin took the other device's id: its own id's record leaves iCloud.
            recordDeletion(result.retired)
            push()
        }
        onApplied?()
        return true
    }

    // MARK: - Push

    /// Writes the local favorites newer than their iCloud copy and the local deletions; prunes old tombstones. Nothing
    /// while sync is off, unavailable, or held back after an iCloud account change.
    public func push() {
        guard let store, observing, !accountChanged else { return }
        let remote = RemoteFavorites(store)
        var limits = (keys: remote.keyCount, bytes: remote.byteCount)
        let cutoff = FavoriteRecord.milliseconds(now()) - Int64(Self.tombstoneLifetime * 1000)
        for (id, deletedAt) in remote.tombstones where deletedAt < cutoff {
            remove(FavoriteRecord.tombstoneKey(id), from: store, keys: &limits.keys, bytes: &limits.bytes)
        }
        var tombstones = localTombstones.filter { $0.value >= cutoff }
        var refused = !pushFavorites(remote, to: store, limits: &limits)
        refused = !pushTombstones(&tombstones, remote, to: store, limits: &limits) || refused
        localTombstones = tombstones
        if refused { logger.error("Favorites not synced: iCloud key-value storage limits reached") }
        quotaExceeded = refused
        updateStatus()
    }

    /// Local favorites newer than their iCloud copy. False when a write was refused (limits).
    private func pushFavorites(_ remote: RemoteFavorites, to store: any FavoriteSyncStore,
                               limits: inout (keys: Int, bytes: Int)) -> Bool {
        var complete = true
        for favorite in (try? context.fetch(FetchDescriptor<Favorite>())) ?? [] {
            guard !remote.unknownVersion.contains(favorite.id), let record = FavoriteRecord(favorite) else { continue }
            // Deleted elsewhere since this edit: the next pull removes it.
            if let deletedAt = remote.tombstones[record.id], deletedAt >= record.modified { continue }
            if let current = remote.records[record.id], current.modified >= record.modified { continue }
            guard let data = try? record.encoded() else { continue }
            if write(data, forKey: FavoriteRecord.key(record.id), to: store, keys: &limits.keys, bytes: &limits.bytes) {
                remove(FavoriteRecord.tombstoneKey(record.id), from: store, keys: &limits.keys, bytes: &limits.bytes)
            } else {
                complete = false
            }
        }
        return complete
    }

    /// Local deletions not yet in iCloud (a refused one stays in `tombstones` for the next push). False when refused.
    private func pushTombstones(_ tombstones: inout [UUID: Int64], _ remote: RemoteFavorites, to store: any FavoriteSyncStore,
                                limits: inout (keys: Int, bytes: Int)) -> Bool {
        var complete = true
        for (id, deletedAt) in tombstones where !remote.unknownVersion.contains(id) {
            // Edited elsewhere after this deletion: that edit wins (the next pull brings it back).
            if let record = remote.records[id], record.modified > deletedAt { continue }
            if (remote.tombstones[id] ?? .min) >= deletedAt, remote.records[id] == nil { continue }
            guard let data = try? FavoriteTombstone(deleted: deletedAt).encoded() else { continue }
            if write(data, forKey: FavoriteRecord.tombstoneKey(id), to: store, keys: &limits.keys, bytes: &limits.bytes) {
                remove(FavoriteRecord.key(id), from: store, keys: &limits.keys, bytes: &limits.bytes)
            } else {
                complete = false
            }
        }
        return complete
    }

    /// Writes unless it would cross the store's limits. True when written.
    private func write(_ data: Data, forKey key: String, to store: any FavoriteSyncStore,
                       keys: inout Int, bytes: inout Int) -> Bool {
        let old = store.data(forKey: key).map { key.utf8.count + $0.count }
        let newKeys = keys + (old == nil ? 1 : 0)
        let newBytes = bytes - (old ?? 0) + key.utf8.count + data.count
        guard newKeys <= Self.maxKeys, newBytes <= Self.maxBytes else { return false }
        store.set(data, forKey: key)
        keys = newKeys
        bytes = newBytes
        return true
    }

    private func remove(_ key: String, from store: any FavoriteSyncStore,
                        keys: inout Int, bytes: inout Int) {
        guard let data = store.data(forKey: key) else { return }
        store.removeObject(forKey: key)
        keys -= 1
        bytes -= key.utf8.count + data.count
    }
}
