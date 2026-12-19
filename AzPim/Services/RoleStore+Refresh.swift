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
        var order: [String] = [], lists: [String: [Account]] = [:]
        for account in accounts {
            let identity = "\(account.tenantId)|\(account.objectId)".lowercased()
            if lists[identity] == nil { order.append(identity) }
            lists[identity, default: []].append(account)
        }
        return order.compactMap { lists[$0] }.map { list in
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
