import AzPimCore
import Foundation

/// The store's role descriptions: the cache (a JSON file beside the store, not in SwiftData) and the reads in flight.
struct RoleDescriptions {
    var cache = RoleDescriptionCache()
    /// Where `cache` is kept; nil keeps it in memory (demo mode, snapshots, tests).
    let url: URL?
    var loaded: Bool
    /// Keys being read now (several details may ask at once: one read per key).
    var inFlight: Set<String> = []
    /// Reads that failed in this launch: not retried until the next one.
    var failed: Set<String> = []

    init(url: URL? = RoleDescriptionCache.defaultURL) {
        self.url = url
        loaded = url == nil
    }
}

// MARK: - Role descriptions

/// What a role does, under its details (Roles Window, iPhone role detail). Seeded by the refresh when Graph's answer
/// carries the role definition or group (Entra roles, PIM groups), read lazily when a detail opens otherwise (Azure
/// roles), refreshed after 30 days. Never blocks, never shows an error.
extension RoleStore {
    /// The text to show for a row, in the app's language; nil when there is none yet. Reads the cache only.
    func explanation(for row: RoleRow) -> RoleExplanation? {
        let definition = roleDefinitionId(for: row)
        let key = RoleDescriptionCache.key(source: row.source, roleDefinitionId: definition, scope: row.scope)
        return RoleExplanation.resolve(source: row.source, roleDefinitionId: definition, roleName: row.roleName,
                                       described: key.flatMap(descriptions.cache.description(for:)))
    }

    /// Reads the row's description from Microsoft when it is unknown or older than 30 days (the detail's `.task`),
    /// unless the curated text is what shows. Through the account's own sources: the demo tenant answers itself.
    func ensureDescription(for row: RoleRow) async {
        loadDescriptions()
        let definition = roleDefinitionId(for: row)
        guard let key = RoleDescriptionCache.key(source: row.source, roleDefinitionId: definition, scope: row.scope),
              descriptions.cache.needsFetch(key), !descriptions.inFlight.contains(key), !descriptions.failed.contains(key),
              !RoleExplanation.isCurated(source: row.source, roleDefinitionId: definition),
              let account = row.account,
              let source = try? PIMService(sources: sources(for: account)).source(for: row.source) else { return }
        descriptions.inFlight.insert(key)
        defer { descriptions.inFlight.remove(key) }
        let scope = row.scope, roleDefinitionId = definition ?? row.roleName
        do {
            // Opening a detail never opens a Microsoft sign-in window.
            let described = try await TokenInteraction.$isBackground.withValue(true) {
                try await source.roleDescription(roleDefinitionId: roleDefinitionId, scope: scope)
            }
            guard let described else { return }
            descriptions.cache.record(described, for: key)
            saveDescriptions()
        } catch {
            // A detail closed mid-read asks again when it opens; a refused read waits for the next launch.
            if !Self.isCancellation(error) { descriptions.failed.insert(key) }
        }
    }

    /// After a refresh: keeps the descriptions Graph returned with the roles (none is a known answer too, so the
    /// detail does not ask for it with a scope the app lacks), and the role definition of each assignment (a
    /// permanent row has no eligible role to read it from). The file is written only when something changed.
    func recordDescriptions(_ snapshot: AccountSnapshot, account: Account) {
        loadDescriptions()
        var cache = descriptions.cache
        let described = snapshot.eligibilities.map { ($0.source, $0.roleDefinitionId, $0.scope, $0.roleDescription) }
            + snapshot.assignments.map { ($0.source, $0.roleDefinitionId, $0.scope, $0.roleDescription) }
        for (source, definition, scope, description) in described {
            guard let description, let key = RoleDescriptionCache.key(source: source, roleDefinitionId: definition, scope: scope)
            else { continue }
            cache.refresh(description, for: key)
        }
        for remote in snapshot.assignments {
            cache.definitions[ActiveAssignment.localId(accountId: account.id, remoteId: remote.id)] = remote.roleDefinitionId
        }
        // A complete answer: the account's assignments it no longer lists are forgotten (their ids are never reused).
        if snapshot.errors.isEmpty {
            let prefix = "\(account.id.uuidString)|"
            let current = Set(snapshot.assignments.map { ActiveAssignment.localId(accountId: account.id, remoteId: $0.id) })
            cache.definitions = cache.definitions.filter { !$0.key.hasPrefix(prefix) || current.contains($0.key) }
        }
        guard cache != descriptions.cache else { return }
        descriptions.cache = cache
        saveDescriptions()
    }

    /// Accounts removed or signed out: their assignments' role definitions go.
    func forgetDescriptions(ofAccountsOtherThan ids: Set<UUID>) {
        var cache = descriptions.cache
        cache.keepDefinitions(ofAccounts: ids)
        guard cache != descriptions.cache else { return }
        descriptions.cache = cache
        saveDescriptions()
    }

    /// Settings › Delete All Local Data: the cache and its file go.
    func forgetDescriptions() {
        descriptions.cache = RoleDescriptionCache()
        descriptions.failed = []
        descriptions.loaded = true
        if let url = descriptions.url { try? FileManager.default.removeItem(at: url) }
    }

    /// Reads the file once (at `start()`, off the drawing of any view).
    func loadDescriptions() {
        guard !descriptions.loaded else { return }
        descriptions.loaded = true
        if let url = descriptions.url { descriptions.cache = RoleDescriptionCache.load(from: url) }
    }

    private func roleDefinitionId(for row: RoleRow) -> String? {
        row.role?.roleDefinitionId ?? row.assignment.flatMap { descriptions.cache.definitions[$0.id] }
    }

    private func saveDescriptions() {
        guard let url = descriptions.url else { return }
        try? descriptions.cache.save(to: url)
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError { return true }
        return (error as? URLError)?.code == .cancelled
    }
}
