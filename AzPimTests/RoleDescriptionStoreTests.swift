@testable import AzPim
import AzPimCore
import Foundation
import SwiftData
import Testing

/// A source answering descriptions only: first with the queued errors, then with `answer`.
actor DescriptionSource: PIMSource {
    let source: RoleSource
    var errors: [Error]
    let answer: RoleDescriptionInfo?
    private(set) var calls = 0

    init(_ source: RoleSource, errors: [Error] = [], answer: RoleDescriptionInfo?) {
        self.source = source
        self.errors = errors
        self.answer = answer
    }

    func roleDescription(roleDefinitionId: String, scope: String) async throws -> RoleDescriptionInfo? {
        calls += 1
        if !errors.isEmpty { throw errors.removeFirst() }
        return answer
    }

    func eligibilities() async throws -> [RemoteEligibility] { [] }
    func assignments() async throws -> [RemoteAssignment] { [] }
    func policy(for eligibility: RemoteEligibility) async throws -> RolePolicy { RolePolicy() }
    func activate(_ eligibility: RemoteEligibility, principalId: String, input: ActivationInput) async throws -> RequestOutcome {
        RequestOutcome(requestId: nil, status: .sent)
    }
    func deactivate(_ eligibility: RemoteEligibility, principalId: String) async throws -> RequestOutcome {
        RequestOutcome(requestId: nil, status: .sent)
    }
    func pendingRequests() async throws -> [RemoteRequest] { [] }
    func status(ofRequest id: String, action: ActivationAction) async throws -> RequestStatus { .sent }
    func cancel(request id: String) async throws {}
}

/// The store's role descriptions: lazy reads, cancellation, refresh seeding, permanent rows and Delete All Local Data.
@MainActor
struct RoleDescriptionStoreTests {
    let harness: Harness
    let account: Account
    /// A custom role: no curated text in any language, so the store's own answer is what shows.
    let customRole = "/subscriptions/s1/providers/Microsoft.Authorization/roleDefinitions/\(UUID().uuidString)"

    init() throws {
        harness = try Harness()
        account = harness.addAccount().0
    }

    private func row(_ source: DescriptionSource) -> RoleRow {
        harness.store.makeSources = { _, _, _ in [source] }
        let role = EligibleRole(id: "e1", account: account, source: .azureResource, roleDefinitionId: customRole,
                                roleName: "App Deployer", scope: "/subscriptions/s1", scopeName: "s1", scopeType: "subscription")
        harness.context.insert(role)
        return RoleRow(role: role, assignment: nil)
    }

    @Test func aCancelledReadIsRetriedButARefusedOneIsNot() async throws {
        let source = DescriptionSource(.azureResource, errors: [CancellationError(), PIMError.http(status: 403, code: nil, message: "no")],
                                       answer: RoleDescriptionInfo(text: "Deploys the app.", isBuiltIn: false))
        let row = row(source)
        await harness.store.ensureDescription(for: row)   // cancelled: not remembered as failed
        await harness.store.ensureDescription(for: row)   // refused: remembered for this launch
        await harness.store.ensureDescription(for: row)
        #expect(await source.calls == 2)
        #expect(harness.store.explanation(for: row) == nil)
    }

    @Test func aReadIsCachedAndForgottenWithTheLocalData() async throws {
        let source = DescriptionSource(.azureResource, answer: RoleDescriptionInfo(text: "Deploys the app.", isBuiltIn: false))
        let row = row(source)
        await harness.store.ensureDescription(for: row)
        await harness.store.ensureDescription(for: row)
        #expect(await source.calls == 1)
        #expect(harness.store.explanation(for: row) == RoleExplanation(text: "Deploys the app.", origin: .tenant))

        harness.store.forgetDescriptions()
        #expect(harness.store.explanation(for: row) == nil)
        #expect(harness.store.descriptions.loaded)
    }

    @Test func theRefreshSeedsPermanentRowsAndForgetsRemovedAccounts() throws {
        let definition = "/subscriptions/s1/providers/Microsoft.Authorization/roleDefinitions/\(UUID().uuidString)"
        var snapshot = AccountSnapshot()
        snapshot.assignments = [RemoteAssignment(id: "p1", source: .azureResource, roleDefinitionId: definition,
                                                 roleName: "Custom", scope: "/subscriptions/s1", scopeName: "s1",
                                                 type: .assigned, startAt: .now, endAt: nil, linkedEligibilityId: nil,
                                                 roleDescription: RoleDescriptionInfo(text: "Tenant text.", isBuiltIn: false))]
        harness.store.apply(snapshot, to: account, failedSources: [])
        let permanent = try #require(account.activeAssignments.first)
        #expect(harness.store.explanation(for: RoleRow(permanent: permanent))?.text == "Tenant text.")

        harness.store.forgetRemovedAccounts(keeping: [])
        #expect(harness.store.descriptions.cache.definitions.isEmpty)
    }
}
