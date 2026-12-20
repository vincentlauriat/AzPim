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
    /// in a sign-in window, nor one slowed down by the network or by throttling: its waits say nothing about AzPim.
    func recordLoadTime(_ timing: RefreshTiming, policies: Int) {
        guard let first = timing.first, let total = timing.total, !policyReadsFailed,
              !refreshErrors.values.contains(where: { $0.values.contains(where: Self.isPassing) }) else { return }
        let accounts = storedAccounts(), supersession = supersession(accounts)
        guard !accounts.isEmpty else { return }   // all removed meanwhile
        let roles = accounts.filter { !supersession.isRetired($0.id) }.map(\.eligibleRoles.count).reduce(0, +)
        var log = loadTimes.load()
        log.add(LoadTime(date: .now, first: first / .seconds(1), total: total / .seconds(1), roles: roles, policies: policies))
        loadTimes.save(log)
    }

    /// The network or the service for now, not an answer about the account.
    private static func isPassing(_ kind: ErrorKind) -> Bool {
        switch kind {
        case .offline, .timedOut, .throttled: true
        default: false
        }
    }

    /// The organizations' names, which a Microsoft sign-in does not give: read once per launch, after a refresh that
    /// loaded the Azure roles, without holding it nor ever opening a sign-in window.
    func readTenantNames() {
        guard tenantNames == nil else { return }
        let accounts = storedAccounts().filter {
            $0.mode == .msal && !tenantNamesRead.contains($0.id) && loadedSources[$0.id]?.contains(.azureResource) == true
                && refreshErrors[$0.id]?[.azureResource] == nil
        }
        guard !accounts.isEmpty else { return }
        tenantNames = Task {
            await TokenInteraction.$isBackground.withValue(true) {
                for account in accounts where Self.isStored(account) { await readTenantName(of: account) }
            }
            tenantNames = nil
        }
    }

    private func readTenantName(of account: Account) async {
        let id = account.id, tenantId = account.tenantId
        guard let source = try? PIMService(sources: sources(for: account)).source(for: .azureResource) else { return }
        do {
            let name = try await source.tenantName(of: tenantId)
            tenantNamesRead.insert(id)
            guard let name, Self.isStored(account), account.tenantName != name else { return }
            account.tenantName = name
            persist()
        } catch {
            // The next refresh asks again, unless Azure said no.
            if case PIMError.http(let status, _, _) = error, status < 500, status != 429 { tenantNamesRead.insert(id) }
        }
    }
}
