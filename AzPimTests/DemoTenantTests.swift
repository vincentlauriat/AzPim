@testable import AzPim
import AzPimCore
import Foundation
import SwiftData
import Testing

/// The store on the demo tenant (iPhone demo mode, `DemoPIMBackend` through `makeSources`): activate, Extend and
/// deactivate run their real paths and History records them, with no token and no network.
@MainActor
struct DemoTenantTests {
    let harness: Harness
    let account: Account
    let reader = Fixture.eligibility("e-reader", role: "Reader")

    init() async throws {
        harness = try Harness()
        account = harness.addAccount(.msal).0
        // Reader active for an hour (Azure refuses changes within 5 minutes of an activation), made by a request.
        let tenant = DemoPIMBackend(eligibilities: [reader], policies: ["e-reader": RolePolicy(maxDuration: "PT8H")],
                                    assignments: [Fixture.activation(reader, instance: "a-reader")],
                                    provisioningDelay: .zero, sleep: { _ in })
        harness.store.tokenProvider = { _ in DemoTokenProvider() }
        harness.store.makeSources = { _, _, _ in tenant.sources() }
        await harness.refresh()
        let record = ActivationRecord(account: account, eligibleRoleId: "\(account.id.uuidString)|e-reader", roleName: "Reader",
                                      scopeName: "Scope e-reader", source: .azureResource, action: .activate,
                                      requestedDuration: "PT1H", justification: "Audit")
        record.status = .provisioned
        record.sentAt = .now.addingTimeInterval(-3600)
        harness.context.insert(record)
    }

    @Test func extendDeactivateAndActivate() async throws {
        let role = try #require(harness.role(account, "e-reader"))
        #expect(harness.store.activeActivations().map(\.eligibleRole?.id) == [role.id])

        let text = await harness.store.extend(eligibleRoleId: role.id)
        #expect(text.hasPrefix("Extended until"), "\(text)")
        let extended = try #require(harness.store.activeActivations().first)
        #expect(extended.startAt > .now.addingTimeInterval(-60))

        // The extension just started: deactivate the role as the card does once it may (no 5-minute wait in the test).
        #expect(await harness.store.deactivate(extended))
        #expect(harness.store.activeActivations().isEmpty)

        let status = await harness.store.activate(role, input: ActivationInput(duration: "PT2H", justification: "Demo"))
        #expect(status == .provisioned)
        #expect(harness.store.activeActivations().map(\.eligibleRole?.id) == [role.id])
        #expect(harness.records().map(\.action) == [.activate, .deactivate, .extend, .deactivate, .activate])
        #expect(harness.records().allSatisfy { $0.status == .provisioned })
        #expect(harness.store.refreshErrors[account.id]?.isEmpty ?? true)
    }
}
