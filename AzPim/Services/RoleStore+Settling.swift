import AzPimCore
import Foundation
import SwiftData

// What a request became once the refresh that followed it was read: the answer to the request alone can be out of date.

extension RoleStore {
    /// The status of an activation sent since `date`, after a refresh. Listed as active: provisioned, even when its
    /// answer was lost. Refused since: nil, with the reason on the row. Otherwise what Azure answered.
    func settledStatus(_ status: RequestStatus?, of roleId: String, since date: Date) -> RequestStatus? {
        let record = history.lastRequest(of: roleId, [.activate, .extend], since: date)
        // A minute of clock skew: the activation that was there before is at least 5 minutes old.
        if activeActivations().contains(where: {
            $0.eligibleRole?.id == roleId && $0.startAt > date.addingTimeInterval(-60)
        }) {
            rowErrors[roleId] = nil
            if let record, record.status != .provisioned {
                record.status = .provisioned
                record.completedAt = .now
                record.errorMessage = nil
                persist()
            }
            return .provisioned
        }
        guard status != nil, let record else { return status }
        return record.status.isRefusal ? nil : record.status
    }

    /// The results of a group run, as the refresh that followed it left them.
    func settle(_ results: inout [FavoriteRoleResult], sent: [(index: Int, roleId: String)], since start: Date) {
        for item in sent {
            let status = settledStatus(results[item.index].status, of: item.roleId, since: start)
            results[item.index] = .init(roleName: results[item.index].roleName, status: status, error: rowErrors[item.roleId])
        }
    }

    /// A request accepted, then refused: said on the role's row, since no approver's decision is announced.
    func showRefusal(_ record: ActivationRecord) {
        let message = RequestRefused(status: record.status).localizedDescription
        record.errorMessage = message
        // An older one says nothing about the role now: History only.
        guard Date.now.timeIntervalSince(record.sentAt) < ActivationRecord.sentWaitSeconds else { return }
        guard record.action == .deactivate else { return rowErrors[record.eligibleRoleId] = message }
        for row in activeActivations() where row.eligibleRole?.id == record.eligibleRoleId { rowErrors[row.id] = message }
    }

    /// Deactivates these rows, then refreshes once. The requests are sent one after the other; the checks of those Azure
    /// only accepted (up to 30 s each) run together. A role still unconfirmed counts as done when the refresh shows it gone.
    func deactivateInTurn(_ targets: [(rowId: String, name: String)]) async -> [IntentSummary.Deactivation] {
        let start = Date.now
        var runs: [Task<DeactivationRun, Never>] = []
        for target in targets {
            // The caller gave up (a shortcut was stopped): nothing more is sent, what was sent is still followed.
            guard !Task.isCancelled else {
                runs.append(Task { DeactivationRun(summary: .init(name: target.name, error: String(localized: "not sent"))) })
                continue
            }
            let (answered, answer) = AsyncStream.makeStream(of: Never.self)
            runs.append(Task {
                defer { answer.finish() }
                return await deactivateListed(rowId: target.rowId, name: target.name) { answer.finish() }
            })
            for await _ in answered {}   // until Azure answered this one
        }
        var ended: [DeactivationRun] = []
        for run in runs { ended.append(await run.value) }
        // In its own task: in a cancelled one every read would fail and show as an error.
        if ended.contains(where: { $0.sent }) { await Task { await refresh() }.value }
        return ended.map { run in
            guard let roleId = run.unconfirmedRoleId,
                  history.lastRequest(of: roleId, [.deactivate], since: start)?.status == .provisioned else { return run.summary }
            return .init(name: run.summary.name)
        }
    }

    private struct DeactivationRun {
        var summary: IntentSummary.Deactivation
        var sent = false
        /// The role of a request Azure accepted without confirming it.
        var unconfirmedRoleId: String?
    }

    private func deactivateListed(rowId: String, name: String, onAnswer: () -> Void) async -> DeactivationRun {
        // Read again by id: a refresh may have deleted the row since the question, or another request started.
        guard let assignment = liveAssignment(id: rowId), let roleId = assignment.eligibleRole?.id else {
            return DeactivationRun(summary: .init(name: name, error: String(localized: "no longer active")))
        }
        guard !isBusy(assignment) else {
            return DeactivationRun(summary: .init(name: name, error: String(localized: "in progress")))
        }
        let result = await deactivate(assignment, refreshAfter: false, onAnswer: onAnswer)
        let error = result == .done ? nil : rowErrors[rowId] ?? String(localized: "failed")
        return DeactivationRun(summary: .init(name: name, error: error), sent: true,
                               unconfirmedRoleId: result == .unconfirmed ? roleId : nil)
    }
}
