@testable import AzPimCore
import Foundation
import SwiftData
import Testing

@MainActor
struct HistoryServiceTests {
    let container: ModelContainer
    let cli: Account
    let msal: Account
    var context: ModelContext { container.mainContext }
    var history: HistoryService { HistoryService(context: context) }

    init() throws {
        container = try AzPimStore.makeContainer(inMemory: true)
        cli = Account(mode: .azureCLI, upn: "u", objectId: "o", tenantId: "t")
        msal = Account(mode: .msal, upn: "u", objectId: "o", tenantId: "t")
        container.mainContext.insert(cli)
        container.mainContext.insert(msal)
    }

    @discardableResult
    private func record(_ action: ActivationAction = .activate, _ status: RequestStatus, ago: TimeInterval, account: Account? = nil,
                        requestId: String? = "r", duration: String? = "PT1H", justification: String? = nil) -> ActivationRecord {
        let account = account ?? msal
        let record = ActivationRecord(account: account, eligibleRoleId: "\(account.id.uuidString)|e", roleName: "Reader", scopeName: "s",
                                      source: .azureResource, action: action, requestedDuration: duration,
                                      justification: justification)
        context.insert(record)
        record.sentAt = .now.addingTimeInterval(-ago)
        record.status = status
        record.remoteRequestId = requestId
        return record
    }

    private var roleId: String { "\(msal.id.uuidString)|e" }
    private var replaced: Supersession {
        Supersession(replacedBy: [cli.id: msal.id], hiddenSources: [cli.id: [.azureResource]], retired: [cli.id])
    }

    @Test func theLastRequestIsTheLatestOfItsKind() {
        record(.activate, .provisioned, ago: 300)
        let latest = record(.activate, .failed, ago: 200)
        record(.deactivate, .provisioned, ago: 100)
        #expect(history.lastRequest(of: roleId, [.activate, .extend], since: .now.addingTimeInterval(-600)) === latest)
        #expect(history.lastRequest(of: roleId, [.activate, .extend], since: .now.addingTimeInterval(-150)) == nil)
        #expect(history.lastRequest(of: "other", [.activate], since: .distantPast) == nil)
    }

    /// Sent under the Azure CLI account the Microsoft sign-in replaced; older requests, refusals and deactivations are out.
    @Test func theRequestBehindAnActivationFollowsTheReplacedAccount() {
        let made = record(.activate, .provisioned, ago: 3500, account: cli)
        let sent = record(.extend, .sent, ago: 100)
        record(.activate, .provisioned, ago: 9000)
        record(.activate, .failed, ago: 50)
        record(.deactivate, .provisioned, ago: 40)
        let since = Date.now.addingTimeInterval(-3400)   // Azure's clock is a little ahead
        #expect(history.requests(behindActivationOf: roleId, since: since, supersession: replaced).map(\.id) == [sent.id, made.id])
        #expect(history.requests(behindActivationOf: roleId, since: since, supersession: .none).map(\.id) == [sent.id])
    }

    @Test func aWaitingRequestBlocksForItsTime() {
        record(.deactivate, .sent, ago: 10)
        record(.activate, .sent, ago: 10, requestId: nil)
        #expect(history.waitingRequest(for: roleId, supersession: replaced) == nil)
        let sent = record(.activate, .sent, ago: 60, account: cli)
        #expect(history.waitingRequest(for: roleId, supersession: replaced) === sent)
        #expect(history.waitingRequest(for: roleId, supersession: .none) == nil)
        #expect(history.waitingRequest(for: roleId, at: .now.addingTimeInterval(1000), supersession: replaced) == nil)
    }

    @Test func thePurgeDropsOldRecordsAndTheirJustifications() throws {
        let day: TimeInterval = 86_400
        record(.activate, .provisioned, ago: 40 * day, justification: "old")
        let recent = record(.activate, .provisioned, ago: 5 * day, justification: "recent")
        let abandoned = record(.activate, .pendingApproval, ago: 8 * day)
        func role(_ id: String, _ justification: String) -> EligibleRole {
            let role = EligibleRole(id: id, account: msal, source: .azureResource, roleDefinitionId: "rd", roleName: "Reader",
                                    scope: "/s", scopeName: "s", scopeType: "subscription")
            context.insert(role)
            role.lastJustification = justification
            return role
        }
        let kept = role("e", "recent"), forgotten = role("f", "old")

        history.purge(olderThan: 30)
        try context.save()

        #expect(Set(try context.fetch(FetchDescriptor<ActivationRecord>()).map(\.id)) == [recent.id, abandoned.id])
        #expect(abandoned.status == .failed)
        #expect(kept.lastJustification == "recent")
        #expect(forgotten.lastJustification == nil)
    }
}
