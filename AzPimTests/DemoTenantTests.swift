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
        let tenant = DemoPIMBackend(eligibilities: [reader], policies: ["e-reader": RolePolicy(maxDuration: "PT8H")],
                                    provisioningDelay: .zero, sleep: { _ in })
        harness.store.tokenProvider = { _ in DemoTokenProvider() }
        harness.store.makeSources = { _, _, _ in tenant.sources() }
        await harness.refresh()
    }

    @Test func activateExtendAndDeactivate() async throws {
        let role = try #require(harness.role(account, "e-reader"))
        let status = await harness.store.activate(role, input: ActivationInput(duration: "PT1H", justification: "Demo"))
        #expect(status == .provisioned)
        let active = harness.store.activeActivations()
        #expect(active.count == 1)
        #expect(active.first?.eligibleRole?.id == role.id)

        let text = await harness.store.extend(eligibleRoleId: role.id)
        #expect(text.hasPrefix("Extended until"))
        #expect(harness.store.activeActivations().count == 1)

        let assignment = try #require(harness.store.activeActivations().first)
        #expect(await harness.store.deactivate(assignment))
        #expect(harness.store.activeActivations().isEmpty)
        #expect(harness.records().map(\.action) == [.activate, .deactivate, .extend, .deactivate])
        #expect(harness.records().allSatisfy { $0.status == .provisioned })
        #expect(harness.store.refreshErrors[account.id]?.isEmpty ?? true)
    }
}
