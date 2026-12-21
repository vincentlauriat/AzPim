import Foundation
import SwiftData
import Testing
@testable import AzPimCore

/// Names a refresh changed travel to the other device (`FavoriteSyncEngine.pushRenamed`), without devices rewriting each other's
/// record forever, and without undoing a real edit made meanwhile on the other device.
@MainActor
struct FavoriteRenameSyncTests {
    /// One device: its store, its iCloud view, its engine, and the role it reads from Azure.
    @MainActor final class Device {
        let container: ModelContainer
        let cloud = FakeSyncStore()
        let sync: FavoriteSyncEngine
        let role: EligibleRole
        var context: ModelContext { container.mainContext }

        /// `tenantId`: another tenant than the Mac's, the group's role is not on this device.
        init(_ mode: SignInMode, tenantId: String = "Tenant-A") throws {
            container = try AzPimStore.makeContainer(inMemory: true)
            let defaults = try #require(UserDefaults(suiteName: "FavoriteRenameSyncTests.\(UUID().uuidString)"))
            let account = Account(mode: mode, upn: "ada@contoso.com", objectId: "Object-1", tenantId: tenantId)
            container.mainContext.insert(account)
            role = EligibleRole(id: "sched-1", account: account, source: .azureResource, roleDefinitionId: "RoleDef-R",
                                roleName: "Reader", scope: "/subscriptions/SUB-1", scopeName: "Prod", scopeType: "subscription")
            container.mainContext.insert(role)
            sync = FavoriteSyncEngine(store: cloud, context: container.mainContext, defaults: defaults)
            // As the app's `favoritesPulled`: reconcile without nudging, then push.
            sync.onApplied = { [unowned self] in
                FavoriteResolution.reconcile(favorites(), roles: [role])
                sync.push()
            }
        }

        func favorites() -> [Favorite] { (try? context.fetch(FetchDescriptor<Favorite>())) ?? [] }

        /// As the app's refresh: Azure's names, then the groups whose names changed are nudged and pushed. `failed`: the
        /// role's source did not answer, its cached name stays and is not trusted.
        func refresh(roleName: String, failed: Bool = false) {
            if !failed { role.roleName = roleName }
            FavoriteResolution.reconcile(favorites(), roles: [role])
            sync.pushRenamed(readFresh: failed ? [] : Set([role.roleKey].compactMap { $0 }))
        }
    }

    /// iCloud delivers until nothing is left; returns the rounds it took.
    @discardableResult
    private func settle(_ mac: Device, _ phone: Device) -> Int {
        var rounds = 0
        while FakeSyncStore.exchange(mac.cloud, phone.cloud), rounds < 10 { rounds += 1 }
        return rounds
    }

    /// A Mac on the Azure CLI and an iPhone on Microsoft sign-in (different local ids), one group synced between them.
    /// `phoneHasRole` false: the iPhone is not signed in to the group's tenant, it shows the names the group carries.
    private func pair(edited: Date, phoneHasRole: Bool = true) throws -> (mac: Device, phone: Device) {
        let mac = try Device(.azureCLI), phone = try Device(.msal, tenantId: phoneHasRole ? "Tenant-A" : "Tenant-B")
        let group = Favorite(name: "Morning", items: [FavoriteItem(role: mac.role, duration: "PT1H")])
        group.modifiedAt = edited
        mac.context.insert(group)
        mac.sync.activate()
        phone.sync.activate()
        settle(mac, phone)
        #expect((phone.favorites().first?.items.first?.eligibleRoleId == phone.role.id) == phoneHasRole)
        return (mac, phone)
    }

    /// The iPhone has no account in the role's tenant: the group shows the names the Mac read last.
    @Test func aRenameReachesADeviceWithoutTheRole() throws {
        let (mac, phone) = try pair(edited: .now.addingTimeInterval(-3600), phoneHasRole: false)
        mac.refresh(roleName: "Reader v2")
        #expect(settle(mac, phone) < 10)
        #expect(phone.favorites().first?.items.first?.roleName == "Reader v2")
        let writes = (mac.cloud.writes, phone.cloud.writes)
        for _ in 0..<3 {
            phone.refresh(roleName: "Other")
            mac.refresh(roleName: "Reader v2")
            settle(mac, phone)
        }
        #expect(mac.cloud.writes == writes.0 && phone.cloud.writes == writes.1)
    }

    /// Both read the new name from Azure: after one round each, nothing more is written however often they refresh.
    @Test func devicesWithTheRoleSettle() throws {
        let (mac, phone) = try pair(edited: .now.addingTimeInterval(-3600))
        mac.refresh(roleName: "Reader v2")
        settle(mac, phone)
        phone.refresh(roleName: "Reader v2")
        settle(mac, phone)
        let writes = (mac.cloud.writes, phone.cloud.writes)
        for _ in 0..<3 {
            phone.refresh(roleName: "Reader v2")
            mac.refresh(roleName: "Reader v2")
            #expect(settle(mac, phone) < 10)
        }
        #expect(mac.cloud.writes == writes.0 && phone.cloud.writes == writes.1)
        #expect(mac.favorites().first?.items.first?.roleName == "Reader v2")
        #expect(phone.favorites().first?.items.first?.roleName == "Reader v2")
    }

    @Test func aRealEditOnTheOtherDeviceWinsOverARename() throws {
        let base = Date.now.addingTimeInterval(-3600)
        let (mac, phone) = try pair(edited: base, phoneHasRole: false)
        // The iPhone changes the duration a minute ago; the Mac has not received it when its refresh renames the role.
        let onPhone = try #require(phone.favorites().first)
        onPhone.items[0].duration = "PT3H"
        onPhone.modifiedAt = .now.addingTimeInterval(-60)
        phone.sync.push()
        mac.refresh(roleName: "Reader v2")
        settle(mac, phone)
        #expect(mac.favorites().first?.items.first?.duration == "PT3H")
        #expect(phone.favorites().first?.items.first?.duration == "PT3H")
        // The Mac's next refresh sends the name again, on top of the iPhone's edit.
        mac.refresh(roleName: "Reader v2")
        settle(mac, phone)
        #expect(phone.favorites().first?.items.first?.roleName == "Reader v2")
        #expect(phone.favorites().first?.items.first?.duration == "PT3H")
    }

    /// The iPhone's source fails while it still holds the old name: it must not send it over the Mac's new one.
    @Test func aCachedNameIsNeverSentBack() throws {
        let (mac, phone) = try pair(edited: .now.addingTimeInterval(-3600))
        mac.refresh(roleName: "Reader v2")
        settle(mac, phone)
        let writes = phone.cloud.writes
        phone.refresh(roleName: "Reader v2", failed: true)
        settle(mac, phone)
        #expect(phone.cloud.writes == writes)
        #expect(mac.favorites().first?.items.first?.roleName == "Reader v2")
    }

    @Test func nudgeAddsOneMillisecond() {
        let group = Favorite(name: "Morning", items: [])
        group.modifiedAt = FavoriteRecord.date(1_000)
        group.nudge()
        #expect(FavoriteRecord.milliseconds(group.modifiedAt) == 1_001)
    }
}
