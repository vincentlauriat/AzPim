@testable import AzPim
import AzPimCore
import Foundation
import SwiftData
import Testing

/// « Deactivate group » (`RoleStore+FavoriteDeactivation`): which activations of an activation group it ends, the rules
/// of a row's Deactivate (5 minutes, offline), the summary, and the Shortcuts action's confirmation.
@MainActor
struct FavoriteDeactivationTests {
    let harness: Harness
    let account: Account
    let arm: FakeSource
    let owner = Fixture.eligibility("e1", role: "Owner")
    let reader = Fixture.eligibility("e2", role: "Reader")
    let contributor = Fixture.eligibility("e3", role: "Contributor")
    let auditor = Fixture.eligibility("e4", role: "Auditor")

    init() async throws {
        harness = try Harness()
        let (account, sources) = harness.addAccount()
        self.account = account
        arm = sources[0]
        await arm.set(eligible: [owner, reader, contributor, auditor])
    }

    private func id(_ eligibility: String) -> String { "\(account.id.uuidString)|\(eligibility)" }

    /// A group of Owner, Reader, Contributor (permanent only) and Auditor (not active); Global, outside the group, is
    /// active too.
    private func group() -> Favorite {
        let favorite = Favorite(name: "Morning", items: ["e1", "e2", "e3", "e4"].map {
            FavoriteItem(eligibleRoleId: id($0), duration: "PT1H")
        })
        harness.context.insert(favorite)
        return favorite
    }

    private func activate(recentReader: Bool = false) async {
        let outside = Fixture.eligibility("e5", role: "Global")
        let permanent = RemoteAssignment(id: "p3", source: .azureResource, roleDefinitionId: contributor.roleDefinitionId,
                                         roleName: "Contributor", scope: contributor.scope, scopeName: contributor.scopeName,
                                         type: .assigned, startAt: .now.addingTimeInterval(-86_400), endAt: nil,
                                         linkedEligibilityId: nil)
        await arm.set(eligible: [owner, reader, contributor, auditor, outside], assignments: [
            Fixture.activation(owner, instance: "i1"),
            Fixture.activation(reader, instance: "i2", start: .now.addingTimeInterval(recentReader ? -60 : -3600)),
            permanent,
            Fixture.activation(outside, instance: "i5")
        ])
        await harness.refresh()
    }

    /// Only the group's timed activations: not a permanent assignment, not a role outside the group, not one inactive.
    @Test func selectsTheGroupsActivationsOnly() async throws {
        await activate()
        let selection = harness.store.favoriteDeactivation(group())
        #expect(Set(selection.deactivatable.map(\.displayRoleName)) == ["Owner", "Reader"])
        #expect(selection.tooRecent.isEmpty)
        #expect(selection.roleIds == [id("e1"), id("e2")])
    }

    /// A role activated less than 5 minutes ago is listed apart, never sent, and the summary says why.
    @Test func aRecentActivationIsSkipped() async throws {
        await activate(recentReader: true)
        let favorite = group()
        let selection = harness.store.favoriteDeactivation(favorite)
        #expect(selection.deactivatable.map(\.displayRoleName) == ["Owner"])
        #expect(selection.tooRecent.map(\.displayRoleName) == ["Reader"])
        #expect(RoleStore.favoriteDeactivationMessage(selection).contains("Reader"))

        let text = await harness.store.deactivateFavorite(favorite)
        #expect(await arm.deactivateCount == 1)
        #expect(text == IntentSummary.deactivated([.init(name: "Owner"), .init(
            name: "Reader", error: String(localized: "Can't deactivate within 5 minutes of activation"))]))
        #expect(harness.store.favoriteToast?.favoriteId == favorite.id)
        #expect(harness.store.favoriteToast?.text == text)
    }

    /// Deactivates the group's activations, one request each, then the other activation is still there.
    @Test func deactivatesAndSumsUp() async throws {
        await activate()
        let favorite = group()
        let text = await harness.store.deactivateFavorite(favorite)
        #expect(text == IntentSummary.deactivated([.init(name: "Owner"), .init(name: "Reader")]))
        #expect(await arm.deactivateCount == 2)
        #expect(harness.store.intentRoles().filter(\.active).map(\.name) == ["Global"])
        #expect(harness.store.favoriteDeactivation(favorite).isEmpty)
        #expect(harness.store.runningFavorites.isEmpty)
        #expect(await harness.store.deactivateFavorite(favorite) == "No role of this activation group is active.")
        #expect(await arm.deactivateCount == 2)
    }

    /// Azure's error lands in the summary, by role.
    @Test func aFailureIsListed() async throws {
        await activate()
        await arm.set(deactivate: .failure(PIMError.http(status: 500, code: nil, message: "Boom")))
        let text = await harness.store.deactivateFavorite(group(), only: [id("e1")])
        #expect(await arm.deactivateCount == 1)
        #expect(text.hasPrefix(IntentSummary.deactivated([.init(name: "Owner", error: "x")]).components(separatedBy: " — ")[0]))
        #expect(text.contains("Owner: ") && text.contains("Boom"))
    }

    /// The Shortcuts action lists the roles first; declined, nothing is sent. A group with no active role asks nothing.
    @Test func theIntentConfirmsFirst() async throws {
        await activate()
        let favorite = group()
        var shown = ""
        await #expect(throws: RoleStore.intentCancelled) {
            try await harness.store.intentDeactivateFavorite(id: favorite.id, confirm: { shown = $0; return false })
        }
        #expect(shown.contains("Owner") && shown.contains("Reader") && !shown.contains("Global"))
        #expect(!shown.contains("Contributor"))
        #expect(await arm.deactivateCount == 0)

        let text = try await harness.store.intentDeactivateFavorite(id: favorite.id, confirm: { _ in true })
        #expect(text == IntentSummary.deactivated([.init(name: "Owner"), .init(name: "Reader")]))
        var asked = false
        let none = try await harness.store.intentDeactivateFavorite(id: favorite.id, confirm: { _ in asked = true; return true })
        #expect(none == "No role of this activation group is active.")
        #expect(!asked)
        await #expect(throws: RoleStore.IntentFailure.self) {
            try await harness.store.intentDeactivateFavorite(id: UUID(), confirm: { _ in true })
        }
    }
}
