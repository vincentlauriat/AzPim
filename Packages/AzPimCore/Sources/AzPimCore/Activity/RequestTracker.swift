import Foundation

/// Which requests AzPim still follows, and what the list of activations says about them.
public enum RequestTracker {
    /// Clock differences allowed between this device and Azure; also the age under which Azure ends no activation.
    public static let clockSkew: TimeInterval = 5 * 60

    /// Requests still waiting for a decision, polled for 7 days at most (older ones may hold a name-only ARM id).
    public static func needsPolling(_ record: ActivationRecord, now: Date = .now) -> Bool {
        (record.status == .pendingApproval || record.status == .sent) && record.remoteRequestId != nil
            && now.timeIntervalSince(record.sentAt) < Double(Retention.pollDays) * 86_400
    }

    /// A request only accepted, that the list of activations can settle. A deactivation whose answer never came has no
    /// request to ask about: only the list tells, for 15 minutes (later, the activation may simply have ended).
    public static func isSettledByList(_ record: ActivationRecord, now: Date = .now) -> Bool {
        guard record.status == .sent else { return false }
        if needsPolling(record, now: now) { return true }
        return record.action == .deactivate && record.remoteRequestId == nil
            && now.timeIntervalSince(record.sentAt) < ActivationRecord.sentWaitSeconds
    }

    /// When the request took effect, from the start dates of the role's activations listed now; nil when the list does
    /// not confirm it. `askedAgain`: an activation of the role was asked for after this request.
    public static func completion(of record: ActivationRecord, activeSince starts: [Date], askedAgain: Bool,
                                  now: Date = .now) -> Date? {
        if record.action == .deactivate {
            // The activation it ended is at least 5 minutes older than the request (Azure ends no younger one): one that
            // started more than the clock skew after it is another, asked for here or elsewhere (the portal). Within the
            // skew, only if this app asked for one since: this device's clock may be wrong.
            return starts.contains {
                $0 <= record.sentAt.addingTimeInterval(clockSkew) && (!askedAgain || $0 <= record.sentAt)
            } ? nil : now
        }
        // An activation being extended is older than the clock skew. The date is when the role became active, not when a
        // refresh noticed.
        return starts.first { $0 > record.sentAt.addingTimeInterval(-clockSkew) }.map { max(record.sentAt, $0) }
    }
}
