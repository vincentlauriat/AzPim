import AzPimCore
import Foundation

/// Where the durations of the last refreshes are kept (`PreferenceKeys.loadTimes`).
struct LoadTimeMemory {
    var load: () -> LoadTimeLog
    var save: (LoadTimeLog?) -> Void

    static func defaults(_ defaults: UserDefaults) -> LoadTimeMemory {
        LoadTimeMemory(load: {
            defaults.data(forKey: PreferenceKeys.loadTimes).flatMap { try? JSONDecoder().decode(LoadTimeLog.self, from: $0) }
                ?? LoadTimeLog()
        }, save: { log in
            guard let data = log.flatMap({ try? JSONEncoder().encode($0) }) else {
                return defaults.removeObject(forKey: PreferenceKeys.loadTimes)
            }
            defaults.set(data, forKey: PreferenceKeys.loadTimes)
        })
    }

    /// Nothing written to disk (tests, snapshots, demo).
    static func inMemory() -> LoadTimeMemory {
        final class Box { var log = LoadTimeLog() }
        let box = Box()
        return LoadTimeMemory(load: { box.log }, save: { box.log = $0 ?? LoadTimeLog() })
    }
}

extension RoleStore {
    /// Keeps the duration of a finished background refresh. Not one the user asked for, which may include the time spent
    /// in a sign-in window, nor one that reached nothing.
    func recordLoadTime(_ timing: RefreshTiming, policies: Int) {
        guard let first = timing.first, let total = timing.total, !isOffline else { return }
        let accounts = storedAccounts(), supersession = supersession(accounts)
        let roles = accounts.filter { !supersession.isRetired($0.id) }.map(\.eligibleRoles.count).reduce(0, +)
        var log = loadTimes.load()
        log.add(LoadTime(date: .now, first: first / .seconds(1), total: total / .seconds(1), roles: roles, policies: policies))
        loadTimes.save(log)
    }

    /// The organization's name, which a Microsoft sign-in does not give: read once per launch, kept when it cannot be.
    func refreshTenantName(of account: Account, service: PIMService) async {
        let id = account.id, tenantId = account.tenantId
        guard account.mode == .msal, let source = service.source(for: .azureResource),
              refreshErrors[id]?[.azureResource] == nil, tenantNamesRead.insert(id).inserted else { return }
        do {
            guard let name = try await source.tenantName(of: tenantId), Self.isStored(account) else { return }
            if account.tenantName != name { account.tenantName = name }
        } catch {
            // Stopped, not answered: the next refresh asks again.
            if Self.isCancellation(error) { tenantNamesRead.remove(id) }
        }
    }
}
