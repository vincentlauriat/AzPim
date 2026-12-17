import AzPimCore
import Foundation

// MARK: - Refresh triggers

extension RoleStore {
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
