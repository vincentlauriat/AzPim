import Foundation
import SwiftData
import Testing
@testable import AzPimCore

@MainActor
struct FavoriteSyncTests {
    let container: ModelContainer
    let remote = FakeSyncStore()
    let defaults: UserDefaults
    var context: ModelContext { container.mainContext }
    /// Clock of the engine: tests move it.
    final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }
    let clock = Clock()

    init() throws {
        container = try AzPimStore.makeContainer(inMemory: true)
        let suite = "FavoriteSyncTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    private func engine(_ store: FakeSyncStore? = nil) -> FavoriteSyncEngine {
        let clock = self.clock
        return FavoriteSyncEngine(store: store ?? remote, context: context, defaults: defaults, now: { clock.now })
    }

    private func item(_ key: String, duration: String = "PT1H", justification: String? = "Ops") -> FavoriteItem {
        var item = FavoriteItem(eligibleRoleId: "\(UUID().uuidString)|\(key)", duration: duration,
                                justification: justification)
        item.roleKey = key
        item.roleName = "Reader"
        item.scopeName = "Prod"
        item.source = RoleSource.azureResource.rawValue
        return item
    }

    @discardableResult
    private func local(_ name: String, keys: [String] = ["t|o|a"], order: Int = 0, modified: Date? = nil) -> Favorite {
        let favorite = Favorite(name: name, items: keys.map { item($0) }, sortOrder: order)
        favorite.modifiedAt = modified ?? clock.now
        context.insert(favorite)
        try? context.save()
        return favorite
    }

    private func record(id: UUID = UUID(), name: String, keys: [String] = ["t|o|a"], order: Int = 0,
                        modified: Date) -> FavoriteRecord {
        FavoriteRecord(id: id, name: name, sortOrder: order,
                       items: keys.map { .init(roleKey: $0, roleName: "Reader", scopeName: "Prod", source: "azureResource",
                                               duration: "PT2H", justification: "Deploy") },
                       modified: FavoriteRecord.milliseconds(modified))
    }

    private func favorites() throws -> [Favorite] {
        try context.fetch(FetchDescriptor<Favorite>(sortBy: Favorite.displayOrder))
    }

    // MARK: - Wire format

    @Test func recordRoundTripsWithShortKeysAndExactMilliseconds() throws {
        let favorite = local("Deploy", modified: Date(timeIntervalSince1970: 1_800_000_000.123_456))
        let record = try #require(FavoriteRecord(favorite))
        let data = try record.encoded()
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains("\"v\":1") && json.contains("\"m\":1800000000123") && json.contains("\"k\":\"t|o|a\""))
        #expect(!json.contains("eligibleRoleId"))
        let decoded = try JSONDecoder().decode(FavoriteRecord.self, from: data)
        #expect(decoded == record)
        // ms → Date → ms is exact.
        #expect(FavoriteRecord.milliseconds(FavoriteRecord.date(decoded.modified)) == decoded.modified)
    }

    @Test func changeReasonsMapFromTheNotification() {
        #expect(FavoriteSyncChangeReason(rawReason: NSUbiquitousKeyValueStoreServerChange) == .server)
        #expect(FavoriteSyncChangeReason(rawReason: NSUbiquitousKeyValueStoreInitialSyncChange) == .initialSync)
        #expect(FavoriteSyncChangeReason(rawReason: NSUbiquitousKeyValueStoreQuotaViolationChange) == .quotaViolation)
        #expect(FavoriteSyncChangeReason(rawReason: NSUbiquitousKeyValueStoreAccountChange) == .accountChange)
        #expect(FavoriteSyncChangeReason(rawReason: nil) == .unknown)
    }

    @Test func aLaterWireVersionIsNeitherAppliedNorOverwritten() throws {
        let favorite = local("Deploy")
        let future = Data(#"{"v":2,"id":"\#(favorite.id.uuidString)","n":"Renamed","m":9999999999999,"x":true}"#.utf8)
        remote.values[FavoriteRecord.key(favorite.id)] = future
        remote.values[FavoriteRecord.key(UUID())] = Data(#"{"v":7}"#.utf8)
        let sync = engine()
        sync.activate()
        #expect(remote.values[FavoriteRecord.key(favorite.id)] == future)
        #expect(try favorites().map(\.name) == ["Deploy"])
    }

    // MARK: - Lifecycle

    @Test func observesBeforeSynchronizingAndIsOnByDefault() {
        let sync = engine()
        #expect(sync.isEnabled)
        sync.activate()
        #expect(remote.calls == ["observe", "synchronize"])
        #expect(sync.status == .syncing)
    }

    @Test func withoutAStoreSyncIsUnavailableAndDoesNothing() {
        let sync = FavoriteSyncEngine(store: nil, context: context, defaults: defaults)
        sync.activate()
        sync.push()
        #expect(sync.status == .unavailable)
        #expect(!sync.pull())
    }

    // MARK: - Push

    @Test func pushWritesNewerLocalFavoritesOnce() throws {
        let favorite = local("Deploy")
        let sync = engine()
        sync.activate()
        #expect(remote.record(favorite.id)?.name == "Deploy")
        let writes = remote.writes
        sync.push()
        #expect(remote.writes == writes)   // nothing newer: no second write
        favorite.name = "Deploy prod"
        favorite.modifiedAt = clock.now.addingTimeInterval(5)
        sync.push()
        #expect(remote.record(favorite.id)?.name == "Deploy prod")
        #expect(remote.writes == writes + 1)
    }

    @Test func aFavoriteWithAKeylessItemWaitsForItsKey() throws {
        let favorite = local("Old")
        favorite.items.append(FavoriteItem(eligibleRoleId: "acct|sched-9"))   // written before 2.1
        let sync = engine()
        sync.activate()
        #expect(remote.record(favorite.id) == nil)
        favorite.items[1].roleKey = "t|o|b"   // the reconcile found its role
        sync.push()
        #expect(remote.record(favorite.id)?.items.map(\.roleKey) == ["t|o|a", "t|o|b"])
    }

    // MARK: - Pull

    @Test func aNewerRemoteEditUpdatesTheRowByIdAndIsNotPushedBack() throws {
        let favorite = local("Deploy", keys: ["t|o|a"])
        let localId = favorite.items[0].eligibleRoleId
        let sync = engine()
        var applied = 0
        sync.onApplied = { applied += 1 }
        sync.activate()
        let writes = remote.writes
        try remote.receive(record(id: favorite.id, name: "Deploy all", keys: ["t|o|a", "t|o|b"], order: 3,
                                  modified: clock.now.addingTimeInterval(60)))
        let all = try favorites()
        #expect(all.count == 1)
        #expect(all[0] === favorite && favorite.name == "Deploy all" && favorite.sortOrder == 3)
        // The local id of a role already held is kept; a new one waits for the reconcile under its key.
        #expect(favorite.items.map(\.eligibleRoleId) == [localId, "t|o|b"])
        #expect(favorite.items[1].justification == "Deploy" && favorite.items[1].duration == "PT2H")
        #expect(FavoriteRecord.milliseconds(favorite.modifiedAt) == remote.record(favorite.id)?.modified)
        #expect(applied == 1)
        sync.push()
        #expect(remote.writes == writes)   // the other device's write is not counted: nothing pushed back
    }

    @Test func anOlderRemoteCopyIsIgnoredAndOverwritten() throws {
        let favorite = local("Deploy")
        try remote.receive(record(id: favorite.id, name: "Old name", modified: clock.now.addingTimeInterval(-60)))
        let sync = engine()
        sync.activate()
        #expect(favorite.name == "Deploy")
        #expect(remote.record(favorite.id)?.name == "Deploy")
    }

    @Test func aFavoriteFromTheOtherDeviceIsInsertedOnce() throws {
        let sync = engine()
        sync.activate()
        let incoming = record(name: "Night shift", modified: clock.now)
        try remote.receive(incoming, reason: .initialSync)
        try remote.receive(incoming)
        let all = try favorites()
        #expect(all.map(\.id) == [incoming.id])
        #expect(all[0].items.first?.roleKey == "t|o|a")
    }

    @Test func aTakenNameIsMadeUniqueInsteadOfMergingRows() throws {
        local("Deploy", keys: ["t|o|a"])
        let sync = engine()
        sync.activate()
        let other = record(name: "deploy", keys: ["t|o|z"], modified: clock.now)
        try remote.receive(other)
        #expect(try favorites().map(\.name).sorted() == ["Deploy", "deploy 2"])
        #expect(try favorites().count == 2)
    }

    @Test func theSameFavoriteMadeOnBothDevicesTakesTheSmallerId() throws {
        let mine = local("Deploy", keys: ["t|o|a", "t|o|b"])
        mine.id = try #require(UUID(uuidString: "FFFFFFFF-0000-0000-0000-000000000000"))
        let theirs = record(id: try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001")), name: "deploy",
                            keys: ["t|o|b", "t|o|a"], modified: clock.now.addingTimeInterval(-60))
        remote.values[FavoriteRecord.key(theirs.id)] = try theirs.encoded()
        let sync = engine()
        sync.activate()
        #expect(try favorites().map(\.id) == [theirs.id])
        #expect(mine.name == "Deploy")   // the local copy was newer
        #expect(remote.keys.filter { $0.hasPrefix(FavoriteRecord.favoritePrefix) } == [FavoriteRecord.key(theirs.id)])
    }

    /// Both devices had "Prod" before sync and pushed it under their own ids before seeing the other's (iCloud takes a
    /// minute): they still end with one favorite, the same id on both, and no "Prod 2".
    @Test func twinsAlreadyPushedFromBothDevicesConverge() throws {
        let other = try AzPimStore.makeContainer(inMemory: true)
        let otherDefaults = try #require(UserDefaults(suiteName: "FavoriteSyncTests.other.\(UUID().uuidString)"))
        let mine = local("Prod", keys: ["t|o|a"])
        let theirs = Favorite(name: "Prod", items: [item("t|o|a")])
        other.mainContext.insert(theirs)
        try other.mainContext.save()
        let smaller = min(mine.id.uuidString, theirs.id.uuidString)
        // Each device pushes alone first (the other's write has not arrived yet).
        let cloudA = FakeSyncStore(), cloudB = FakeSyncStore()
        let syncA = engine(cloudA)
        let clock = self.clock
        let syncB = FavoriteSyncEngine(store: cloudB, context: other.mainContext, defaults: otherDefaults, now: { clock.now })
        syncA.activate()
        syncB.activate()
        // Then iCloud delivers each side's writes to the other, until nothing is left to send.
        var rounds = 0
        while FakeSyncStore.exchange(cloudA, cloudB), rounds < 5 { rounds += 1 }
        #expect(rounds < 5)
        #expect(cloudA.values == cloudB.values)
        let onA = try favorites(), onB = try other.mainContext.fetch(FetchDescriptor<Favorite>())
        #expect(onA.map(\.name) == ["Prod"] && onB.map(\.name) == ["Prod"])
        #expect(onA.map(\.id.uuidString) == [smaller] && onB.map(\.id.uuidString) == [smaller])
        #expect(cloudA.keys.filter { $0.hasPrefix(FavoriteRecord.favoritePrefix) }.count == 1)
        #expect(cloudA.keys.filter { $0.hasPrefix(FavoriteRecord.tombstonePrefix) }.count == 1)
    }

    @Test func swappedNamesBothApply() throws {
        let first = local("A", order: 0), second = local("B", order: 1)
        let sync = engine()
        sync.activate()
        let later = clock.now.addingTimeInterval(60)
        remote.values[FavoriteRecord.key(first.id)] = try record(id: first.id, name: "B", modified: later).encoded()
        remote.values[FavoriteRecord.key(second.id)] = try record(id: second.id, name: "A", order: 1, modified: later).encoded()
        remote.handler?(FavoriteSyncChange(reason: .server))
        #expect(first.name == "B" && second.name == "A")
        try context.save()
        #expect(try favorites().count == 2)
    }

    @Test func tiesAreSortedByOrderThenName() throws {
        local("Zulu", order: 1)
        local("Alpha", order: 1)
        local("Mike", order: 0)
        #expect(try favorites().map(\.name) == ["Mike", "Alpha", "Zulu"])
    }
}

/// Deletions, the toggle, an iCloud account change and the quota.
extension FavoriteSyncTests {
    // MARK: - Deletions

    @Test func aLocalDeletionWritesATombstone() throws {
        let favorite = local("Deploy")
        let sync = engine()
        sync.activate()
        let id = favorite.id
        clock.now = clock.now.addingTimeInterval(10)
        sync.recordDeletion([id])
        context.delete(favorite)
        try context.save()
        sync.push()
        #expect(remote.record(id) == nil)
        #expect(remote.values[FavoriteRecord.tombstoneKey(id)] != nil)
    }

    @Test func aRemoteDeletionNewerThanTheLocalEditDeletes() throws {
        let kept = local("Edited later", modified: clock.now.addingTimeInterval(120))
        let gone = local("Deploy")
        let sync = engine()
        sync.activate()
        for id in [kept.id, gone.id] {
            remote.values[FavoriteRecord.key(id)] = nil
            remote.values[FavoriteRecord.tombstoneKey(id)] =
                try FavoriteTombstone(deleted: FavoriteRecord.milliseconds(clock.now.addingTimeInterval(60))).encoded()
        }
        remote.handler?(FavoriteSyncChange(reason: .server))
        #expect(try favorites().map(\.name) == ["Edited later"])
        sync.push()   // the later edit wins: it comes back, its tombstone goes
        #expect(remote.record(kept.id) != nil && remote.values[FavoriteRecord.tombstoneKey(kept.id)] == nil)
    }

    @Test func aDeletionWhileOffDoesNotComeBackWhenTurnedOn() throws {
        let favorite = local("Deploy")
        let sync = engine()
        sync.activate()
        sync.setEnabled(false)
        let id = favorite.id
        clock.now = clock.now.addingTimeInterval(10)
        sync.recordDeletion([id])
        context.delete(favorite)
        try context.save()
        #expect(remote.record(id) != nil)   // off: iCloud left alone
        sync.setEnabled(true)
        #expect(try favorites().isEmpty)
        #expect(remote.record(id) == nil && remote.values[FavoriteRecord.tombstoneKey(id)] != nil)
    }

    @Test func oldTombstonesArePruned() throws {
        let id = UUID()
        remote.values[FavoriteRecord.tombstoneKey(id)] =
            try FavoriteTombstone(deleted: FavoriteRecord.milliseconds(clock.now.addingTimeInterval(-31 * 86_400))).encoded()
        let recent = UUID()
        remote.values[FavoriteRecord.tombstoneKey(recent)] =
            try FavoriteTombstone(deleted: FavoriteRecord.milliseconds(clock.now.addingTimeInterval(-86_400))).encoded()
        engine().activate()
        #expect(remote.values[FavoriteRecord.tombstoneKey(id)] == nil)
        #expect(remote.values[FavoriteRecord.tombstoneKey(recent)] != nil)
    }

    // MARK: - Toggle, account, quota

    @Test func offStopsObservingAndPushingAndOnMerges() throws {
        let favorite = local("Deploy")
        let sync = engine()
        sync.activate()
        sync.setEnabled(false)
        #expect(sync.status == .off && remote.handler == nil && !sync.isEnabled)
        favorite.name = "Local edit"
        favorite.modifiedAt = clock.now.addingTimeInterval(10)
        sync.push()
        #expect(remote.record(favorite.id)?.name == "Deploy")   // remote untouched while off
        let incoming = record(name: "From iPhone", modified: clock.now)
        remote.values[FavoriteRecord.key(incoming.id)] = try incoming.encoded()
        sync.setEnabled(true)
        #expect(try favorites().map(\.name).sorted() == ["From iPhone", "Local edit"])
        #expect(remote.record(favorite.id)?.name == "Local edit")
    }

    @Test func anAccountChangeKeepsLocalFavoritesAndPushesNothingUntilReenabled() throws {
        let sync = engine()
        sync.activate()
        let mine = local("Mine")
        remote.values = [:]   // the new account's store
        let theirs = record(name: "New account's", modified: clock.now)
        try remote.receive(theirs, reason: .accountChange)
        #expect(sync.status == .accountChanged)
        #expect(try favorites().map(\.name).sorted() == ["Mine", "New account's"])
        sync.push()
        #expect(remote.record(mine.id) == nil)
        // The user turns sync off and on: consent to sync this device's favorites with the new account.
        sync.setEnabled(false)
        sync.setEnabled(true)
        #expect(sync.status == .syncing)
        #expect(remote.record(mine.id) != nil)
    }

    @Test func quotaViolationIsSurfacedAndLimitsRefuseWrites() throws {
        let sync = engine()
        sync.activate()
        remote.handler?(FavoriteSyncChange(reason: .quotaViolation))
        #expect(sync.status == .quotaExceeded)
        for index in 0..<FavoriteSyncEngine.maxKeys {
            remote.values[FavoriteRecord.tombstoneKey(UUID())] =
                try FavoriteTombstone(deleted: FavoriteRecord.milliseconds(clock.now) - Int64(index)).encoded()
        }
        let favorite = local("One too many")
        sync.push()
        #expect(remote.record(favorite.id) == nil)
        #expect(sync.status == .quotaExceeded)
    }
}
