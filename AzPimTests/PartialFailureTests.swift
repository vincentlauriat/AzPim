@testable import AzPim
import AzPimCore
import Foundation
import SwiftData
import Testing

/// Accounts that change, or answer in part, while requests run.
@MainActor
struct PartialFailureTests {
    private let input = ActivationInput(duration: "PT1H", justification: "Investigate")

    private func twoAccounts() async throws -> (Harness, [(Account, FakeSource)]) {
        let harness = try Harness()
        var list: [(Account, FakeSource)] = []
        for index in 0..<2 {
            let (account, sources) = harness.addAccount(objectId: "oid-\(index)", tenantId: "tenant-\(index)", sortOrder: index)
            await sources[0].set(eligible: [Fixture.eligibility("e\(index)")])
            list.append((account, sources[0]))
        }
        await harness.refresh()
        return (harness, list)
    }

    /// The account goes while Azure's answer to its activation is awaited: its history is not written again, and the
    /// other account still works.
    @Test func anAccountRemovedDuringItsActivationStaysRemoved() async throws {
        let (harness, accounts) = try await twoAccounts()
        let (removed, source) = accounts[0], removedId = removed.id
        await source.set(duringActivate: { @MainActor in
            harness.context.delete(removed)
            try? harness.context.save()
        })
        let role = try #require(harness.role(removed, "e0"))
        #expect(await harness.store.activate(role, input: input) == .provisioned)   // what Azure did is still said

        #expect(try harness.context.fetch(FetchDescriptor<Account>()).map(\.id) == [accounts[1].0.id])
        #expect(harness.records().isEmpty)
        let other = try #require(harness.role(accounts[1].0, "e1"))
        #expect(await harness.store.activate(other, input: input) == .provisioned)
        #expect(harness.store.refreshErrors[removedId] == nil)   // forgotten by the refresh that followed
    }

    /// The same during the checks of a deactivation Azure only accepted.
    @Test func anAccountRemovedDuringADeactivationCheckStaysRemoved() async throws {
        let (harness, accounts) = try await twoAccounts()
        let (removed, source) = accounts[0], eligibility = Fixture.eligibility("e0")
        await source.set(assignments: [Fixture.activation(eligibility, instance: "i0")])
        await harness.refresh()
        await source.set(deactivate: .success(RequestOutcome(requestId: "d", status: .sent)), removes: false)
        await source.set(requestStatus: .success(.sent))
        harness.duringSleep = {
            harness.duringSleep = nil
            harness.context.delete(removed)
            try? harness.context.save()
        }
        let row = try #require(harness.store.activeActivations().first)
        #expect(await harness.store.deactivate(row) == .unconfirmed)
        #expect(harness.records().isEmpty)
        #expect(harness.store.activeActivations().isEmpty)
    }

    /// One account is refused, the other goes through: the group says which, and only the refused role can be retried.
    @Test func aGroupAcrossAccountsReportsEachOne() async throws {
        let (harness, accounts) = try await twoAccounts()
        let favorite = harness.store.newEmptyFavorite(among: [])
        for (index, entry) in accounts.enumerated() {
            await entry.1.set(policy: .success(RolePolicy(maxDuration: "PT8H", requiresJustification: false)))
            harness.store.add(try #require(harness.role(entry.0, "e\(index)")), to: favorite)
        }
        for role in try harness.context.fetch(FetchDescriptor<EligibleRole>()) { _ = await harness.store.refreshPolicy(for: role) }
        await accounts[0].1.set(activate: [.failure(PIMError.http(status: 403, code: nil, message: "No"))], for: "e0")
        let outcome = await harness.store.runFavorite(favorite)
        #expect(outcome.results.map(\.status) == [nil, .provisioned])
        #expect(harness.store.favoriteRetry?.roleIds == [try #require(harness.role(accounts[0].0, "e0")).id])
        #expect(harness.store.activeActivations().count == 1)
    }

    /// Entra roles fail while Azure roles load: the first keep their cache, the second are current.
    @Test func aFailedSourceKeepsItsRowsOnly() async throws {
        let harness = try Harness()
        let (account, sources) = harness.addAccount(.msal, sources: [.azureResource, .entraRole])
        await sources[0].set(eligible: [Fixture.eligibility("arm")])
        await sources[1].set(eligible: [Fixture.eligibility("entra", source: .entraRole)])
        await harness.refresh()
        await sources[0].set(eligible: [Fixture.eligibility("arm2")])
        await sources[1].set(eligible: [])
        await sources[1].fail(with: URLError(.timedOut))
        await harness.refresh()
        #expect(Set(account.eligibleRoles.map(\.remoteId)) == ["arm2", "entra"])
        await sources[1].fail(with: nil)
        await harness.refresh()
        #expect(Set(account.eligibleRoles.map(\.remoteId)) == ["arm2"])
    }
}

/// What a refresh learns besides the roles.
@MainActor
struct RefreshExtrasTests {
    @Test func onlyBackgroundRefreshesAreCompared() async throws {
        let harness = try Harness()
        let (_, sources) = harness.addAccount()
        await sources[0].set(eligible: [Fixture.eligibility("e1"), Fixture.eligibility("e2")])
        await harness.refresh()
        await harness.refresh()
        await harness.store.refresh()   // the user's own: may wait in a sign-in window
        await sources[0].fail(with: URLError(.notConnectedToInternet))
        await harness.refresh()
        let entries = harness.store.loadTimes.load().entries
        #expect(entries.map(\.policies) == [2, 0])
        #expect(entries.map(\.roles) == [2, 2])
        #expect(entries.allSatisfy { $0.first <= $0.total })
    }

    /// Time spent waiting for the network, or policies that could not be read, would look like a slower AzPim.
    @Test func slowedRefreshesAreLeftOut() async throws {
        let harness = try Harness()
        let (account, sources) = harness.addAccount(.msal, sources: [.azureResource, .entraRole])
        await sources[0].set(eligible: [Fixture.eligibility("e1")])
        await sources[0].set(policy: .failure(URLError(.timedOut)))
        await harness.refresh()
        await sources[0].set(policy: .success(RolePolicy()))
        await sources[1].fail(with: URLError(.timedOut))
        await harness.refresh()
        #expect(harness.store.loadTimes.load().entries.isEmpty)
        // Refused for good: the rest of the refresh still counts.
        await sources[1].fail(with: PIMError.http(status: 403, code: nil, message: ""))
        await harness.refresh()
        #expect(harness.store.loadTimes.load().entries.count == 1)

        harness.context.delete(account)
        try harness.context.save()
        harness.store.pruneDurations()
        #expect(harness.store.loadTimes.load().entries.isEmpty)
    }

    private func refreshWithNames(_ harness: Harness) async {
        await harness.refresh()
        await harness.store.tenantNames?.value
    }

    /// A Microsoft sign-in gives no organization name: read once per launch, again only while the network is at fault.
    @Test(arguments: [URLError(.timedOut) as any Error, CancellationError(), PIMError.throttled(retryAfter: nil),
                      PIMError.http(status: 503, code: nil, message: "")])
    func theOrganizationNameIsReadOnce(failure: any Error) async throws {
        let harness = try Harness()
        let (microsoft, sources) = harness.addAccount(.msal, objectId: "a")
        let (cli, cliSources) = harness.addAccount(.azureCLI, objectId: "b", sortOrder: 1)
        cli.upn = "other@test"
        await sources[0].set(tenantName: .failure(failure))
        await refreshWithNames(harness)
        #expect(microsoft.tenantName == nil)
        await sources[0].set(tenantName: .success("Contoso"))
        await refreshWithNames(harness)
        await refreshWithNames(harness)
        #expect(microsoft.tenantName == "Contoso")
        #expect(await sources[0].tenantNameReads == 2)
        #expect(await cliSources[0].tenantNameReads == 0)
    }

    /// Entra roles refused for good and a policy that cannot be read: the Azure roles load, so the name is read.
    @Test func otherErrorsDoNotHideTheName() async throws {
        let harness = try Harness()
        let (account, sources) = harness.addAccount(.msal, sources: [.azureResource, .entraRole])
        await sources[0].set(eligible: [Fixture.eligibility("e1")])
        await sources[0].set(policy: .failure(PIMError.http(status: 403, code: nil, message: "")))
        await sources[1].fail(with: PIMError.http(status: 403, code: nil, message: ""))
        await sources[0].set(tenantName: .success("Contoso"))
        await refreshWithNames(harness)
        #expect(account.tenantName == "Contoso")
    }

    @Test func aRefusedNameKeepsTheKnownOne() async throws {
        let harness = try Harness()
        let (account, sources) = harness.addAccount(.msal)
        account.tenantName = "Contoso"
        await sources[0].set(tenantName: .failure(PIMError.http(status: 403, code: nil, message: "")))
        await refreshWithNames(harness)
        await refreshWithNames(harness)
        #expect(account.tenantName == "Contoso")
        #expect(await sources[0].tenantNameReads == 1)
        #expect(harness.store.refreshErrors[account.id]?.isEmpty == true)
    }
}
