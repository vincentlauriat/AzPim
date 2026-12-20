import Foundation
import SwiftData

/// Reads and cleans the stored requests (`ActivationRecord`). It never saves: the caller does, with its own changes.
@MainActor
public struct HistoryService {
    private let context: ModelContext

    public init(context: ModelContext) {
        self.context = context
    }

    /// The last request of these kinds sent for a role since `date`.
    public func lastRequest(of roleId: String, _ actions: Set<ActivationAction>, since date: Date) -> ActivationRecord? {
        let descriptor = FetchDescriptor<ActivationRecord>(predicate: #Predicate { $0.eligibleRoleId == roleId && $0.sentAt >= date },
                                                           sortBy: [SortDescriptor(\.sentAt, order: .reverse)])
        return ((try? context.fetch(descriptor)) ?? []).first { actions.contains($0.action) }
    }

    /// The accepted or still unconfirmed activations and extensions of this role sent since the activation started
    /// (5 minutes of clock skew allowed), latest first, under any account the role's account supersedes. Extend is
    /// refused for approval roles, so an accepted request starts at about the time it was sent.
    public func requests(behindActivationOf roleId: String, since activeSince: Date,
                         supersession: Supersession) -> [ActivationRecord] {
        let provisioned = RequestStatus.provisioned.rawValue, sent = RequestStatus.sent.rawValue
        let descriptor = FetchDescriptor<ActivationRecord>(predicate: #Predicate {
            $0.statusRaw == provisioned || $0.statusRaw == sent
        })
        let earliest = activeSince.addingTimeInterval(-RequestTracker.clockSkew)
        return ((try? context.fetch(descriptor)) ?? [])
            .filter {
                ($0.action == .activate || $0.action == .extend) && $0.requestedDuration != nil && $0.sentAt >= earliest
                    && supersession.resolve(eligibleRoleId: $0.eligibleRoleId, source: $0.source) == roleId
            }
            .sorted { $0.sentAt > $1.sentAt }
    }

    /// The request of this role still waiting for its outcome, if any (`ActivationRecord.isWaiting`), including one
    /// sent for the same eligibility through an Azure CLI account the role's account has since superseded.
    /// Only undecided records are fetched (the sheet asks on every clock tick).
    public func waitingRequest(for roleId: String, at now: Date = .now, supersession: Supersession) -> ActivationRecord? {
        let pending = RequestStatus.pendingApproval.rawValue, sent = RequestStatus.sent.rawValue
        let descriptor = FetchDescriptor<ActivationRecord>(predicate: #Predicate {
            $0.statusRaw == pending || $0.statusRaw == sent
        })
        return ((try? context.fetch(descriptor)) ?? []).first {
            $0.isWaiting(at: now) && supersession.resolve(eligibleRoleId: $0.eligibleRoleId, source: $0.source) == roleId
        }
    }

    /// Deletes the records older than the retention setting (requests waiting for an approver are kept), and the
    /// justifications no record holds any more (TRD: deleted with history).
    public func purge(olderThan days: Int) {
        let records = (try? context.fetch(FetchDescriptor<ActivationRecord>())) ?? []
        Retention.markAbandoned(records)
        let expired = Retention.expired(records, days: days)
        for record in expired {
            context.delete(record)
        }
        let removed = Set(expired.map(\.id))
        let kept = records.filter { !removed.contains($0.id) }
        for role in (try? context.fetch(FetchDescriptor<EligibleRole>())) ?? [] where role.lastJustification != nil {
            if !kept.contains(where: { $0.eligibleRoleId == role.id && $0.justification == role.lastJustification }) {
                role.lastJustification = nil
            }
        }
    }
}
