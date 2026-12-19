import Foundation
import SwiftData
import Testing
@testable import AzPimCore

/// The demo tenant (iPhone demo mode): activations appear after the provisioning delay and go when deactivated or
/// expired; Azure's refusals the app relies on are reproduced.
struct DemoPIMBackendTests {
    private let reader = RemoteEligibility(id: "e-reader", source: .azureResource, roleDefinitionId: "def-reader",
                                           roleName: "Reader", scope: "/subs/s1", scopeName: "sub-demo",
                                           scopeType: "subscription", memberType: .direct)
    private let secReader = RemoteEligibility(id: "e-sec", source: .entraRole, roleDefinitionId: "def-sec",
                                              roleName: "Security Reader", scope: "/", scopeName: "Directory",
                                              scopeType: "directory", memberType: .direct)

    private func backend(assignments: [RemoteAssignment] = [], delays: DelayLog = DelayLog()) -> DemoPIMBackend {
        DemoPIMBackend(eligibilities: [reader, secReader],
                       policies: ["e-reader": RolePolicy(maxDuration: "PT2H"),
                                  "e-sec": RolePolicy(maxDuration: "PT8H", requiresTicket: true)],
                       assignments: assignments, provisioningDelay: .seconds(1.5),
                       sleep: { await delays.record($0) })
    }

    private func source(_ backend: DemoPIMBackend, _ kind: RoleSource) throws -> any PIMSource {
        try #require(backend.sources().first { $0.source == kind })
    }

    @Test func sourcesSplitTheRolesByKind() async throws {
        let backend = backend()
        #expect(backend.sources().map(\.source) == RoleSource.allCases)
        #expect(try await source(backend, .azureResource).eligibilities() == [reader])
        #expect(try await source(backend, .entraRole).eligibilities() == [secReader])
        #expect(try await source(backend, .pimGroup).eligibilities().isEmpty)
    }

    @Test func activationWaitsThenLastsItsDurationCappedByThePolicy() async throws {
        let delays = DelayLog()
        let arm = try source(backend(delays: delays), .azureResource)
        let before = Date.now
        let outcome = try await arm.activate(reader, principalId: "oid", input: ActivationInput(duration: "PT4H", justification: "Audit"))
        #expect(outcome.status == .provisioned)
        #expect(outcome.requestId != nil)
        #expect(await delays.durations == [.seconds(1.5)])
        let active = try await arm.assignments()
        #expect(active.count == 1)
        #expect(active.first?.type == .activated)
        #expect(active.first?.linkedEligibilityId == "e-reader")
        let length = try #require(active.first?.endAt).timeIntervalSince(before)
        #expect(length > 7190 && length < 7210)   // PT2H, the policy's maximum
    }

    @Test func aSecondActivationIsRefusedAsAlreadyActive() async throws {
        let arm = try source(backend(), .azureResource)
        let input = ActivationInput(duration: "PT1H", justification: "Audit")
        _ = try await arm.activate(reader, principalId: "oid", input: input)
        await #expect { try await arm.activate(reader, principalId: "oid", input: input) } throws: { error in
            ExtendPlan.isAlreadyActive(error)
        }
    }

    @Test func deactivationRemovesTheActivationSoItCanBeActivatedAgain() async throws {
        let arm = try source(backend(), .azureResource)
        let input = ActivationInput(duration: "PT1H", justification: "Audit")
        _ = try await arm.activate(reader, principalId: "oid", input: input)
        #expect(try await arm.deactivate(reader, principalId: "oid").status == .provisioned)
        #expect(try await arm.assignments().isEmpty)
        _ = try await arm.activate(reader, principalId: "oid", input: input)   // Extend: deactivate, then activate
        #expect(try await arm.assignments().count == 1)
        await #expect(throws: PIMError.self) { _ = try await arm.deactivate(secReader, principalId: "oid") }
    }

    @Test func policyRequirementsAreEnforced() async throws {
        let backend = backend()
        let arm = try source(backend, .azureResource), entra = try source(backend, .entraRole)
        await #expect(throws: PIMError.self) {
            _ = try await arm.activate(reader, principalId: "oid", input: ActivationInput(duration: "PT1H", justification: " "))
        }
        await #expect(throws: PIMError.self) {
            _ = try await entra.activate(secReader, principalId: "oid", input: ActivationInput(duration: "PT1H", justification: "x"))
        }
        let ticketed = ActivationInput(duration: "PT1H", justification: "x", ticketNumber: "INC-1", ticketSystem: "Demo")
        #expect(try await entra.activate(secReader, principalId: "oid", input: ticketed).status == .provisioned)
        #expect(try await entra.policy(for: secReader).requiresTicket)
    }

    @Test func expiredActivationsAreNotListed() async throws {
        let expired = RemoteAssignment(id: "old", source: .azureResource, roleDefinitionId: "def-reader", roleName: "Reader",
                                       scope: "/subs/s1", scopeName: "sub-demo", type: .activated,
                                       startAt: .now.addingTimeInterval(-7200), endAt: .now.addingTimeInterval(-60),
                                       linkedEligibilityId: "e-reader")
        let permanent = RemoteAssignment(id: "perm", source: .azureResource, roleDefinitionId: "def-x", roleName: "Owner",
                                         scope: "/subs/s1", scopeName: "sub-demo", type: .assigned,
                                         startAt: .now.addingTimeInterval(-86_400), endAt: nil, linkedEligibilityId: nil)
        let arm = try source(backend(assignments: [expired, permanent]), .azureResource)
        #expect(try await arm.assignments().map(\.id) == ["perm"])
    }

    @Test func nothingWaitsForApproval() async throws {
        let arm = try source(backend(), .azureResource)
        #expect(try await arm.pendingRequests().isEmpty)
        #expect(try await arm.status(ofRequest: "any", action: .activate) == .provisioned)
    }

    @Test func theDemoTokenProviderNeverReturnsAToken() async {
        await #expect(throws: TokenError.self) { _ = try await DemoTokenProvider().token(for: .arm, tenantId: nil, claims: nil) }
    }

    /// The tenant mirrors the cached rows under the same remote ids: the first refresh keeps them (favorites, History).
    @MainActor
    @Test func mirroringKeepsTheCachedIds() async throws {
        let container = try AzPimStore.makeContainer(inMemory: true)
        let context = container.mainContext
        let account = Account(mode: .msal, upn: "demo@contoso.example", objectId: "oid", tenantId: "tenant")
        context.insert(account)
        let role = EligibleRole(id: "e-reader", account: account, source: .azureResource, roleDefinitionId: "def-reader",
                                roleName: "Reader", scope: "/subs/s1", scopeName: "sub-demo", scopeType: "subscription")
        context.insert(role)
        role.policy = RolePolicy(maxDuration: "PT3H", requiresTicket: true)
        context.insert(ActiveAssignment(id: "a-reader", account: account, source: .azureResource, roleName: "Reader",
                                        scope: "/subs/s1", scopeName: "sub-demo", assignmentType: .activated,
                                        startAt: .now.addingTimeInterval(-60), endAt: .now.addingTimeInterval(3600),
                                        eligibleRole: role))
        try context.save()
        let arm = try source(DemoPIMBackend.mirroring(account), .azureResource)
        #expect(try await arm.eligibilities().map(\.id) == ["e-reader"])
        let active = try await arm.assignments()
        #expect(active.map(\.id) == ["a-reader"])
        #expect(active.first?.linkedEligibilityId == "e-reader")
        #expect(try await arm.policy(for: role.remote) == RolePolicy(maxDuration: "PT3H", requiresTicket: true))
    }
}

/// The waits a backend asked for (nothing actually waits).
private actor DelayLog {
    private(set) var durations: [Duration] = []

    func record(_ duration: Duration) {
        durations.append(duration)
    }
}
