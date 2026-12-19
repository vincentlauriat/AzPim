@testable import AzPim
import AzPimCore
import Foundation
import SwiftData
import Testing

/// Policies read a few at a time, accounts loaded side by side (1.2 / 2.2).
@MainActor
struct LoadingTests {
    /// How many operations run at once, and the most there were.
    actor Meter {
        private(set) var running = 0, peak = 0, total = 0
        func enter() { running += 1; total += 1; peak = max(peak, running) }
        func leave() { running -= 1 }
    }

    /// Opened by the test: what waits on it goes on.
    actor Door {
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func pass() async { if !isOpen { await withCheckedContinuation { waiting.append($0) } } }
        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    private func account(_ harness: Harness, roles count: Int, meter: Meter) async -> (Account, FakeSource) {
        let (account, sources) = harness.addAccount()
        await sources[0].set(eligible: (0..<count).map { Fixture.eligibility("e\($0)") })
        await sources[0].set(duringPolicy: {
            await meter.enter()
            try? await Task.sleep(for: .milliseconds(20))
            await meter.leave()
        })
        return (account, sources[0])
    }

    /// The comparison the roadmap asks for, with 20 ms per policy read: printed, only the counts are asserted.
    @Test(arguments: [10, 50, 100])
    func policiesAreReadFourAtATimeThenCached(count: Int) async throws {
        let harness = try Harness(), meter = Meter()
        let (account, _) = await account(harness, roles: count, meter: meter)
        await harness.refresh()
        #expect(account.eligibleRoles.allSatisfy { $0.policyFetchedAt != nil })
        #expect(await meter.total == count)
        #expect(await meter.peak == PolicyCache.maxConcurrentReads)
        let cold = try #require(harness.store.timing)
        #expect(cold.first != nil && cold.total != nil)

        await harness.refresh()
        #expect(await meter.total == count)   // cached for 24 h
        let warm = try #require(harness.store.timing)
        print("LOAD \(count) roles: first \(cold.first!), total \(cold.total!); cached: first \(warm.first!), total \(warm.total!)")
    }

    @Test func aThrottledReadStopsTheOthers() async throws {
        let harness = try Harness(), meter = Meter()
        let (_, source) = await account(harness, roles: 20, meter: meter)
        await source.set(policy: .failure(PIMError.throttled(retryAfter: 120)))
        await harness.refresh()
        #expect(await meter.total <= 2 * PolicyCache.maxConcurrentReads)
    }

    /// Pulled to refresh, then cancelled: the policies are read again at the next refresh, not an hour later.
    @Test func aCancelledReadIsNotAFailure() async throws {
        let harness = try Harness(), meter = Meter()
        let (account, source) = await account(harness, roles: 3, meter: meter)
        await source.set(policy: .failure(URLError(.cancelled)))
        await harness.refresh()
        await source.set(policy: .success(RolePolicy(maxDuration: "PT8H")))
        await harness.refresh()
        #expect(account.eligibleRoles.allSatisfy { $0.policyFetchedAt != nil })
    }

    /// No Azure role, and Entra roles wait for the admin consent: the refresh is over, nothing is loading any more.
    @Test func aMissingConsentDoesNotLookLikeLoading() async throws {
        let harness = try Harness()
        let (account, sources) = harness.addAccount(.msal, sources: [.azureResource, .entraRole])
        await sources[1].fail(with: TokenError.consentRequired)
        #expect(harness.store.isFirstLoad(account))
        await harness.refresh()
        #expect(account.lastRefreshAt == nil)
        #expect(!harness.store.isFirstLoad(account))
    }

    @Test func aSlowAccountDoesNotHoldTheOthersBack() async throws {
        let harness = try Harness(), door = Door()
        let (slow, slowSources) = harness.addAccount(objectId: "slow", tenantId: "t-slow")
        let (fast, fastSources) = harness.addAccount(objectId: "fast", tenantId: "t-fast", sortOrder: 1)
        await slowSources[0].set(eligible: [Fixture.eligibility("s1")])
        await slowSources[0].set(duringPolicy: { await door.pass() })
        await fastSources[0].set(eligible: [Fixture.eligibility("f1")])
        let refresh = Task { await harness.refresh() }
        for _ in 0..<200 where fast.eligibleRoles.first?.policyFetchedAt == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(fast.eligibleRoles.first?.policyFetchedAt != nil)
        #expect(harness.store.isRefreshing)
        #expect(slow.eligibleRoles.first?.policyFetchedAt == nil)
        await door.open()
        await refresh.value
        #expect(slow.eligibleRoles.first?.policyFetchedAt != nil)
    }

    /// The Microsoft sign-in decides whether the Azure CLI one is used: they never load at the same time.
    @Test func oneIdentityLoadsInTurn() throws {
        let harness = try Harness()
        let (cli, _) = harness.addAccount(.azureCLI, objectId: "A", tenantId: "T")
        let (other, _) = harness.addAccount(.msal, objectId: "b", tenantId: "t", sortOrder: 1)
        other.upn = "other@test"
        let (msal, _) = harness.addAccount(.msal, objectId: "a", tenantId: "t", sortOrder: 2)
        let (recreated, _) = harness.addAccount(.azureCLI, objectId: "c", tenantId: "t", sortOrder: 3)
        recreated.upn = "OTHER@test"   // another object id, the same person
        #expect(Set(RoleStore.refreshOrder([cli, other, msal, recreated])) == [[msal.id, cli.id], [other.id, recreated.id]])
    }
}

/// Last sync, states per source, and the report (1.2 / 2.2).
@MainActor
struct DiagnosticsTests {
    @Test func aFailedSourceMakesTheAccountStale() async throws {
        let harness = try Harness()
        let (account, sources) = harness.addAccount(.msal, sources: [.azureResource, .entraRole])
        await sources[0].set(eligible: [Fixture.eligibility("e1")])
        #expect(harness.store.state(of: .azureResource, for: account) == .notLoaded)
        #expect(harness.store.syncText(account) == nil)
        await harness.refresh()
        let synced = try #require(account.lastRefreshAt)
        #expect(harness.store.staleSince(account) == nil)
        #expect(harness.store.state(of: .entraRole, for: account) == .working)

        await sources[1].fail(with: URLError(.timedOut))
        await harness.refresh()
        #expect(harness.store.staleSince(account) == synced)
        #expect(harness.store.syncText(account)?.hasPrefix("Some roles may be out of date") == true)
        #expect(harness.store.state(of: .azureResource, for: account) == .working)
        #expect(harness.store.state(of: .entraRole, for: account) == .failed(.timedOut))

        await sources[1].fail(with: nil)
        await harness.refresh()
        #expect(harness.store.staleSince(account) == nil)
        #expect(try #require(account.lastRefreshAt) > synced)
    }

    @Test func theReportNamesNobody() async throws {
        let harness = try Harness()
        let (account, sources) = harness.addAccount()
        account.tenantName = "Contoso"
        await sources[0].set(eligible: [Fixture.eligibility("e1", role: "Secret Role")])
        await harness.refresh()
        await sources[0].fail(with: PIMError.http(status: 403, code: nil, message: "user@test may not read Contoso"))
        await harness.refresh()
        let report = harness.store.diagnosticReport([account], version: "1.2 (11)")
        #expect(report.contains("forbidden"))
        #expect(report.contains("1 eligible"))
        for secret in ["user@test", "Contoso", "Secret Role", "Scope e1", "tenant-1", "oid-1", account.id.uuidString] {
            #expect(!report.localizedCaseInsensitiveContains(secret), "\(secret)")
        }
    }
}

/// « Retry failed roles » of an activation group (1.2 / 2.2).
@MainActor
struct FavoriteRetryTests {
    @Test func onlyTheRefusedRolesAreSentAgain() async throws {
        let harness = try Harness()
        let (_, sources) = harness.addAccount()
        let arm = sources[0]
        await arm.set(eligible: [Fixture.eligibility("e1"), Fixture.eligibility("e2")])
        await arm.set(policy: .success(RolePolicy(maxDuration: "PT8H", requiresJustification: false)))
        await harness.refresh()
        let roles = try harness.context.fetch(FetchDescriptor<EligibleRole>()).sorted { $0.id < $1.id }
        let favorite = harness.store.newEmptyFavorite(among: [])
        roles.forEach { harness.store.add($0, to: favorite) }
        #expect(harness.store.retryCount(favorite) == 0)

        await arm.set(activate: [.failure(PIMError.http(status: 400, code: "Nope", message: "refused"))], for: "e2")
        await harness.store.run(favorite)
        #expect(await arm.activateCount == 2)
        #expect(harness.store.retryCount(favorite) == 1)

        await harness.store.retryFailedRoles(of: favorite)
        #expect(await arm.activateCount == 3)
        #expect(harness.store.retryCount(favorite) == 0)
        #expect(harness.store.activeActivations().count == 2)
        #expect(await harness.store.retryFailedRoles(of: favorite) == nil)
        #expect(await arm.activateCount == 3)
    }
    /// The failed role's Azure CLI account is replaced by a Microsoft sign-in before Retry: the same role is sent there.
    @Test func retryFollowsAReplacedAccount() async throws {
        let harness = try Harness()
        let (_, cli) = harness.addAccount(.azureCLI)
        let role = Fixture.eligibility("e1"), policy = RolePolicy(maxDuration: "PT8H", requiresJustification: false)
        await cli[0].set(eligible: [role])
        await cli[0].set(policy: .success(policy))
        await harness.refresh()
        let favorite = harness.store.newEmptyFavorite(among: [])
        harness.store.add(try #require(try harness.context.fetch(FetchDescriptor<EligibleRole>()).first), to: favorite)
        await cli[0].set(activate: [.failure(PIMError.http(status: 400, code: "Nope", message: "refused"))], for: "e1")
        await harness.store.run(favorite)

        let (_, msal) = harness.addAccount(.msal, sortOrder: 1)
        await msal[0].set(eligible: [role])
        await msal[0].set(policy: .success(policy))
        await harness.refresh()
        #expect(harness.store.retryCount(favorite) == 1)
        await harness.store.retryFailedRoles(of: favorite)
        #expect(await msal[0].activateCount == 1)
        #expect(await cli[0].activateCount == 1)
    }
}
