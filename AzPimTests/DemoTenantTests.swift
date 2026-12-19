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
        #expect(await harness.store.deactivate(extended) == .done)
        #expect(harness.store.activeActivations().isEmpty)

        let status = await harness.store.activate(role, input: ActivationInput(duration: "PT2H", justification: "Demo"))
        #expect(status == .provisioned)
        #expect(harness.store.activeActivations().map(\.eligibleRole?.id) == [role.id])
        #expect(harness.records().map(\.action) == [.activate, .deactivate, .extend, .deactivate, .activate])
        #expect(harness.records().allSatisfy { $0.status == .provisioned })
        #expect(harness.store.refreshErrors[account.id]?.isEmpty ?? true)
    }

    /// The demo's fixtures (`DemoFixtures`, as the iPhone demo mode loads them): every role active through PIM has the
    /// request that made it in History, so Extend can reuse its justification.
    @Test func everyActiveFixtureRoleCanExtend() async throws {
        let demo = try await fixtureDemo()
        let roles = demo.store.activeActivations().compactMap(\.eligibleRole?.id)
        #expect(roles.count == 4)   // Reader, Contributor, License Administrator, the SQL admins group
        for id in roles {
            let text = await demo.store.extend(eligibleRoleId: id)
            #expect(text.hasPrefix("Extended until"), "\(id): \(text)")
        }
    }

    /// What the App Review notes ask for: « Morning deploy » deactivated as soon as the demo opens ends Contributor only.
    @Test func morningDeployCanBeDeactivatedAtOnce() async throws {
        let demo = try await fixtureDemo()
        let group = try #require(try demo.context.fetch(FetchDescriptor<Favorite>()).first { $0.name == "Morning deploy" })
        let selection = demo.store.favoriteDeactivation(group)
        #expect(selection.deactivatable.map(\.name) == ["Contributor"])
        _ = await demo.store.deactivateFavorite(group, confirmed: selection)
        let left = demo.store.activeActivations().compactMap(\.eligibleRole?.roleName)
        #expect(left.count == 3 && !left.contains("Contributor"), "\(left)")
    }

    private func fixtureDemo() async throws -> Harness {
        let demo = try Harness()
        DemoFixtures.add(context: demo.context, azureCLI: false)
        for role in try demo.context.fetch(FetchDescriptor<EligibleRole>()) {
            role.policy = RolePolicy(maxDuration: "PT8H", requiresTicket: role.roleName == "Security Reader")
        }
        try demo.context.save()
        let account = try #require(try demo.context.fetch(FetchDescriptor<Account>()).first)
        let tenant = DemoPIMBackend.mirroring(account, provisioningDelay: .zero)
        demo.store.tokenProvider = { _ in DemoTokenProvider() }
        demo.store.makeSources = { _, _, _ in tenant.sources() }
        await demo.refresh()
        return demo
    }
}
