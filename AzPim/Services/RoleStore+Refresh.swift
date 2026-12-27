import AzPimCore
import Foundation
import SwiftData

// MARK: - Refresh triggers

extension RoleStore {
    func storedAccounts() -> [Account] {
        (try? context.fetch(FetchDescriptor<Account>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
    }

    /// The accounts of a pass: one list per identity, loaded at the same time; inside a list, one by one, Microsoft
    /// sign-ins first.
    static func refreshOrder(_ accounts: [Account]) -> [[UUID]] {
        // The same person, as `Supersession` sees it: same tenant, and same object id or sign-in name.
        let same = { (lhs: Account, rhs: Account) in
            lhs.tenantId.lowercased() == rhs.tenantId.lowercased()
                && (lhs.objectId.lowercased() == rhs.objectId.lowercased() || lhs.upn.lowercased() == rhs.upn.lowercased())
        }
        var lists: [[Account]] = []
        for account in accounts {
            let matching = lists.filter { $0.contains { same($0, account) } }
            lists.removeAll { $0.contains { same($0, account) } }
            lists.append(matching.flatMap { $0 } + [account])
        }
        return lists.map { list in
            (list.filter { $0.mode == .msal } + list.filter { $0.mode != .msal }).map(\.id)
        }
    }

    /// Settings › Refresh interval: the new interval applies at once, counted from the last refresh.
    func restartAutoRefresh() {
        let interval = Double(accounts.settings.refreshIntervalMinutes * 60)
        let elapsed = lastRefresh.map { Date.now.timeIntervalSince($0) } ?? interval   // never refreshed: now
        startAutoRefresh(after: max(0, interval - elapsed))
    }

    /// Refresh when the panel opens and the data is older than 60 s (PRD open question 10).
    func refreshIfStale() async {
        if let lastRefresh, Date.now.timeIntervalSince(lastRefresh) < 60 { return }
        // Opening the panel must not pop a Microsoft sign-in window: the banner offers it.
        await TokenInteraction.$isBackground.withValue(true) { await refresh() }
    }
}

// MARK: - Expiry

extension RoleStore {
    /// Refreshes once when a cached activation has just expired, so the panel, the favorites and Extend
    /// stop relying on it (Azure is the source of truth). Returns the next expiry still to come (one fetch per tick).
    func refreshAfterExpiry() -> Date? {
        let activated = ((try? context.fetch(FetchDescriptor<ActiveAssignment>())) ?? []).filter { $0.assignmentType == .activated }
        let now = Date.now
        let expired = activated.compactMap(\.endAt).filter { $0 <= now }.max()
        if let expired, expired != refreshedForExpiry {
            refreshedForExpiry = expired
            Task { await TokenInteraction.$isBackground.withValue(true) { await self.refresh() } }
        }
        return activated.compactMap(\.endAt).filter { $0 > now }.min()
    }

    func expiredActivationEnd() -> Date? {
        let all = (try? context.fetch(FetchDescriptor<ActiveAssignment>())) ?? []
        return all.filter { $0.assignmentType == .activated }.compactMap(\.endAt).filter { $0 <= .now }.max()
    }
}
