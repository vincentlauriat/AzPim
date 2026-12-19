import Foundation

/// Which role policies a refresh reads again: one read less than 24 h ago is kept, one that failed waits before the next
/// try. The Activation Sheet and Extend read a policy directly and are not concerned.
public struct PolicyCache: Sendable, Equatable {
    public static let lifetime: TimeInterval = 86_400
    /// Wait after a failure (unknown policy, network): not on every refresh.
    public static let retryDelay: TimeInterval = 3600
    /// Policy reads in flight at once per account.
    public static let maxConcurrentReads = 4

    private var retryAt: [String: Date] = [:]

    public init() {}

    public func needsRead(_ roleId: String, fetchedAt: Date?, now: Date = .now) -> Bool {
        if let fetchedAt, now.timeIntervalSince(fetchedAt) < Self.lifetime { return false }
        return retryAt[roleId].map { $0 <= now } ?? true
    }

    public mutating func succeeded(_ roleId: String) { retryAt[roleId] = nil }

    /// A throttled read is tried again once the service's delay is over, at the earliest a minute later.
    public mutating func failed(_ roleId: String, error: Error, now: Date = .now) {
        var delay = Self.retryDelay
        if case PIMError.throttled(let retryAfter) = error { delay = max(60, retryAfter ?? 60) }
        retryAt[roleId] = now.addingTimeInterval(delay)
    }
}
