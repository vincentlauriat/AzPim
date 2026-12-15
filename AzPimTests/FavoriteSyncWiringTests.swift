@testable import AzPim
import AzPimCore
import Foundation
import SwiftData
import Testing

/// In-memory stand-in for iCloud key-value storage.
@MainActor
private final class MemorySyncStore: FavoriteSyncStore {
    var values: [String: Data] = [:]
    var handler: (@MainActor @Sendable (FavoriteSyncChange) -> Void)?
    var identity: Data?

    func data(forKey key: String) -> Data? { values[key] }
    func set(_ data: Data, forKey key: String) { values[key] = data }
    func removeObject(forKey key: String) { values[key] = nil }
    var keys: [String] { Array(values.keys) }
    func synchronize() -> Bool { true }
    func startObserving(_ handler: @escaping @MainActor @Sendable (FavoriteSyncChange) -> Void) { self.handler = handler }
    func stopObserving() { handler = nil }

    func record(_ id: UUID) -> FavoriteRecord? {
        values[FavoriteRecord.key(id)].flatMap { try? JSONDecoder().decode(FavoriteRecord.self, from: $0) }
    }
}

/// Favorites sync as the apps wire it (`RoleStore+FavoriteSync`): edits and deletions push, a pull reconciles the items
/// and is announced to the widgets, the reconcile after a refresh lets favorites from before 2.1 go out.
@MainActor
struct FavoriteSyncWiringTests {
    let harness: Harness
    let account: Account
    private let cloud = MemorySyncStore()
    let defaults: UserDefaults

    init() async throws {
        harness = try Harness()
        let (account, sources) = harness.addAccount()
        self.account = account
        await sources[0].set(eligible: [Fixture.eligibility("e1"), Fixture.eligibility("e2", role: "Reader")])
        await harness.refresh()
        let suite = "FavoriteSyncWiringTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    private var store: RoleStore { harness.store }

    @Test func storesWithoutAnEngineNeverSync() throws {
        // The test host's own store (and the harness's): no engine, so no iCloud store is ever opened.
        #expect(store.favoriteSync == nil)
        #expect(SnapshotRunner.makeTestHostEnvironment()?.store.favoriteSync == nil)
    }

    @Test func editsAndDeletionsArePushed() throws {
        store.startFavoriteSync(store: cloud, defaults: defaults)
        let role = try #require(harness.role(account, "e1"))
        let favorite = store.newFavorite(with: role, among: [])
        #expect(cloud.record(favorite.id)?.items.first?.roleKey == role.roleKey)
        store.setDuration(minutes: 30, roleId: role.id, in: favorite)
        #expect(cloud.record(favorite.id)?.items.first?.duration == "PT30M")
        let id = favorite.id
        store.delete(favorite)
        #expect(cloud.record(id) == nil)
        #expect(cloud.values[FavoriteRecord.tombstoneKey(id)] != nil)
    }

    @Test func aPulledFavoriteResolvesAtOnceAndIsAnnounced() throws {
        store.startFavoriteSync(store: cloud, defaults: defaults)
        let role = try #require(harness.role(account, "e2"))
        let key = try #require(role.roleKey)
        final class Counter: @unchecked Sendable { var value = 0 }
        let posted = Counter()
        let observer = NotificationCenter.default.addObserver(forName: RoleStore.favoritesDidChange, object: store,
                                                              queue: nil) { _ in posted.value += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        let record = FavoriteRecord(id: UUID(), name: "From iPhone", sortOrder: 0,
                                    items: [.init(roleKey: key, roleName: "Reader", scopeName: nil, source: nil,
                                                  duration: "PT2H", justification: "On call")],
                                    modified: FavoriteRecord.milliseconds(.now))
        cloud.values[FavoriteRecord.key(record.id)] = try record.encoded()
        cloud.handler?(FavoriteSyncChange(reason: .server, keys: [FavoriteRecord.key(record.id)]))
        let favorite = try #require(try harness.context.fetch(FetchDescriptor<Favorite>()).first { $0.id == record.id })
        #expect(favorite.items.map(\.eligibleRoleId) == [role.id])   // reconciled to this device's role
        #expect(favorite.items.first?.justification == "On call")
        #expect(posted.value == 1)
        #expect(cloud.record(record.id) == record)   // not pushed back
    }

    @Test func aFavoriteFromBefore21GoesOutAfterTheRefreshGivesItItsKey() async throws {
        let role = try #require(harness.role(account, "e1"))
        let old = Favorite(name: "Old", items: [FavoriteItem(eligibleRoleId: role.id, duration: "PT1H")])
        old.modifiedAt = Date(timeIntervalSince1970: 0)
        harness.context.insert(old)
        try harness.context.save()
        store.startFavoriteSync(store: cloud, defaults: defaults)
        #expect(cloud.record(old.id) == nil)   // no key yet: held back (review L1)
        await harness.refresh()
        let key = try #require(role.roleKey)
        #expect(cloud.record(old.id)?.items.map(\.roleKey) == [key])
    }

    @Test func theToggleStopsAndResumesSync() throws {
        store.startFavoriteSync(store: cloud, defaults: defaults)
        let sync = try #require(store.favoriteSync)
        sync.setEnabled(false)
        let favorite = store.newFavorite(with: try #require(harness.role(account, "e1")), among: [])
        #expect(cloud.record(favorite.id) == nil)
        #expect(RoleStore.favoriteSyncMessage(sync.status) == nil)
        sync.setEnabled(true)
        #expect(cloud.record(favorite.id) != nil)
    }

    @Test func statusesThatNeedTheUserHaveAMessage() {
        #expect(RoleStore.favoriteSyncMessage(.syncing) == nil)
        #expect(RoleStore.favoriteSyncMessage(.quotaExceeded) != nil)
        #expect(RoleStore.favoriteSyncMessage(.accountChanged) != nil)
        #expect(RoleStore.favoriteSyncMessage(.unavailable) != nil)
    }
}
