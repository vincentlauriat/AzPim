import Foundation

/// Activation timing (PRD success metric, T4.5).
public enum ActivationStats {
    /// Median of `timeToActivation` over provisioned activations started from the panel.
    /// Records without `panelOpenedAt` (deep links, notification actions, favorites run from Shortcuts) are excluded.
    public static func medianTimeToActivation(_ records: [ActivationRecord]) -> TimeInterval? {
        median(records.filter { $0.action == .activate && $0.status == .provisioned }.compactMap(\.timeToActivation)
            .filter { $0 >= 0 })
    }

    public static func median(_ values: [TimeInterval]) -> TimeInterval? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}

/// History retention (AppSettings.historyRetentionDays). Pending requests are kept while they are polled.
public enum Retention {
    /// A request still undecided after this many days is no longer polled.
    public static let pollDays = 7

    /// Marks requests still undecided after `pollDays` as failed: they expired or were decided while the app
    /// was not running, and would otherwise show "Pending" forever and block Activate. Returns them.
    @discardableResult
    public static func markAbandoned(_ records: [ActivationRecord], now: Date = .now) -> [ActivationRecord] {
        let limit = now.addingTimeInterval(-Double(pollDays) * 86_400)
        let abandoned = records.filter { ($0.status == .pendingApproval || $0.status == .sent) && $0.sentAt < limit }
        for record in abandoned {
            record.status = .failed
            // Stored: stays in the language of the day it was written.
            record.errorMessage = L10n.string("""
                No answer after \(pollDays) days: the request expired or was decided while AzPim was not running. \
                Check the Azure portal.
                """, locale: nil)
        }
        return abandoned
    }

    public static func cutoff(days: Int, now: Date = .now) -> Date {
        now.addingTimeInterval(-Double(days) * 86_400)
    }

    public static func expired(_ records: [ActivationRecord], days: Int, now: Date = .now) -> [ActivationRecord] {
        let limit = cutoff(days: days, now: now)
        return records.filter { $0.sentAt < limit && $0.status != .pendingApproval }
    }
}

/// CSV export of the History Window (RFC 4180 quoting).
public enum HistoryCSV {
    public static let header = ["sent_at", "account", "action", "role", "scope", "source", "duration", "status",
                                "justification", "ticket", "time_to_activation_s", "favorite", "error"]

    public static func make(_ records: [ActivationRecord]) -> String {
        let iso = ISO8601DateFormatter()
        var lines = [header.joined(separator: ",")]
        for record in records {
            let fields: [String?] = [
                iso.string(from: record.sentAt), record.account?.upn, record.action.rawValue, record.roleName,
                record.scopeName, record.sourceRaw, record.requestedDuration, record.status.rawValue, record.justification,
                record.ticketNumber, record.timeToActivation.map { String(format: "%.1f", $0) }, record.viaFavorite,
                record.errorMessage
            ]
            lines.append(fields.map { escape($0 ?? "") }.joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    public static func escape(_ field: String) -> String {
        // Leading = + - @ tab CR would run as a formula in Excel / Numbers (OWASP CSV injection).
        var value = field
        if let first = value.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) { value = "'" + value }
        // Scalars, not Characters: "\r\n" is a single Character and would hide a lone "\n".
        guard value.unicodeScalars.contains(where: { ",\"\r\n".unicodeScalars.contains($0) }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

extension ActivationRecord {
    /// A sent request whose outcome could not be read counts as waiting this long, then the role can be asked again.
    public static let sentWaitSeconds: TimeInterval = 15 * 60

    /// A request still waiting for its outcome, with a request id (one without could never be polled nor cancelled):
    /// pending approval (until `Retention.markAbandoned`), or sent in the last 15 minutes. The panel shows Pending,
    /// the sheet refuses another request and a favorite run does not send it again. Never a deactivation: it does not
    /// stop the role from being activated.
    public func isWaiting(at now: Date = .now) -> Bool {
        guard action != .deactivate else { return false }
        return switch status {
        case .pendingApproval: remoteRequestId != nil
        case .sent: remoteRequestId != nil && now.timeIntervalSince(sentAt) < Self.sentWaitSeconds
        default: false
        }
    }
}

/// Result of one role of a favorite run (T4.2).
public struct FavoriteRoleResult: Sendable, Equatable {
    public let roleName: String
    public let status: RequestStatus?
    public let error: String?

    public init(roleName: String, status: RequestStatus?, error: String? = nil) {
        self.roleName = roleName
        self.status = status
        self.error = error
    }

    /// Sent counts as success: the request reached Azure, so it must not be reported as failed (nor sent again).
    public var succeeded: Bool { status == .provisioned || status == .pendingApproval || status == .sent }
}

public enum FavoriteRun {
    /// Toast text: "2 of 2 activated", plus pending and failures per role.
    public static func summary(_ results: [FavoriteRoleResult], locale: Locale? = nil) -> String {
        let activated = results.filter { $0.status == .provisioned }.count
        let pending = results.filter { $0.status == .pendingApproval }.count
        var text = L10n.string("\(activated) of \(results.count) activated", locale: locale)
        if pending > 0 { text += L10n.string(", \(pending) pending approval", locale: locale) }
        let sent = results.filter { $0.status == .sent }.count
        if sent > 0 { text += L10n.string(", \(sent) sent, not confirmed yet", locale: locale) }
        let failures = results.filter { !$0.succeeded }
        if !failures.isEmpty {
            let failed = L10n.string("failed", locale: locale)
            text += " — " + failures.map { L10n.string("\($0.roleName): \($0.error ?? failed)", locale: locale) }.joined(separator: "; ")
        }
        return text
    }

    /// Input for one favorite item: duration capped by policy, justification from the item or the last one used.
    /// `answers`: what the grouped favorite sheet asked once. Its justification, when typed, goes to every role; its
    /// ticket (the one of the role's tenant) only to the roles whose policy requires one. Without answers a ticket is
    /// never taken from memory: the role is not sent.
    public static func input(for item: FavoriteItem, policy: RolePolicy, lastJustification: String?,
                             answers: FavoriteAnswers? = nil, tenantId: String = "") -> Result<ActivationInput, Validation.Failure> {
        var ticketNumber: String?, ticketSystem: String?
        if policy.requiresTicket {
            guard let ticket = answers?.tickets[TicketRecall.tenantKey(tenantId)],
                  Validation.ticketSystem(ticket.system, required: true) == nil,
                  Validation.ticketNumber(ticket.number, required: true) == nil else { return .failure(.empty("ticket")) }
            ticketNumber = ticket.number.trimmingCharacters(in: .whitespacesAndNewlines)
            ticketSystem = ticket.system.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let typed = (answers?.justification ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let justification = typed.isEmpty ? ownJustification(item, last: lastJustification) : typed
        if let error = Validation.justification(justification, required: policy.requiresJustification) {
            return .failure(error)
        }
        // Capped by the policy, or by the app's cap when the policy is unknown (never more than the sheet allows).
        var duration = item.duration
        let max = (policy.maxDuration ?? ActivationDuration.unknownPolicyMax)
        if let cap = ISODuration.seconds(max), let wanted = ISODuration.seconds(duration), wanted > cap {
            duration = ISODuration.string(cap)
        }
        if case .failure(let error) = Validation.duration(duration, policyMax: policy.maxDuration) { return .failure(error) }
        return .success(ActivationInput(duration: duration, justification: justification, ticketNumber: ticketNumber,
                                        ticketSystem: ticketSystem))
    }
}

/// Extend activation (T4.1). PIM `SelfExtend` targets expiring *assignments* (14-day window, admin approval),
/// not activations: an activation is extended by activating again with the same parameters.
public enum ExtendPlan: Equatable, Sendable {
    case reactivate(ActivationInput)
    case blocked(String)

    public static func decide(policy: RolePolicy, lastJustification: String?, lastDuration: String?,
                              activeSince: Date, now: Date = .now, locale: Locale? = nil) -> ExtendPlan {
        if policy.requiresApproval {
            return .blocked(L10n.string("This role needs approval: extending would end the current activation before the approval.",
                                        locale: locale))
        }
        if policy.requiresTicket {
            return .blocked(L10n.string("This role needs a ticket: open the panel to activate it again.", locale: locale))
        }
        if policy.requiresMFA {
            return .blocked(L10n.string("This role needs MFA: open the panel to activate it again.", locale: locale))
        }
        if now.timeIntervalSince(activeSince) < 300 {
            return .blocked(L10n.string("Azure refuses changes within 5 minutes of activation.", locale: locale))
        }
        // `lastJustification`: the one of the activation being extended. Sent only when the policy asks for one.
        let justification = policy.requiresJustification ? lastJustification ?? "" : ""
        if policy.requiresJustification, Validation.justification(justification, required: true) != nil {
            return .blocked(L10n.string("No previous justification for this role: open the panel to activate it again.",
                                        locale: locale))
        }
        // The last duration of this role, else 1 h (least privilege, never the policy maximum), capped by the policy.
        let duration = ActivationDuration.iso(ActivationDuration.defaultMinutes(lastUsed: lastDuration,
                                                                               policyMax: policy.maxDuration))
        return .reactivate(ActivationInput(duration: duration, justification: justification))
    }

    /// True when Azure / Graph refused an activation because the role is already active
    /// (then the extension deactivates first, and activates again).
    public static func isAlreadyActive(_ error: Error) -> Bool {
        guard case PIMError.http(let status, let code, let message) = error, status == 400 || status == 409 else { return false }
        let text = "\(code ?? "") \(message)".lowercased()
        return text.contains("roleassignmentexists") || text.contains("already exists") || text.contains("already active")
    }
}
