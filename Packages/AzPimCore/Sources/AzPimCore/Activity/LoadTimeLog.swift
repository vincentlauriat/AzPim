import Foundation

/// One background refresh: durations and counts only, never who or what.
public struct LoadTime: Codable, Equatable, Sendable {
    public let date: Date
    /// Seconds until the first account showed its roles, and until the end.
    public let first: Double
    public let total: Double
    public let roles: Int
    /// Policies read, the others coming from the 24 h cache.
    public let policies: Int

    public init(date: Date, first: Double, total: Double, roles: Int, policies: Int) {
        self.date = date
        self.first = first
        self.total = total
        self.roles = roles
        self.policies = policies
    }
}

/// The last refreshes, to tell whether loading gets slower over time (Settings › Diagnostics).
public struct LoadTimeLog: Codable, Equatable, Sendable {
    public static let limit = 100

    /// Oldest first.
    public private(set) var entries: [LoadTime] = []

    public init() {}

    public mutating func add(_ entry: LoadTime) {
        entries.append(entry)
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }

    /// Median duration of the refreshes that read policies, or of those that found them all in the cache.
    public func usualTotal(readingPolicies: Bool) -> Double? {
        ActivationStats.median(entries.filter { ($0.policies > 0) == readingPolicies }.map(\.total))
    }

    public var usualFirst: Double? { ActivationStats.median(entries.map(\.first)) }
}
