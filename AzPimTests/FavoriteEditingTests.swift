@testable import AzPim
import AzPimCore
import Foundation
import SwiftData
import Testing

/// Favorite edits shared by the Mac and the iPhone (`RoleStore+FavoriteEditing`): naming, duplicates, order, items,
/// durations, and the notification the iPhone's widget snapshot follows.
@MainActor
struct FavoriteEditingTests {
    let harness: Harness
    let account: Account

    init() async throws {
        harness = try Harness()
        let (account, sources) = harness.addAccount()
        self.account = account
        await sources[0].set(eligible: [Fixture.eligibility("e1"), Fixture.eligibility("e2", role: "Reader")])
        await harness.refresh()
    }

    private var store: RoleStore { harness.store }

    private func favorites() throws -> [Favorite] {
        try harness.context.fetch(FetchDescriptor<Favorite>(sortBy: [SortDescriptor(\.sortOrder)]))
    }

    @Test func uniqueNamesSkipTakenOnesWhateverTheCase() {
        #expect(RoleStore.uniqueFavoriteName("Deploy", existing: []) == "Deploy")
        #expect(RoleStore.uniqueFavoriteName("Deploy", existing: ["deploy"]) == "Deploy 2")
        #expect(RoleStore.uniqueFavoriteName("Deploy", existing: ["Deploy", "DEPLOY 2"]) == "Deploy 3")
        // Bounded search: stops at the bound even if still taken.
        #expect(RoleStore.uniqueFavoriteName("A", existing: ["A", "A 2", "A 3"], maxIndex: 3) == "A 2")
    }

    @Test func newFavoriteIsNamedAfterTheRoleAndGoesLast() throws {
        let role = try #require(harness.role(account, "e1"))
        let first = store.newFavorite(with: role, among: try favorites())
        let second = store.newFavorite(with: role, among: try favorites())
        #expect(first.name == "Contributor")
        #expect(second.name == "Contributor 2")
        #expect(first.sortOrder == 0 && second.sortOrder == 1)
        #expect(second.items == [FavoriteItem(role: role, duration: "PT1H")])
        #expect(second.items.first?.roleKey == role.roleKey && second.items.first?.roleName == "Contributor")
    }

    @Test func longRoleNamesLeaveRoomForTheSuffix() throws {
        let role = try #require(harness.role(account, "e1"))
        role.roleName = String(repeating: "x", count: 60)
        let first = store.newFavorite(with: role, among: try favorites())
        let second = store.newFavorite(with: role, among: try favorites())
        #expect(first.name.count == 34)
        #expect(second.name == first.name + " 2")
        #expect(second.name.count <= 40)
    }

    @Test func addingARoleTwiceIsANoOp() throws {
        let reader = try #require(harness.role(account, "e2"))
        let favorite = store.newFavorite(with: try #require(harness.role(account, "e1")), among: [])
        #expect(store.add(reader, to: favorite))
        #expect(!store.add(reader, to: favorite))
        #expect(favorite.items.map(\.eligibleRoleId) == [harness.role(account, "e1")?.id, reader.id].compactMap { $0 })
    }

    @Test func moveRenumbersTheOrder() throws {
        let role = try #require(harness.role(account, "e1"))
        for _ in 0..<3 { store.newFavorite(with: role, among: try favorites()) }
        store.moveFavorites(try favorites(), from: IndexSet(integer: 2), to: 0)
        #expect(try favorites().map(\.name) == ["Contributor 3", "Contributor", "Contributor 2"])
        #expect(try favorites().map(\.sortOrder) == [0, 1, 2])
    }

    @Test func removeItemAndDelete() throws {
        let contributor = try #require(harness.role(account, "e1"))
        let favorite = store.newFavorite(with: contributor, among: [])
        store.add(try #require(harness.role(account, "e2")), to: favorite)
        store.removeItem(contributor.id, from: favorite)
        #expect(favorite.items.map(\.eligibleRoleId) == [harness.role(account, "e2")?.id])
        store.delete(favorite)
        #expect(try favorites().isEmpty)
    }

    @Test func renameIsValidated() throws {
        let role = try #require(harness.role(account, "e1"))
        let favorite = store.newFavorite(with: role, among: [])
        #expect(store.rename(favorite, to: "  ", others: []) == .failure(.empty("name")))
        #expect(store.rename(favorite, to: "audit", others: ["Audit"]) == .failure(.duplicate("name")))
        #expect(favorite.name == "Contributor")
        #expect(store.rename(favorite, to: " Morning ", others: ["Audit"]) == .success("Morning"))
        #expect(favorite.name == "Morning")
    }

    @Test func durationIsStoredAndShownCappedByThePolicy() throws {
        let role = try #require(harness.role(account, "e1"))
        let favorite = store.newFavorite(with: role, among: [])
        store.setDuration(minutes: 150, roleId: role.id, in: favorite)
        #expect(favorite.items.first?.duration == "PT2H30M")
        #expect(RoleStore.favoriteDurationMinutes(favorite, roleId: role.id, policyMax: "PT8H") == 150)
        #expect(RoleStore.favoriteDurationMinutes(favorite, roleId: role.id, policyMax: "PT1H") == 60)
        store.setDuration(minutes: 30, roleId: "unknown", in: favorite)
        #expect(favorite.items.count == 1)
    }

    @Test func everyEditIsAnnounced() throws {
        let role = try #require(harness.role(account, "e1"))
        final class Counter: @unchecked Sendable { var value = 0 }
        let posted = Counter()
        let observer = NotificationCenter.default.addObserver(forName: RoleStore.favoritesDidChange, object: store,
                                                              queue: nil) { _ in posted.value += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        let favorite = store.newFavorite(with: role, among: [])
        store.setDuration(minutes: 30, roleId: role.id, in: favorite)
        store.rename(favorite, to: "Renamed", others: [])
        store.rename(favorite, to: "Renamed", others: [])   // unchanged: nothing saved
        store.delete(favorite)
        #expect(posted.value == 4)
    }

    // MARK: - Portable favorites (sync model)

    private static let epoch = Date(timeIntervalSince1970: 0)

    /// Each edit dates the favorite it changed (last-writer-wins later); an edit that changes nothing does not.
    @Test func everyEditBumpsModifiedAt() throws {
        let contributor = try #require(harness.role(account, "e1")), reader = try #require(harness.role(account, "e2"))
        let favorite = store.newFavorite(with: contributor, among: [])
        #expect(favorite.modifiedAt > Self.epoch)
        let edits: [(String, () -> Void)] = [
            ("add", { self.store.add(reader, to: favorite) }),
            ("duration", { self.store.setDuration(minutes: 30, roleId: reader.id, in: favorite) }),
            ("justification", { self.store.setJustification("Ops", roleId: reader.id, in: favorite) }),
            ("rename", { self.store.rename(favorite, to: "Renamed", others: []) }),
            ("remove", { self.store.removeItem(reader.id, from: favorite) })
        ]
        for (name, edit) in edits {
            favorite.modifiedAt = Self.epoch
            edit()
            #expect(favorite.modifiedAt > Self.epoch, "\(name)")
        }
        favorite.modifiedAt = Self.epoch
        store.rename(favorite, to: "Renamed", others: [])   // unchanged
        store.add(contributor, to: favorite)               // already there
        store.setDuration(minutes: 30, roleId: contributor.id, in: favorite)
        favorite.modifiedAt = Self.epoch
        store.setDuration(minutes: 30, roleId: contributor.id, in: favorite)        // same duration
        store.setJustification("", roleId: contributor.id, in: favorite)           // still none
        store.setJustification("Ops", roleId: contributor.id, in: favorite)
        favorite.modifiedAt = Self.epoch
        store.setJustification("Ops", roleId: contributor.id, in: favorite)        // same text
        #expect(favorite.modifiedAt == Self.epoch)
    }

    @Test func moveBumpsOnlyTheFavoritesItRenumbers() throws {
        let role = try #require(harness.role(account, "e1"))
        for _ in 0..<3 { store.newFavorite(with: role, among: try favorites()) }
        for favorite in try favorites() { favorite.modifiedAt = Self.epoch }
        store.moveFavorites(try favorites(), from: IndexSet(integer: 1), to: 0)   // swaps the first two
        let dated = try favorites().map { $0.modifiedAt > Self.epoch }
        #expect(try favorites().map(\.name) == ["Contributor 2", "Contributor", "Contributor 3"])
        #expect(dated == [true, true, false])
    }

    /// An item written on another device: another account UUID in its local id, the same portable key.
    private func foreignItem(_ role: EligibleRole) -> FavoriteItem {
        var item = FavoriteItem(role: role, duration: "PT2H", justification: "Ops")
        item.eligibleRoleId = "\(UUID().uuidString)|\(role.remoteId)"
        return item
    }

    @Test func aForeignItemRunsAndIsRewrittenAtTheNextRefresh() async throws {
        let role = try #require(harness.role(account, "e1"))
        let item = foreignItem(role)
        let favorite = Favorite(name: "From the iPhone", items: [item])
        favorite.modifiedAt = Self.epoch
        harness.context.insert(favorite)
        #expect(store.favoriteRole(for: item)?.id == role.id)
        await harness.refresh()
        #expect(favorite.items.map(\.eligibleRoleId) == [role.id])
        #expect(favorite.items.first?.duration == "PT2H" && favorite.items.first?.justification == "Ops")
        #expect(favorite.modifiedAt == Self.epoch)   // a rewrite, not an edit
    }

    @Test func refreshBackfillsItemsFromBefore21AndKeepsItemsNotOnThisDevice() async throws {
        let role = try #require(harness.role(account, "e1"))
        var elsewhere = foreignItem(role)
        elsewhere.roleKey = FavoriteItem.roleKey(tenantId: "other-tenant", objectId: "oid-1", matchKey: role.remote.matchKey)
        let favorite = Favorite(name: "Mixed", items: [FavoriteItem(eligibleRoleId: role.id, duration: "PT1H"), elsewhere])
        harness.context.insert(favorite)
        #expect(store.favoriteRole(for: elsewhere) == nil)
        await harness.refresh()
        #expect(favorite.items.count == 2)
        #expect(favorite.items.first?.roleKey == role.roleKey && favorite.items.first?.scopeName == "Scope e1")
        #expect(favorite.items.last == elsewhere)
    }

    /// The Mac signed in twice as the same user (Azure CLI, then Microsoft): both hold the item's key, the rewrite
    /// lands on the account in use, even when the superseded one sorts first.
    @Test func aForeignItemIsRewrittenToTheAccountInUse() async throws {
        let harness = try Harness()
        let (msal, msalSources) = harness.addAccount(.msal, sortOrder: 0, sources: [.azureResource, .entraRole])
        let (cli, _) = harness.addAccount(.azureCLI, sortOrder: 1)
        let lowest = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        harness.sources[lowest] = harness.sources.removeValue(forKey: cli.id)
        cli.id = lowest
        let eligibility = Fixture.eligibility("e1")
        await harness.sources[lowest]?[0].set(eligible: [eligibility])
        await msalSources[0].set(eligible: [eligibility])
        // The Azure CLI account loads its roles first (Microsoft sign-in offline), then the Microsoft one supersedes it.
        await msalSources[0].fail(with: URLError(.notConnectedToInternet))
        await harness.refresh()
        await msalSources[0].fail(with: nil)
        await harness.refresh()
        let viaCLI = try #require(harness.role(cli, "e1")), viaMSAL = try #require(harness.role(msal, "e1"))
        #expect(harness.store.supersession().isRetired(cli.id))
        let item = foreignItem(viaMSAL)
        let favorite = Favorite(name: "From the iPhone", items: [item])
        harness.context.insert(favorite)
        #expect(FavoriteResolution.role(for: item, among: [viaCLI, viaMSAL]) === viaCLI)   // lowest id
        #expect(harness.store.favoriteRole(for: item)?.id == viaMSAL.id)
        await harness.refresh()
        #expect(favorite.items.map(\.eligibleRoleId) == [viaMSAL.id])
    }

    /// A foreign item next to the local item of the same role (no rewrite: it would repeat the id) resolves to the same
    /// role: the run, its confirmation and the grouped sheet send it once, with the first item's choices.
    @Test func twoItemsOfTheSameRoleAreSentOnce() async throws {
        let role = try #require(harness.role(account, "e1"))
        let favorite = Favorite(name: "Twice", items: [FavoriteItem(role: role, duration: "PT1H", justification: "Mine"),
                                                          foreignItem(role)])
        harness.context.insert(favorite)
        await harness.refresh()
        #expect(favorite.items.count == 2)   // kept, not rewritten
        #expect(store.resolvedFavoriteItems(favorite.items).map { $0.role?.id } == [role.id])
        #expect(await store.favoriteRolesToSend(favorite).map(\.role.id) == [role.id])
        await store.run(favorite)
        #expect(harness.records().map(\.requestedDuration) == ["PT1H"])
        #expect(harness.records().map(\.justification) == ["Mine"])
    }
}
