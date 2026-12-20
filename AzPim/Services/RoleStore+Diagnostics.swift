import AzPimCore
import Foundation
import os

/// How long a refresh took, the time spent in a sign-in window included. Durations only, never who or what.
struct RefreshTiming: Equatable {
    private static let log = Logger(subsystem: "fr.vincentlauriat.azpim", category: "Refresh")
    /// Stops while the device sleeps.
    private let start = SuspendingClock.now
    /// Until the first account was loaded (its roles show before its policies are read).
    private(set) var first: Duration?
    private(set) var total: Duration?

    mutating func accountLoaded() { if first == nil { first = SuspendingClock.now - start } }

    mutating func finished() {
        let total = SuspendingClock.now - start
        self.total = total
        Self.log.info("Refresh: \(total.description, privacy: .public)")
    }

    /// « 2.3 sec », nil while running.
    var totalText: String? { total.map(Self.text) }

    static func text(_ duration: Duration) -> String {
        duration.formatted(.units(allowed: [.seconds], width: .abbreviated, fractionalPart: .show(length: 1)).locale(AppLanguage.locale))
    }
}

/// State of one kind of role for one account (Settings › Diagnostics).
enum SourceState: Equatable {
    case working
    /// Not read yet in this launch.
    case notLoaded
    /// Entra roles and PIM groups with an Azure CLI account.
    case needsMicrosoftSignIn
    /// Microsoft sign-in without Entra access yet.
    case notEnabled
    case consentRequired
    case failed(ErrorKind)

    var isProblem: Bool {
        switch self {
        case .consentRequired, .failed: true
        default: false
        }
    }

    var text: String {
        switch self {
        case .working: String(localized: "Working")
        case .notLoaded: String(localized: "Not checked yet")
        case .needsMicrosoftSignIn: String(localized: "Needs a Microsoft sign-in")
        case .notEnabled: String(localized: "Entra roles not enabled")
        case .consentRequired: ErrorKind.consentRequired.message
        case .failed(let kind): kind.message
        }
    }

    /// Category for the copied report: Microsoft's own messages can name people and resources.
    var code: String {
        switch self {
        case .working: "ok"
        case .notLoaded: "not checked"
        case .needsMicrosoftSignIn: "needs Microsoft sign-in"
        case .notEnabled: "Entra not enabled"
        case .consentRequired: "admin consent required"
        case .failed(let kind):
            switch kind {
            case .offline: "offline"
            case .timedOut: "timed out"
            case .throttled: "throttled"
            case .cliNotFound: "Azure CLI not found"
            case .cliExpired: "Azure CLI session expired"
            case .cliStepUp: "Azure CLI needs MFA"
            case .interactionRequired: "sign-in needed"
            case .consentRequired: "admin consent required"
            case .forbidden: "forbidden"
            case .other: "other error"
            }
        }
    }
}

extension RoleStore {
    func state(of source: RoleSource, for account: Account) -> SourceState {
        if source != .azureResource {
            switch account.directoryAccess {
            case .notApplicable: return .needsMicrosoftSignIn
            case .notRequested: return .notEnabled
            case .consentRequired: return .consentRequired
            case .enabled: break
            }
        }
        let errors = refreshErrors[account.id] ?? [:]
        if let error = errors[source] { return .failed(error) }
        return loadedSources[account.id]?.contains(source) == true ? .working : .notLoaded
    }

    /// Nothing was ever read for this account. A source without consent leaves `lastRefreshAt` empty, but the others answered.
    func isFirstLoad(_ account: Account) -> Bool {
        account.lastRefreshAt == nil && (loadedSources[account.id] ?? []).isEmpty
    }

    /// When the last refresh of this account failed, at least in part: the date of the last complete one. The sources
    /// that answered since are newer. Nil when the data is current, or was never loaded.
    func staleSince(_ account: Account) -> Date? {
        refreshErrors[account.id]?.isEmpty == false ? account.lastRefreshAt : nil
    }

    /// « 14:32 » today, else with the day.
    static func syncTime(_ date: Date, now: Date = .now) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? date.appFormatted(date: .omitted, time: .shortened)
            : date.appFormatted(date: .abbreviated, time: .shortened)
    }

    /// « Synced at 14:32 » or « Some roles may be out of date. Last complete sync: 14:32 »; nil before the first complete refresh.
    func syncText(_ account: Account) -> String? {
        if let stale = staleSince(account).map({ Self.syncTime($0) }) {
            return String(localized: "Some roles may be out of date. Last complete sync: \(stale)")
        }
        return account.lastRefreshAt.map { String(localized: "Synced at \(Self.syncTime($0))") }
    }

    /// Plain text for a bug report, in English: no name, tenant, role or Microsoft message.
    func diagnosticReport(_ accounts: [Account], version: String) -> String {
        let iso = ISO8601DateFormatter()
        var lines = ["AzPim \(version), \(ProcessInfo.processInfo.operatingSystemVersionString)"]
        for (index, account) in accounts.enumerated() {
            lines.append("Account \(index + 1): \(account.mode == .azureCLI ? "Azure CLI" : "Microsoft")"
                         + ", \(account.eligibleRoles.count) eligible, last complete sync "
                         + (account.lastRefreshAt.map(iso.string) ?? "never"))
            lines += RoleSource.allCases.map { "  \($0.rawValue): \(state(of: $0, for: account).code)" }
        }
        if let total = timing?.total { lines.append("Last refresh: \(total)") }
        let log = loadTimes.load()
        if let last = log.entries.last {
            let seconds = { (value: Double?) in value.map { String(format: "%.1f s", $0) } ?? "none" }
            lines.append("Background refreshes kept: \(log.entries.count), \(last.roles) roles; median: "
                         + "first roles \(seconds(log.usualFirst)), end \(seconds(log.usualTotal(readingPolicies: false))), "
                         + "end when policies are read \(seconds(log.usualTotal(readingPolicies: true)))")
        }
        if let sync = favoriteSync {
            lines.append("iCloud: \(sync.status), account \(sync.hasCloudAccount ? "signed in" : "unknown"), "
                         + "read \(sync.lastPull.map(iso.string) ?? "never"), written \(sync.lastPush.map(iso.string) ?? "never"), "
                         + "\(sync.waitingCount) groups held back")
        }
        lines.append("Local storage: \(storageFailed ? "failing" : "ok")")
        return lines.joined(separator: "\n")
    }
}
