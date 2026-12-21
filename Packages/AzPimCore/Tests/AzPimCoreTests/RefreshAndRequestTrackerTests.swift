@testable import AzPimCore
import Foundation
import Testing

@MainActor
struct RefreshCoordinatorTests {
    @Test func aRefreshRunsOnce() async {
        let refreshes = RefreshCoordinator()
        var passes: [Bool] = []
        await refreshes.run(background: false) { passes.append($0); #expect(refreshes.isRunning) }
        #expect(passes == [false])
        #expect(!refreshes.isRunning)
    }

    /// Any number of requests during a pass: one more, as the user's if one of them was.
    @Test(arguments: [[true, true], [true, false, true], [false]])
    func requestsDuringAPassGetOneMore(asked: [Bool]) async {
        let refreshes = RefreshCoordinator()
        var passes: [Bool] = []
        await refreshes.run(background: true) { background in
            passes.append(background)
            guard passes.count == 1 else { return }
            for background in asked {
                await refreshes.run(background: background) { _ in Issue.record("a second refresh at the same time") }
            }
        }
        #expect(passes == [true, !asked.contains(false)])
    }

    /// The extra pass after the user's own refresh, asked by a timer, opens no sign-in window.
    @Test func aTimerAfterTheUserStaysInTheBackground() async {
        let refreshes = RefreshCoordinator()
        var passes: [Bool] = []
        await refreshes.run(background: false) { background in
            passes.append(background)
            if passes.count == 1 { await refreshes.run(background: true) { _ in } }
        }
        #expect(passes == [false, true])
    }
}

struct RequestTrackerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func record(_ action: ActivationAction, _ status: RequestStatus = .sent, id: String? = "r",
                        age: TimeInterval = 60) -> ActivationRecord {
        let account = Account(mode: .msal, upn: "u", objectId: "o", tenantId: "t")
        let record = ActivationRecord(account: account, eligibleRoleId: "e", roleName: "Reader", scopeName: "S",
                                      source: .azureResource, action: action)
        record.sentAt = now.addingTimeInterval(-age)
        record.status = status
        record.remoteRequestId = id
        return record
    }

    @Test func onlyUndecidedRequestsWithAnIdArePolledForAWeek() {
        #expect(RequestTracker.needsPolling(record(.activate), now: now))
        #expect(RequestTracker.needsPolling(record(.activate, .pendingApproval), now: now))
        #expect(!RequestTracker.needsPolling(record(.activate, .provisioned), now: now))
        #expect(!RequestTracker.needsPolling(record(.activate, id: nil), now: now))
        #expect(!RequestTracker.needsPolling(record(.activate, age: 7 * 86_400), now: now))
    }

    @Test func aLostDeactivationIsSettledByTheListForFifteenMinutes() {
        #expect(RequestTracker.isSettledByList(record(.deactivate, id: nil), now: now))
        #expect(!RequestTracker.isSettledByList(record(.deactivate, id: nil, age: 900), now: now))
        #expect(!RequestTracker.isSettledByList(record(.activate, id: nil), now: now))
        #expect(!RequestTracker.isSettledByList(record(.activate, .pendingApproval), now: now))
    }

    @Test func aDeactivationIsDoneOnceItsActivationIsGone() {
        let request = record(.deactivate), old = now.addingTimeInterval(-3600), new = now.addingTimeInterval(-10)
        #expect(RequestTracker.completion(of: request, activeSince: [], askedAgain: false, now: now) == now)
        #expect(RequestTracker.completion(of: request, activeSince: [old], askedAgain: true, now: now) == nil)
        #expect(RequestTracker.completion(of: request, activeSince: [new], askedAgain: true, now: now) == now)
        // Not on the dates alone, within the clock skew.
        #expect(RequestTracker.completion(of: request, activeSince: [new], askedAgain: false, now: now) == nil)
    }

    @Test func aDeactivationIsDoneOnceAnotherActivationStartedWellAfterIt() {
        // Its answer was lost, then the role was activated again from the portal: this app asked for nothing since.
        let request = record(.deactivate, age: 3600)
        let later = request.sentAt.addingTimeInterval(RequestTracker.clockSkew + 60)
        #expect(RequestTracker.completion(of: request, activeSince: [later], askedAgain: false, now: now) == now)
        let withinSkew = request.sentAt.addingTimeInterval(RequestTracker.clockSkew - 60)
        #expect(RequestTracker.completion(of: request, activeSince: [withinSkew], askedAgain: false, now: now) == nil)
        // The old activation still listed next to the new one: not done.
        let old = request.sentAt.addingTimeInterval(-3600)
        #expect(RequestTracker.completion(of: request, activeSince: [old, later], askedAgain: false, now: now) == nil)
    }

    @Test func anActivationIsDoneOnceListedSinceItWasSent() {
        let request = record(.activate)
        #expect(RequestTracker.completion(of: request, activeSince: [], askedAgain: false, now: now) == nil)
        #expect(RequestTracker.completion(of: request, activeSince: [now.addingTimeInterval(-3600)], askedAgain: false, now: now) == nil)
        let start = now.addingTimeInterval(-30)
        #expect(RequestTracker.completion(of: request, activeSince: [start], askedAgain: false, now: now) == start)
        // Azure's clock a little behind: never before the request.
        #expect(RequestTracker.completion(of: request, activeSince: [now.addingTimeInterval(-120)], askedAgain: false, now: now)
                == request.sentAt)
    }
}
