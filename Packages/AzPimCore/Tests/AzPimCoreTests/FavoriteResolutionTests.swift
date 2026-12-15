import Foundation
import SwiftData
import Testing
@testable import AzPimCore

/// Portable favorite items: the role key, resolution on another device or sign-in, and the reconcile pass.
@MainActor
struct FavoriteResolutionTests {
    let container: ModelContainer
    var context: ModelContext { container.mainContext }

    init() throws {
        container = try AzPimStore.makeContainer(inMemory: true)
    }

    private func account(_ mode: SignInMode, tenantId: String = "Tenant-A", objectId: String = "Object-1") -> Account {
        let account = Account(mode: mode, upn: "ada@contoso.com", objectId: objectId, tenantId: tenantId)
        context.insert(account)
        return account
    }

    private func role(_ account: Account, _ remoteId: String = "sched-1", scope: String = "/subscriptions/SUB-1",
                      name: String = "Reader") -> EligibleRole {
        let role = EligibleRole(id: remoteId, account: account, source: .azureResource, roleDefinitionId: "RoleDef-R",
                                roleName: name, scope: scope, scopeName: "Prod", scopeType: "subscription")
        context.insert(role)
        return role
    }

    /// An item as another device writes it: its own account UUID in the local id, the same portable key.
    private func foreignItem(_ remote: RemoteEligibility, tenantId: String = "tenant-a", objectId: String = "object-1")
        -> FavoriteItem {
        var item = FavoriteItem(eligibleRoleId: "\(UUID().uuidString)|\(remote.id)", duration: "PT2H", justification: "Ops")
        item.roleKey = FavoriteItem.roleKey(tenantId: tenantId, objectId: objectId, matchKey: remote.matchKey)
        item.roleName = remote.roleName
        item.scopeName = remote.scopeName
        item.source = remote.source.rawValue
        return item
    }

    // MARK: - Role key

    @Test func roleKeyIsLowercasedAndLeavesTheSignInModeOut() {
        let cli = account(.azureCLI), msal = account(.msal, tenantId: "TENANT-A", objectId: "OBJECT-1")
        let viaCLI = role(cli), viaMSAL = role(msal)
        #expect(viaCLI.roleKey == "tenant-a|object-1|azureresource|roledef-r|/subscriptions/sub-1")
        #expect(viaCLI.roleKey == viaMSAL.roleKey)
        #expect(viaCLI.id != viaMSAL.id)
        #expect(FavoriteItem.roleKey(tenantId: "T", objectId: "O", matchKey: "A|B") == "t|o|a|b")
    }

    @Test func roleKeyDiffersByTenantUserAndScope() {
        let base = role(account(.msal))
        #expect(role(account(.msal, tenantId: "Tenant-B")).roleKey != base.roleKey)
        #expect(role(account(.msal, objectId: "Object-2")).roleKey != base.roleKey)
        #expect(role(account(.msal), "sched-2", scope: "/subscriptions/SUB-2").roleKey != base.roleKey)
    }

    @Test func noKeyWithoutATenantOrUserId() {
        #expect(role(account(.msal, tenantId: "")).roleKey == nil)
        #expect(role(account(.msal, objectId: "")).roleKey == nil)
        // Nothing to match by key: two such roles never stand for each other.
        let item = FavoriteItem(role: role(account(.azureCLI, objectId: "")))
        #expect(item.roleKey == nil)
        #expect(FavoriteResolution.role(for: FavoriteItem(eligibleRoleId: "gone"), among: [role(account(.msal, objectId: ""))]) == nil)
    }

    @Test func itemForARoleCarriesItsKeyAndDisplayFallbacks() {
        let reader = role(account(.msal))
        let item = FavoriteItem(role: reader, duration: "PT1H", justification: "Deploy")
        #expect(item.eligibleRoleId == reader.id)
        #expect(item.roleKey == reader.roleKey)
        #expect(item.roleName == "Reader" && item.scopeName == "Prod" && item.source == RoleSource.azureResource.rawValue)
        #expect(item.duration == "PT1H" && item.justification == "Deploy")
    }

    // MARK: - Stored blob compatibility

    @Test func itemsWrittenBefore21StillDecode() throws {
        let old = #"[{"justification":"Deploy","eligibleRoleId":"A|sched-1","duration":"PT4H"},"#
            + #"{"eligibleRoleId":"A|sched-2","duration":"PT1H"}]"#
        let items = try JSONDecoder().decode([FavoriteItem].self, from: Data(old.utf8))
        #expect(items == [FavoriteItem(eligibleRoleId: "A|sched-1", duration: "PT4H", justification: "Deploy"),
                          FavoriteItem(eligibleRoleId: "A|sched-2", duration: "PT1H")])
        #expect(items.allSatisfy { $0.roleKey == nil && $0.roleName == nil && $0.scopeName == nil && $0.source == nil })
    }

    @Test func newItemsRoundTrip() throws {
        let item = FavoriteItem(role: role(account(.msal)), duration: "PT1H")
        let decoded = try JSONDecoder().decode(FavoriteItem.self, from: JSONEncoder().encode(item))
        #expect(decoded == item)
    }

    // MARK: - Resolution

    @Test func localIdWinsOverTheKey() {
        let msal = account(.msal)
        let local = role(msal, "sched-1"), other = role(account(.azureCLI), "sched-1")
        var item = FavoriteItem(role: local)
        item.roleKey = other.roleKey   // same key: the local id decides
        #expect(FavoriteResolution.role(for: item, among: [other, local]) === local)
    }

    @Test func keyFindsTheRoleUnderAnotherAccountAndSignInMode() throws {
        let cli = account(.azureCLI)                   // this device: the Mac's Azure CLI sign-in
        let reader = role(cli)
        let item = foreignItem(reader.remote)          // written by the iPhone's Microsoft sign-in, another account UUID
        #expect(!item.eligibleRoleId.hasPrefix(cli.id.uuidString))
        #expect(FavoriteResolution.role(for: item, among: [reader]) === reader)
    }

    @Test func severalKeyMatchesPickTheLowestIdEveryTime() {
        let first = role(account(.azureCLI)), second = role(account(.msal))
        let item = foreignItem(first.remote)
        let expected = [first, second].min { $0.id < $1.id }
        #expect(FavoriteResolution.role(for: item, among: [first, second]) === expected)
        #expect(FavoriteResolution.role(for: item, among: [second, first]) === expected)
    }

    @Test func itemWithoutAMatchResolvesToNothing() {
        let reader = role(account(.msal))
        #expect(FavoriteResolution.role(for: foreignItem(reader.remote, tenantId: "tenant-z"), among: [reader]) == nil)
        // An item from before 2.1 (no key) whose local id is gone.
        #expect(FavoriteResolution.role(for: FavoriteItem(eligibleRoleId: "gone|sched-1"), among: [reader]) == nil)
    }

    // MARK: - Reconcile

    @Test func reconcileBackfillsKeysAndRewritesForeignIdsWithoutAnEdit() throws {
        let msal = account(.msal)
        let reader = role(msal), admin = role(msal, "sched-2", scope: "/", name: "Owner")
        let old = FavoriteItem(eligibleRoleId: reader.id, duration: "PT4H", justification: "Deploy")   // pre-2.1 item
        let foreign = foreignItem(admin.remote)
        let favorite = Favorite(name: "Morning", items: [old, foreign])
        favorite.modifiedAt = Date(timeIntervalSince1970: 42)
        context.insert(favorite)

        #expect(FavoriteResolution.reconcile([favorite], roles: [reader, admin]))
        #expect(favorite.items.map(\.eligibleRoleId) == [reader.id, admin.id])
        #expect(favorite.items.map(\.roleKey) == [reader.roleKey, admin.roleKey])
        #expect(favorite.items[0].roleName == "Reader" && favorite.items[1].roleName == "Owner")
        // What the user chose is kept.
        #expect(favorite.items.map(\.duration) == ["PT4H", "PT2H"])
        #expect(favorite.items.map(\.justification) == ["Deploy", "Ops"])
        #expect(favorite.modifiedAt == Date(timeIntervalSince1970: 42))
        // Second pass: nothing left to do.
        #expect(!FavoriteResolution.reconcile([favorite], roles: [reader, admin]))
    }

    @Test func reconcileKeepsItemsNotOnThisDevice() {
        let reader = role(account(.msal))
        let elsewhere = foreignItem(reader.remote, tenantId: "tenant-z")
        let legacy = FavoriteItem(eligibleRoleId: "gone|sched-9", duration: "PT1H")
        let favorite = Favorite(name: "Other tenant", items: [elsewhere, legacy])
        context.insert(favorite)
        #expect(!FavoriteResolution.reconcile([favorite], roles: [reader]))
        #expect(favorite.items == [elsewhere, legacy])
    }

    @Test func reconcileRewritesToTheRoleInUse() {
        let cli = account(.azureCLI), msal = account(.msal)
        let viaCLI = role(cli), viaMSAL = role(msal)
        let favorite = Favorite(name: "Morning", items: [foreignItem(viaCLI.remote)])
        context.insert(favorite)
        // The app maps a superseded Azure CLI role to the Microsoft sign-in that replaced it.
        FavoriteResolution.reconcile([favorite], roles: [viaCLI, viaMSAL]) { _ in viaMSAL }
        #expect(favorite.items.map(\.eligibleRoleId) == [viaMSAL.id])
    }

    @Test func reconcileNeverCreatesADuplicateId() {
        let reader = role(account(.msal))
        let mine = FavoriteItem(role: reader, duration: "PT1H")
        let foreign = foreignItem(reader.remote)
        let favorite = Favorite(name: "Twice", items: [mine, foreign])
        context.insert(favorite)
        FavoriteResolution.reconcile([favorite], roles: [reader])
        #expect(favorite.items.count == 2)
        #expect(favorite.items[0] == mine)
        #expect(favorite.items[1] == foreign)
    }

    @Test func newFavoriteIsDatedNow() {
        let before = Date.now
        let favorite = Favorite(name: "New", items: [])
        #expect(favorite.modifiedAt >= before && favorite.modifiedAt <= .now)
    }
}
