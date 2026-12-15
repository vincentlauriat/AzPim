import Foundation
import SwiftData
import Testing
@testable import AzPimCore

/// Review findings on favorites sync (PR #65): deletions that outlive their pruned tombstone, re-pushing after a pull,
/// twins with a third device's edit, the iCloud account identity, a failed save, and the reset of Delete All Local Data.
@MainActor
struct FavoriteSyncReviewTests {
    let container: ModelContainer
    let remote = FakeSyncStore()
    let defaults: UserDefaults
    final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }
    let clock = Clock()
    var context: ModelContext { container.mainContext }

    init() throws {
        container = try AzPimStore.makeContainer(inMemory: true)
        let suite = "FavoriteSyncReviewTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    private func engine() -> FavoriteSyncEngine {
        let clock = self.clock
        return FavoriteSyncEngine(store: remote, context: context, defaults: defaults, now: { clock.now })
    }

    @discardableResult
    private func local(_ name: String, id: UUID = UUID(), order: Int = 0, modified: Date? = nil) -> Favorite {
        var item = FavoriteItem(eligibleRoleId: "acct|\(name)", duration: "PT1H")
        item.roleKey = "t|o|\(name.lowercased())"
        let favorite = Favorite(name: name, items: [item], sortOrder: order)
        favorite.id = id
        favorite.modifiedAt = modified ?? clock.now
        context.insert(favorite)
        try? context.save()
        return favorite
    }

    private func record(id: UUID, name: String, order: Int = 0, modified: Date) -> FavoriteRecord {
        FavoriteRecord(id: id, name: name, sortOrder: order,
                       items: [.init(roleKey: "t|o|\(name.lowercased())", roleName: nil, scopeName: nil, source: nil,
                                     duration: "PT1H", justification: nil)],
                       modified: FavoriteRecord.milliseconds(modified))
    }

    private func names() throws -> [String] {
        try context.fetch(FetchDescriptor<Favorite>(sortBy: Favorite.displayOrder)).map(\.name)
    }

    // MARK: - 1. Deleted elsewhere, tombstone pruned

    @Test func aFavoriteDeletedElsewhereWhosePrunedTombstoneIsGoneIsNotPushedBack() throws {
        let gone = local("Gone"), kept = local("Kept", order: 1)
        let sync = engine()
        sync.activate()   // both pushed: this device has seen them in iCloud
        // Another device deleted "Gone" and, 31 days later, pruned its tombstone; this device was away all along.
        clock.now = clock.now.addingTimeInterval(31 * 86_400)
        remote.values[FavoriteRecord.key(gone.id)] = nil
        remote.handler?(FavoriteSyncChange(reason: .server))
        #expect(try names() == ["Kept"])
        #expect(remote.record(gone.id) == nil)
        #expect(remote.record(kept.id) != nil)
    }

    @Test func aFavoriteNeverPushedIsNotTakenAsDeleted() throws {
        let sync = engine()
        sync.activate()
        sync.setEnabled(false)
        let fresh = local("Made while off")
        local("Other", order: 1)
        sync.setEnabled(true)
        #expect(remote.record(fresh.id) != nil)
        #expect(try names() == ["Made while off", "Other"])
    }

    @Test func anEmptiedStoreDeletesNothing() throws {
        local("Mine")
        let sync = engine()
        sync.activate()
        remote.values = [:]   // signed out of iCloud while the app was not running
        remote.handler?(FavoriteSyncChange(reason: .server))
        #expect(try names() == ["Mine"])
    }

    // MARK: - 4. Pull then push

    @Test func anOlderRemoteCopyNotifiedFromOutsideIsReplacedByTheLocalOne() throws {
        let favorite = local("Deploy")
        let sync = engine()
        sync.activate()
        favorite.name = "Deploy prod"
        favorite.modifiedAt = clock.now.addingTimeInterval(60)
        try context.save()   // edited without the funnel's push (e.g. the push was refused)
        try remote.receive(record(id: favorite.id, name: "Deploy", modified: clock.now.addingTimeInterval(30)))
        #expect(favorite.name == "Deploy prod")
        #expect(remote.record(favorite.id)?.name == "Deploy prod")
    }

    // MARK: - 6. Twin and a third device

    @Test func aTwinKeepsTheThirdDevicesLaterEditOfItsOwnId() throws {
        let small = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let large = try #require(UUID(uuidString: "FFFFFFFF-0000-0000-0000-000000000000"))
        let twin = local("Prod", id: large, order: 0, modified: clock.now)
        remote.values[FavoriteRecord.key(small)] = try record(id: small, name: "Prod", modified: clock.now).encoded()
        remote.values[FavoriteRecord.key(large)] =
            try record(id: large, name: "Prod", order: 7, modified: clock.now.addingTimeInterval(120)).encoded()
        engine().activate()
        #expect(twin.id == small)
        #expect(twin.sortOrder == 7)   // the later edit of the retired id survives
        #expect(remote.record(small)?.sortOrder == 7)
        #expect(remote.record(large) == nil && remote.values[FavoriteRecord.tombstoneKey(large)] != nil)
    }

    // MARK: - 7. iCloud account identity

    @Test func theSameAccountSigningInAgainDoesNotHoldPushes() throws {
        remote.identity = Data("account-1".utf8)
        let sync = engine()
        sync.activate()
        remote.handler?(FavoriteSyncChange(reason: .accountChange))
        #expect(sync.status == .syncing)
        let favorite = local("After")
        sync.push()
        #expect(remote.record(favorite.id) != nil)
    }

    @Test func aFirstSignInDoesNotHoldPushes() {
        let sync = engine()
        sync.activate()   // no account yet
        remote.identity = Data("account-1".utf8)
        remote.handler?(FavoriteSyncChange(reason: .accountChange))
        #expect(sync.status == .syncing)
    }

    @Test func anotherAccountHoldsPushesEvenWhileTheAppWasClosed() {
        remote.identity = Data("account-1".utf8)
        engine().activate()
        remote.identity = Data("account-2".utf8)
        let relaunched = engine()
        relaunched.activate()
        #expect(relaunched.status == .accountChanged)
        let other = engine()
        remote.identity = Data("account-3".utf8)
        other.activate()
        remote.handler?(FavoriteSyncChange(reason: .accountChange))
        #expect(other.status == .accountChanged)
    }

    // MARK: - 10. Failed save

    @Test func aPullThatCannotBeSavedIsRolledBackAndNotAnnounced() throws {
        let favorite = local("Deploy")
        let sync = engine()
        var applied = 0
        sync.onApplied = { applied += 1 }
        sync.activate()
        sync.saveOverride = { throw CocoaError(.fileWriteUnknown) }
        try remote.receive(record(id: favorite.id, name: "Renamed", modified: clock.now.addingTimeInterval(60)))
        #expect(applied == 0)
        #expect(favorite.name == "Deploy")
    }

    // MARK: - 2. Delete All Local Data

    @Test func resetTurnsSyncOffForgetsTheDeviceStateAndLeavesICloud() throws {
        let favorite = local("Deploy")
        let sync = engine()
        sync.activate()
        sync.recordDeletion([UUID()])
        let before = remote.values
        sync.reset()
        #expect(sync.status == .off && !sync.isEnabled)
        #expect(defaults.object(forKey: FavoriteSyncEngine.tombstonesKey) == nil)
        #expect(defaults.object(forKey: FavoriteSyncEngine.seenKey) == nil)
        #expect(remote.values == before)
        context.delete(favorite)   // the wipe
        try context.save()
        remote.handler?(FavoriteSyncChange(reason: .server))
        #expect(try names().isEmpty)   // not brought back
        let relaunched = engine()
        relaunched.activate()
        #expect(try names().isEmpty && relaunched.status == .off)
    }
}
