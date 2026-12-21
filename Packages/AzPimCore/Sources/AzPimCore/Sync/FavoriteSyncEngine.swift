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
/// - Push (after every local edit, after each reconcile, at start): local favorites newer than their remote copy (an
///   edit, or names a refresh changed: `pushRenamed`), and the local deletions (kept in `defaults` even while sync
///   is off, so a favorite deleted meanwhile does not come back).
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
    /// Favorite ids this device saw in iCloud or pushed there (`[uuid]`): one that vanishes from iCloud without a
    /// tombstone (pruned) was deleted elsewhere, not "never pushed".
    public static let seenKey = "favoritesSync.seen"
    /// Hash of the iCloud account identity last seen (`FavoriteSyncStore.identity`).
    public static let identityKey = "favoritesSync.identity"
    /// Every key the engine keeps in the user's defaults, the toggle included (`reset`).
    public static var defaultsKeys: [String] {
        [PreferenceKeys.favoritesSync, tombstonesKey, accountChangedKey, seenKey, identityKey]
    }

    public private(set) var status: Status = .off
    /// Last time this launch read iCloud's copy, and last time it left nothing to write there (diagnostics). The system
    /// exchanges with iCloud on its own schedule and does not say when.
    public private(set) var lastPull: Date?
    public private(set) var lastPush: Date?

    @ObservationIgnored let store: (any FavoriteSyncStore)?
    @ObservationIgnored let context: ModelContext
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private(set) var observing = false
    /// The last push stopped short of the limits.
    @ObservationIgnored private var quotaExceeded = false
    /// iCloud reported a quota violation: shown until sync is turned off (iCloud never says it is resolved).
    @ObservationIgnored private var quotaNotified = false
    /// Called after a pull changed the local favorites (saved): the app reconciles them and refreshes its widgets.
    @ObservationIgnored public var onApplied: (@MainActor () -> Void)?
    @ObservationIgnored private let logger = Logger(subsystem: "fr.vincentlauriat.azpim", category: "FavoriteSync")
    /// Replaces the save of a pull (tests make it fail).
    @ObservationIgnored var saveOverride: (() throws -> Void)?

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
        // An account switched while the app was not running holds pushes too.
        if identityChanged(atLaunch: true) { holdForAccountChange() }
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

    /// Foreground: asks iCloud for news, pulls, then pushes what is newer here (a pull never overwrites a newer local
    /// edit, and the push writes only strictly newer favorites: no echo).
    public func refreshFromCloud() {
        guard let store, observing else { return }
        store.synchronize()
        pull()
        push()
    }

    /// Delete All Local Data: sync off (the wipe must not be undone by the next pull) and this device's sync state
    /// forgotten. iCloud is left alone: other devices rely on it. Sync can be turned on again in Settings.
    public func reset() {
        stop()
        for key in Self.defaultsKeys { defaults.removeObject(forKey: key) }
        defaults.set(false, forKey: PreferenceKeys.favoritesSync)
        updateStatus()
    }

    func handle(_ change: FavoriteSyncChange) {
        guard observing else { return }
        switch change.reason {
        case .quotaViolation:
            logger.error("iCloud key-value storage quota exceeded: some favorites are not synced")
            quotaNotified = true
        case .accountChange:
            // The new account has seen none of this device's favorites: nothing may be deleted as "vanished".
            defaults.removeObject(forKey: Self.seenKey)
            if identityChanged(atLaunch: false) { holdForAccountChange() }
        case .server, .initialSync, .unknown:
            break
        }
        pull()
        push()
        updateStatus()
    }

    /// Never push this device's favorites into another account, never wipe them: pull the new account's favorites in
    /// and hold local ones back until the user turns sync off and on.
    private func holdForAccountChange() {
        logger.notice("iCloud account changed: favorites kept locally, pushing paused")
        defaults.removeObject(forKey: Self.seenKey)
        defaults.set(true, forKey: Self.accountChangedKey)
    }

    /// Whether the iCloud account is another one than the last seen, and records the current one. At launch: only a
    /// known account replaced by another known one. On an account-change notification: also when the account cannot
    /// be told (conservative), but not for a first sign-in nor the same account signing in again.
    private func identityChanged(atLaunch: Bool) -> Bool {
        let previous = defaults.data(forKey: Self.identityKey), current = store?.identity
        if let current { defaults.set(current, forKey: Self.identityKey) }
        // Another or no account: what this device saw in iCloud says nothing about this store.
        if previous != current { defaults.removeObject(forKey: Self.seenKey) }
        switch (previous, current) {
        case let (previous?, current?): return previous != current
        case (nil, _?): return false
        default: return !atLaunch
        }
    }

    var accountChanged: Bool { defaults.bool(forKey: Self.accountChangedKey) }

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

    private var seen: Set<UUID> {
        get { Set((defaults.stringArray(forKey: Self.seenKey) ?? []).compactMap(UUID.init(uuidString:))) }
        set { defaults.set(newValue.map(\.uuidString).sorted(), forKey: Self.seenKey) }
    }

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
        // Saved apart first: undoing a pull that cannot be saved must not undo anything else.
        if context.hasChanges {
            do { try context.save() } catch { return false }
        }
        let remote = RemoteFavorites(store)
        guard let locals = try? context.fetch(FetchDescriptor<Favorite>()) else { return false }
        // An empty store (signed out, a reset account) proves nothing was deleted: nothing is taken as vanished.
        let vanishable = remote.keyCount == 0 ? [] : seen
        let result = Self.apply(remote, to: locals, localTombstones: localTombstones, seen: vanishable, context: context)
        let remoteIds = Set(remote.records.keys).union(remote.tombstones.keys).union(remote.unknownVersion)
        guard result.changed else {
            seen = remoteIds.union(seen.intersection(locals.map(\.id)))
            lastPull = now()
            return false
        }
        do {
            if let saveOverride { try saveOverride() } else { try context.save() }
        } catch {
            let code = error as NSError
            logger.error("Favorites from iCloud not saved: \(code.domain, privacy: .public) \(code.code, privacy: .public)")
            context.rollback()
            return false
        }
        lastPull = now()
        let kept = (try? context.fetch(FetchDescriptor<Favorite>()))?.map(\.id) ?? []
        seen = remoteIds.union(seen.intersection(kept))
        if !result.retired.isEmpty {
            // A twin took the other device's id: its own id's record leaves iCloud. Its last edit was merged into the
            // surviving id, so the tombstone postdates it (or the push would keep the record as a later edit).
            let stamp = FavoriteRecord.milliseconds(now())
            var tombstones = localTombstones
            for id in result.retired { tombstones[id] = max(stamp, (remote.records[id]?.modified ?? .min) + 1) }
            localTombstones = tombstones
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
        var written: [UUID] = []
        var refused = !pushFavorites(remote, to: store, limits: &limits, written: &written)
        seen = seen.union(written)
        refused = !pushTombstones(&tombstones, remote, to: store, limits: &limits) || refused
        localTombstones = tombstones
        if refused { logger.error("Favorites not synced: iCloud key-value storage limits reached") }
        quotaExceeded = refused
        if !refused { lastPush = now() }
        updateStatus()
    }

    /// Local favorites newer than their iCloud copy. False when a write was refused (limits).
    private func pushFavorites(_ remote: RemoteFavorites, to store: any FavoriteSyncStore,
                               limits: inout (keys: Int, bytes: Int), written: inout [UUID]) -> Bool {
        var complete = true
        for favorite in (try? context.fetch(FetchDescriptor<Favorite>())) ?? [] {
            guard !remote.unknownVersion.contains(favorite.id), let record = FavoriteRecord(favorite) else { continue }
            // Deleted elsewhere since this edit: the next pull removes it.
            if let deletedAt = remote.tombstones[record.id], deletedAt >= record.modified { continue }
            if let current = remote.records[record.id], current.modified >= record.modified { continue }
            guard let data = try? record.encoded() else { continue }
            if write(data, forKey: FavoriteRecord.key(record.id), to: store, keys: &limits.keys, bytes: &limits.bytes) {
                remove(FavoriteRecord.tombstoneKey(record.id), from: store, keys: &limits.keys, bytes: &limits.bytes)
                written.append(record.id)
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

// MARK: - Diagnostics

extension FavoriteSyncEngine {
    /// Activation groups held back: one of their roles has not been seen on this device since AzPim 1.1 / 2.1.
    public var waitingCount: Int {
        ((try? context.fetch(FetchDescriptor<Favorite>())) ?? []).filter { FavoriteRecord($0) == nil }.count
    }
    /// An iCloud account is signed in on this device, as far as the system tells.
    public var hasCloudAccount: Bool { store?.identity != nil }
}
