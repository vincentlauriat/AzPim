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
        guard let status, let record else { return status }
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

    /// Deactivates these rows one after the other, then refreshes once. A role only accepted at first counts as done
    /// when that refresh shows it gone.
    func deactivateInTurn(_ targets: [(rowId: String, name: String)]) async -> [IntentSummary.Deactivation] {
        var results: [IntentSummary.Deactivation] = [], unconfirmed: [(index: Int, roleId: String)] = []
        var sent = false
        let start = Date.now
        for target in targets {
            // Read again by id: a refresh may have deleted the row since the question, or another request started.
            guard let assignment = liveAssignment(id: target.rowId), let roleId = assignment.eligibleRole?.id else {
                results.append(.init(name: target.name, error: String(localized: "no longer active")))
                continue
            }
            guard !isBusy(assignment) else {
                results.append(.init(name: target.name, error: String(localized: "in progress")))
                continue
            }
            sent = true
            let result = await deactivate(assignment, refreshAfter: false)
            if result == .unconfirmed { unconfirmed.append((results.count, roleId)) }
            results.append(.init(name: target.name, error: result == .done ? nil
                                 : rowErrors[target.rowId] ?? String(localized: "failed")))
        }
        if sent { await refresh() }
        for item in unconfirmed where history.lastRequest(of: item.roleId, [.deactivate], since: start)?.status == .provisioned {
            results[item.index] = .init(name: results[item.index].name)
        }
        return results
    }
}
