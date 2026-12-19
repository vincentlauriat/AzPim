@testable import AzPim
import AzPimCore
import Foundation
import SwiftData
import Testing

/// Deactivations: only a confirmed one is a success, and only a confirmed one lets Extend activate again.
@MainActor
struct DeactivationResultTests {
    let harness: Harness
    let account: Account
    let arm: FakeSource
    let eligibility = Fixture.eligibility("e1")

    init() async throws {
        harness = try Harness()
        let (account, sources) = harness.addAccount()
        self.account = account
        arm = sources[0]
        await arm.set(eligible: [eligibility], assignments: [Fixture.activation(eligibility, instance: "i1")])
        await arm.set(policy: .success(RolePolicy(maxDuration: "PT8H", requiresJustification: false)))
        await harness.refresh()
    }

    private var roleId: String { "\(account.id.uuidString)|e1" }
    private var rowId: String { "\(account.id.uuidString)|i1" }
    private var deactivation: ActivationRecord? { harness.records().first { $0.action == .deactivate } }

    private func answer(_ status: RequestStatus, removes: Bool = false) async {
        await arm.set(deactivate: .success(RequestOutcome(requestId: "d1", status: status)), removes: removes)
        await arm.set(requestStatus: .success(status))
    }

    private func deactivate() async throws -> DeactivationResult {
        let row = try #require(harness.store.liveAssignment(id: rowId))
        return await harness.store.deactivate(row, refreshAfter: false)
    }

    @Test(arguments: [RequestStatus.denied, .canceled, .failed])
    func aRefusalIsNeverASuccess(status: RequestStatus) async throws {
        await answer(status)
        #expect(try await deactivate() == .failed)
        #expect(deactivation?.status == status)
        #expect(deactivation?.completedAt == nil)
        #expect(deactivation?.remoteRequestId == "d1")
        #expect(harness.store.rowErrors[rowId] != nil)

        let text = await harness.store.extend(eligibleRoleId: roleId)
        #expect(text.hasPrefix("Couldn't extend"))
        #expect(await arm.activateCount == 0)
    }

    /// Accepted, waiting for an approver, or an answer AzPim does not know (read as `sent`): not a success either.
    @Test(arguments: [RequestStatus.sent, .pendingApproval])
    func anUnconfirmedDeactivationNeverReactivates(status: RequestStatus) async throws {
        await answer(status)
        #expect(try await deactivate() == .unconfirmed)
        #expect(deactivation?.status == status)
        #expect(deactivation?.completedAt == nil)
        // Bounded: 30 s of checks for a request only accepted, none for an approval.
        #expect(harness.sleeps == (status == .sent ? [.seconds(2), .seconds(4), .seconds(8), .seconds(16)] : []))

        let text = await harness.store.extend(eligibleRoleId: roleId)
        #expect(text.contains("was not extended"))
        #expect(await arm.activateCount == 0)
        #expect(harness.store.extendJournal.load().isEmpty)
        // A deactivation on its way does not show the role as waiting for an activation.
        let role = try #require(harness.role(account, "e1"))
        #expect(harness.store.waitingRequest(for: role) == nil)
    }

    @Test func aConfirmedDeactivationIsASuccess() async throws {
        await answer(.provisioned, removes: true)
        #expect(try await deactivate() == .done)
        #expect(deactivation?.status == .provisioned)
        #expect(deactivation?.completedAt != nil)
        #expect(harness.sleeps.isEmpty)
    }

    /// Accepted, then Azure no longer lists the activation: confirmed, whatever the request still says.
    @Test func anAcceptedDeactivationIsConfirmedByTheState() async throws {
        await answer(.sent, removes: true)
        #expect(try await deactivate() == .done)
        #expect(deactivation?.status == .provisioned)
        #expect(harness.sleeps == [.seconds(2)])
    }

    @Test func anAcceptedDeactivationRefusedLaterFails() async throws {
        await answer(.sent)
        await arm.set(requestStatus: .success(.denied))
        #expect(try await deactivate() == .failed)
        #expect(deactivation?.status == .denied)
    }

    /// The answer was lost: what Azure lists decides, after a few seconds if need be. Never sent twice.
    @Test(arguments: [URLError(.timedOut) as any Error, PIMError.decoding("x"),
                      PIMError.http(status: 400, code: "RoleAssignmentDoesNotExist", message: "gone")])
    func aLostAnswerIsCheckedAgainstTheState(error: any Error) async throws {
        await arm.set(deactivate: .failure(error))
        let arm = arm
        // Azure still lists the activation at first.
        harness.duringSleep = { [harness] in if harness.sleeps.count == 2 { await arm.set(assignments: []) } }
        #expect(try await deactivate() == .done)
        #expect(harness.sleeps == [.seconds(2), .seconds(4)])
        #expect(deactivation?.status == .provisioned)
        #expect(await arm.deactivateCount == 1)
    }

    /// Still listed after 30 s: not known, and a later refresh settles it.
    @Test func aLostAnswerStillListedIsSettledLater() async throws {
        await arm.set(deactivate: .failure(URLError(.timedOut)))
        #expect(try await deactivate() == .unconfirmed)
        #expect(deactivation?.status == .sent)
        await harness.refresh()
        #expect(deactivation?.status == .sent)
        await arm.set(assignments: [])
        await harness.refresh()
        #expect(deactivation?.status == .provisioned)
    }

    /// Azure accepts the new activation and refuses it a moment later: the text says the role is lost, with the reason.
    @Test func anExtensionRefusedAfterItsAnswerSaysSo() async throws {
        await arm.set(activate: [.success(RequestOutcome(requestId: "a1", status: .sent))], for: "e1")
        await arm.set(requestStatus: .success(.denied))
        let text = await harness.store.extend(eligibleRoleId: roleId)
        #expect(text.contains("re-activation failed"))
        #expect(harness.store.rowErrors[roleId] != nil)
    }

    /// The answer to the new activation is lost, but the refresh lists it: extended.
    @Test func anExtensionWhoseAnswerIsLostIsFoundByTheRefresh() async throws {
        await arm.set(activate: [.failure(URLError(.timedOut))], for: "e1")
        let arm = arm, eligibility = eligibility
        await arm.set(duringActivate: { await arm.set(assignments: [Fixture.activation(eligibility, instance: "i2", start: .now)]) })
        let text = await harness.store.extend(eligibleRoleId: roleId)
        #expect(text.hasPrefix("Extended until"))
        #expect(harness.store.rowErrors[roleId] == nil)
        #expect(harness.records().first { $0.action == .extend }?.status == .provisioned)
    }

    /// The group's summary uses what its own refresh just read.
    @Test func aGroupRunCountsWhatItsRefreshConfirmed() async throws {
        await arm.set(assignments: [])
        await harness.refresh()
        await arm.set(activate: [.success(RequestOutcome(requestId: "a1", status: .sent))], for: "e1")
        await arm.set(requestStatus: .success(.sent))
        let arm = arm, eligibility = eligibility
        await arm.set(duringActivate: { await arm.set(assignments: [Fixture.activation(eligibility, instance: "i2", start: .now)]) })
        let group = Favorite(name: "Morning", items: [FavoriteItem(eligibleRoleId: roleId)])
        harness.context.insert(group)
        let outcome = await harness.store.runFavorite(group)
        #expect(outcome.results.map(\.status) == [.provisioned])
    }

    /// Activated again before the refresh: the old deactivation is settled all the same.
    @Test func aLaterActivationDoesNotHoldADeactivationBack() async throws {
        await answer(.sent)
        _ = try await deactivate()
        await arm.set(assignments: [Fixture.activation(eligibility, instance: "i2", start: .now.addingTimeInterval(1))])
        await harness.refresh()
        #expect(deactivation?.status == .sent)   // nothing asked since: the dates alone prove nothing
        let role = try #require(harness.role(account, "e1"))
        _ = await harness.store.activate(role, input: ActivationInput(duration: "PT1H", justification: ""))
        #expect(deactivation?.status == .provisioned)
    }

    /// The request reads as applied before the list shows the role: the summary follows the request.
    @Test func aGroupRunFollowsTheRequestWhenTheListIsLate() async throws {
        await arm.set(assignments: [])
        await harness.refresh()
        await arm.set(activate: [.success(RequestOutcome(requestId: "a1", status: .sent))], for: "e1")
        await arm.set(requestStatus: .success(.provisioned))
        let group = Favorite(name: "Morning", items: [FavoriteItem(eligibleRoleId: roleId)])
        harness.context.insert(group)
        #expect(await harness.store.runFavorite(group).results.map(\.status) == [.provisioned])
    }

    /// The answer is lost and the list is late: found by the checks that follow, sent once.
    @Test func aLostActivationAnswerIsLookedFor() async throws {
        await arm.set(assignments: [])
        await harness.refresh()
        await arm.set(activate: [.failure(URLError(.timedOut))], for: "e1")
        let arm = arm, eligibility = eligibility, harness = harness
        harness.duringSleep = {
            if harness.sleeps.count == 2 { await arm.set(assignments: [Fixture.activation(eligibility, instance: "i2", start: .now)]) }
        }
        let role = try #require(harness.role(account, "e1"))
        #expect(await harness.store.activate(role, input: ActivationInput(duration: "PT1H", justification: "")) == .provisioned)
        #expect(await arm.activateCount == 1)
    }

    /// Nothing can be read either: the app does not claim the role is still active, and does not activate.
    @Test func aLostAnswerWithoutStateIsUnconfirmed() async throws {
        await arm.set(deactivate: .failure(URLError(.networkConnectionLost)))
        await arm.fail(with: URLError(.notConnectedToInternet))
        #expect(try await deactivate() == .unconfirmed)
        #expect(deactivation?.completedAt == nil)
        _ = await harness.store.extend(eligibleRoleId: roleId)
        #expect(await arm.activateCount == 0)
    }

    /// The next refresh settles it, without a notification about an approval.
    @Test func aRefreshConfirmsAnOldDeactivation() async throws {
        await answer(.sent)
        _ = try await deactivate()
        await arm.set(assignments: [])
        await harness.refresh()
        #expect(deactivation?.status == .provisioned)
        #expect(deactivation?.completedAt != nil)
        #expect(harness.center.immediate.isEmpty)
    }

    @Test func aGroupCountsOnlyConfirmedRoles() async throws {
        await answer(.sent)
        let group = Favorite(name: "Morning", items: [FavoriteItem(eligibleRoleId: roleId)])
        harness.context.insert(group)
        let text = await harness.store.deactivateFavorite(group, confirmed: harness.store.favoriteDeactivation(group))
        #expect(text.hasPrefix("0 of 1 deactivated"))
        #expect(text.contains("not confirmed yet"))
    }

    /// An activation Azure only accepted is confirmed by the refresh that lists the role as active.
    @Test func anAcceptedActivationIsConfirmedByTheRefresh() async throws {
        await arm.set(assignments: [])
        await harness.refresh()
        await arm.set(activate: [.success(RequestOutcome(requestId: "a1", status: .sent))], for: "e1")
        await arm.set(requestStatus: .success(.sent))
        let role = try #require(harness.role(account, "e1"))
        let input = ActivationInput(duration: "PT1H", justification: "")
        #expect(await harness.store.activate(role, input: input) == .sent)
        #expect(harness.records().last?.completedAt == nil)
        await arm.set(assignments: [Fixture.activation(eligibility, instance: "i2", start: .now)])
        await harness.refresh()
        #expect(harness.records().last?.status == .provisioned)
        #expect(harness.records().last?.completedAt != nil)
    }

    // MARK: - Interrupted extension

    /// The app ended between the deactivation and the activation: the next refresh says so once, and sends nothing.
    @Test func anInterruptedExtensionIsReportedOnce() async throws {
        harness.store.extendJournal.set(.now.addingTimeInterval(-60), for: roleId)
        await arm.set(assignments: [])
        await arm.fail(with: URLError(.notConnectedToInternet))
        await harness.refresh()
        #expect(harness.store.lastResult == nil)   // nothing known yet
        await arm.fail(with: nil)
        await harness.refresh()
        #expect(harness.store.lastResult?.roleId == roleId)
        #expect(harness.store.lastResult?.body.contains("closed during an extension") == true)
        harness.store.lastResult = nil
        await harness.refresh()
        #expect(harness.store.lastResult == nil)
        #expect(await arm.activateCount == 0)
    }

    @Test func anInterruptedExtensionOfAnActiveRoleIsForgotten() async throws {
        harness.store.extendJournal.set(.now.addingTimeInterval(-60), for: roleId)
        await harness.refresh()
        #expect(harness.store.lastResult == nil)
        #expect(harness.store.extendJournal.load().isEmpty)
    }

    /// Noted while the extension waits, cleared at its end.
    @Test func theJournalCoversTheWholeExtension() async throws {
        await arm.set(activate: [.failure(alreadyActive)], for: "e1")
        var noted: [String] = []
        let harness = harness
        harness.duringSleep = { noted = Array(harness.store.extendJournal.load().keys) }
        _ = await harness.store.extend(eligibleRoleId: roleId)
        #expect(noted == [roleId])
        #expect(harness.store.extendJournal.load().isEmpty)
    }
}

/// Expiry reminders: planned once, kept while valid, tried again after a refusal.
@MainActor
struct ReminderTests {
    let harness: Harness
    let account: Account
    let arm: FakeSource
    let role = Fixture.eligibility("e1")

    init() throws {
        harness = try Harness()
        let (account, sources) = harness.addAccount()
        self.account = account
        arm = sources[0]
    }

    private func activate(endingIn seconds: TimeInterval) async {
        await arm.set(eligible: [role], assignments: [Fixture.activation(role, instance: "i1", end: .now.addingTimeInterval(seconds))])
    }

    /// Due now: planned one second ahead. A second pass within that second keeps it, and never plans it twice.
    @Test func aReminderDueNowSurvivesASecondPass() async throws {
        await activate(endingIn: 600)
        await harness.refresh()
        #expect(harness.center.pending.count == 1)
        await harness.refresh()
        #expect(harness.center.pending.count == 1)
        #expect(harness.center.addCount == 1)
    }

    /// Nothing changed: the planned reminder is left alone (after the launch's first pass).
    @Test func aValidReminderIsNotPlannedAgain() async throws {
        await activate(endingIn: 3600)
        for _ in 0..<3 { await harness.refresh() }
        #expect(harness.center.pending.count == 1)
        #expect(harness.center.addCount == 1)
    }

    @Test func anotherLeadTimeMovesTheReminder() async throws {
        await activate(endingIn: 3600)
        await harness.refresh()
        let settings = harness.store.accounts.settings
        settings.notificationLeadMinutes = 30
        await harness.refresh()
        #expect(harness.center.pending.count == 1)
        let delay = try #require(harness.center.pending.first?.delay)
        #expect(abs(delay - 1800) < 30)
    }

    @Test func aRefusedReminderIsTriedAgain() async throws {
        await activate(endingIn: 600)
        harness.center.refuses = true
        await harness.refresh()
        #expect(harness.center.pending.isEmpty)
        #expect(account.activeAssignments.first?.notifiedAt == nil)
        harness.center.refuses = false
        await harness.refresh()
        #expect(harness.center.pending.count == 1)
        #expect(account.activeAssignments.first?.notifiedAt != nil)
    }
}

/// The local store cannot be written: Azure's result stands, the problem is shown on its own.
@MainActor
struct StorageFailureTests {
    struct DiskFull: Error {}

    @Test func anAcceptedActivationStaysASuccess() async throws {
        let harness = try Harness()
        let (account, sources) = harness.addAccount()
        let remote = Fixture.eligibility("e1")
        await sources[0].set(eligible: [remote])
        await harness.refresh()
        let role = try #require(harness.role(account, "e1"))
        harness.store.saveContext = { _ in throw DiskFull() }
        let status = await harness.store.activate(role, input: ActivationInput(duration: "PT1H", justification: "Deploy"))
        #expect(status == .provisioned)
        #expect(harness.store.storageFailed)
        #expect(harness.store.rowErrors.isEmpty)

        // Restart without the unsaved rows: Azure still lists the role, nothing is sent again.
        harness.context.rollback()
        harness.store.saveContext = { try $0.save() }
        await harness.refresh()
        #expect(!harness.store.storageFailed)
        #expect(await sources[0].activateCount == 1)
        #expect(harness.store.activeActivations().count == 1)
    }

    /// A decision that could not be recorded is announced once, when it is.
    @Test func aDecisionIsAnnouncedOnceRecorded() async throws {
        let harness = try Harness()
        let (account, sources) = harness.addAccount()
        await sources[0].set(eligible: [Fixture.eligibility("e1")])
        await harness.refresh()
        let record = ActivationRecord(account: account, eligibleRoleId: "\(account.id.uuidString)|e1", roleName: "Owner",
                                      scopeName: "rg-app", source: .azureResource, action: .activate)
        record.status = .pendingApproval
        record.remoteRequestId = "req-e1"
        harness.context.insert(record)
        try harness.context.save()
        await sources[0].set(requestStatus: .success(.provisioned))

        harness.store.saveContext = { _ in throw DiskFull() }
        await harness.refresh()
        #expect(record.status == .pendingApproval)
        #expect(harness.center.immediate.isEmpty)
        #expect(harness.store.storageFailed)

        harness.store.saveContext = { try $0.save() }
        await harness.refresh()
        await harness.refresh()
        #expect(record.status == .provisioned)
        #expect(harness.center.immediate.count == 1)
        #expect(!harness.store.storageFailed)
    }
}
