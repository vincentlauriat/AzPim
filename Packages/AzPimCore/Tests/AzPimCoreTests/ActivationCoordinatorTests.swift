@testable import AzPimCore
import Foundation
import Testing

/// One role on a scripted Azure: what each call answers, and what the list of activations shows at each read.
private actor ScriptedSource: PIMSource {
    nonisolated let source = RoleSource.azureResource
    var answer: Result<RequestOutcome, Error>
    /// The lists read in turn; the last one stays. Nil: the read fails.
    var lists: [[RemoteAssignment]?]
    var statuses: [RequestStatus]
    private(set) var writes = 0

    init(_ answer: Result<RequestOutcome, Error>, lists: [[RemoteAssignment]?] = [[]], statuses: [RequestStatus] = []) {
        self.answer = answer
        self.lists = lists
        self.statuses = statuses
    }

    func eligibilities() async throws -> [RemoteEligibility] { [] }
    func assignments() async throws -> [RemoteAssignment] {
        guard let list = lists.count > 1 ? lists.removeFirst() : lists[0] else { throw URLError(.timedOut) }
        return list
    }
    func policy(for eligibility: RemoteEligibility) async throws -> RolePolicy { RolePolicy() }
    func activate(_ eligibility: RemoteEligibility, principalId: String, input: ActivationInput) async throws -> RequestOutcome {
        writes += 1
        return try answer.get()
    }
    func deactivate(_ eligibility: RemoteEligibility, principalId: String) async throws -> RequestOutcome {
        writes += 1
        return try answer.get()
    }
    func pendingRequests() async throws -> [RemoteRequest] { [] }
    func status(ofRequest id: String, action: ActivationAction) async throws -> RequestStatus {
        statuses.isEmpty ? .sent : statuses.removeFirst()
    }
    func cancel(request id: String) async throws {}
}

@MainActor
private final class Log {
    var events: [String] = []
    func add(_ event: String) { events.append(event) }
}

private final class Waits: @unchecked Sendable { var all: [Duration] = [] }

@MainActor
struct ActivationCoordinatorTests {
    private let waits = Waits()
    private let role = RemoteEligibility(id: "e1", source: .azureResource, roleDefinitionId: "rd", roleName: "Reader", scope: "/s",
                                         scopeName: "s", scopeType: "subscription", memberType: .direct)
    private let input = ActivationInput(duration: "PT1H", justification: "x")

    private var coordinator: ActivationCoordinator { ActivationCoordinator(sleep: { [waits] in waits.all.append($0) }) }

    private func active(since start: Date, end: Date = .distantFuture) -> RemoteAssignment {
        RemoteAssignment(id: "a", source: .azureResource, roleDefinitionId: "rd", roleName: "Reader", scope: "/s", scopeName: "s",
                         type: .activated, startAt: start, endAt: end, linkedEligibilityId: "E1")
    }

    private func outcome(_ status: RequestStatus) -> Result<RequestOutcome, Error> {
        .success(RequestOutcome(requestId: "r", status: status))
    }

    private func deactivate(_ source: ScriptedSource) async throws -> RequestStatus {
        try await coordinator.deactivate(role, principalId: "p", source: source) { _ in }
    }

    // MARK: Activation

    @Test func anAnsweredActivationIsNotLookedFor() async throws {
        let source = ScriptedSource(outcome(.pendingApproval))
        let result = try await coordinator.activate(input, for: role, principalId: "p", source: source)
        #expect(result == RequestOutcome(requestId: "r", status: .pendingApproval))
        #expect(waits.all.isEmpty)
    }

    /// The answer is lost; the activation shows at the third look. The older one listed meanwhile does not count.
    @Test func aLostActivationIsFoundAndNeverSentTwice() async throws {
        let old = active(since: .now.addingTimeInterval(-600))
        let source = ScriptedSource(.failure(URLError(.timedOut)), lists: [nil, [old], [active(since: .now)]])
        let result = try await coordinator.activate(input, for: role, principalId: "p", source: source)
        #expect(result.status == .provisioned)
        #expect(waits.all == [.seconds(2), .seconds(4)])
        #expect(await source.writes == 1)
    }

    @Test func aLostActivationNeverListedKeepsItsError() async {
        let source = ScriptedSource(.failure(PIMError.http(status: 502, code: nil, message: "bad gateway")))
        await #expect(throws: PIMError.self) { try await coordinator.activate(input, for: role, principalId: "p", source: source) }
        #expect(waits.all == [.seconds(2), .seconds(4), .seconds(8)])
        #expect(await source.writes == 1)
    }

    @Test func aRefusedActivationFailsAtOnce() async {
        let source = ScriptedSource(.failure(PIMError.http(status: 400, code: "Nope", message: "refused")))
        await #expect(throws: PIMError.self) { try await coordinator.activate(input, for: role, principalId: "p", source: source) }
        #expect(waits.all.isEmpty)
    }

    /// Three more tries at most, and none once the caller is satisfied.
    @Test func anExtensionTriesAgainUntilTold() async {
        var last: [Bool] = []
        await coordinator.activateAgain { last.append($0); return true }
        #expect(last == [false, false, false, true])
        #expect(waits.all == [.seconds(3), .seconds(6), .seconds(12)])

        last = []
        await coordinator.activateAgain { last.append($0); return last.count < 2 }
        #expect(last == [false, false])
    }

    // MARK: Deactivation

    @Test(arguments: [RequestStatus.provisioned, .denied, .canceled, .failed, .pendingApproval])
    func aDecidedDeactivationIsNotChecked(status: RequestStatus) async throws {
        let source = ScriptedSource(outcome(status), lists: [[active(since: .distantPast)]])
        var accepted: [RequestOutcome] = []
        let result = try await coordinator.deactivate(role, principalId: "p", source: source) { accepted.append($0) }
        #expect(result == status)
        #expect(accepted.map(\.status) == [status])
        #expect(waits.all.isEmpty)
    }

    @Test func anAcceptedDeactivationFollowsItsRequestThenTheList() async throws {
        let row = active(since: .distantPast)
        #expect(try await deactivate(ScriptedSource(outcome(.sent), lists: [[row]], statuses: [.sent, .denied])) == .denied)
        #expect(try await deactivate(ScriptedSource(outcome(.sent), lists: [[row], []])) == .provisioned)
    }

    /// Still listed after 30 s, or the list cannot be read: unknown, never a success.
    @Test(arguments: [true, false])
    func anUndecidedDeactivationStaysUnknown(listed: Bool) async throws {
        let source = ScriptedSource(outcome(.sent), lists: [listed ? [active(since: .distantPast)] : nil])
        #expect(try await deactivate(source) == .sent)
        #expect(waits.all == ActivationCoordinator.confirmationDelays.map { .seconds($0) })
    }

    @Test func aLostDeactivationIsReadFromTheList() async throws {
        let error = PIMError.http(status: 400, code: "roleassignmentdoesnotexist", message: "")
        let gone = ScriptedSource(.failure(error), lists: [[active(since: .distantPast, end: .distantPast)]])   // expired: not active
        #expect(try await deactivate(gone) == .provisioned)
        #expect(waits.all.isEmpty)
        let stillThere = ScriptedSource(.failure(URLError(.networkConnectionLost)), lists: [[active(since: .distantPast)]])
        #expect(try await deactivate(stillThere) == .sent)
        #expect(await stillThere.writes == 1)
    }

    /// The app may quit during the checks: the caller has the request id before the first wait. A lost answer has none.
    @Test func theAnswerIsHandedOverBeforeTheChecks() async throws {
        let log = Log()
        let coordinator = ActivationCoordinator(sleep: { _ in await log.add("wait") })
        _ = try await coordinator.deactivate(role, principalId: "p", source: ScriptedSource(outcome(.sent))) { answer in
            log.events.append(answer.requestId ?? "none")
        }
        #expect(log.events == ["r", "wait"])

        log.events = []
        let lost = ScriptedSource(.failure(PIMError.decoding("x")), lists: [[active(since: .distantPast)], []])
        let status = try await coordinator.deactivate(role, principalId: "p", source: lost) { _ in log.events.append("answer") }
        #expect(status == .provisioned)
        #expect(log.events == ["wait"])
    }

    /// Nothing is asked any more once the time for the checks is over.
    @Test func theChecksStopAfterTheirLimit() async throws {
        let coordinator = ActivationCoordinator(checksLimit: .zero, sleep: { [waits] in waits.all.append($0) })
        let source = ScriptedSource(outcome(.sent))
        #expect(try await coordinator.deactivate(role, principalId: "p", source: source) { _ in } == .sent)
        let lost = ScriptedSource(.failure(PIMError.decoding("x")), lists: [[active(since: .now)]])
        await #expect(throws: PIMError.self) { try await coordinator.activate(input, for: role, principalId: "p", source: lost) }
        #expect(waits.all.isEmpty)
    }

    @Test func aRefusedDeactivationThrows() async {
        let source = ScriptedSource(.failure(PIMError.http(status: 403, code: nil, message: "no")))
        await #expect(throws: PIMError.self) { try await deactivate(source) }
    }
}
