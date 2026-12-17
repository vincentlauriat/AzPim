import AzPimCore
import Foundation

// MARK: - Role descriptions

/// What a role does, under its details (Roles Window, iPhone role detail). Microsoft's descriptions are kept in
/// `roleDescriptions` (a JSON file beside the store, not in SwiftData): seeded by the refresh when Graph's answer
/// carries them, read lazily when a detail opens, refreshed after 30 days. Never blocks, never shows an error.
extension RoleStore {
    /// The text to show for a row, in the app's language; nil when there is none yet.
    /// Reads the cache only: the file is loaded by `ensureDescription(for:)`, never while a view is being drawn.
    func explanation(for row: RoleRow) -> RoleExplanation? {
        let definition = roleDefinitionId(for: row)
        let key = RoleDescriptionCache.key(source: row.source, roleDefinitionId: definition, scope: row.scope)
        return RoleExplanation.resolve(source: row.source, roleDefinitionId: definition, roleName: row.roleName,
                                       microsoft: key.flatMap(roleDescriptions.text(for:)))
    }

    /// Reads the row's description from Microsoft when it is unknown or older than 30 days (the detail's `.task`).
    /// Through the account's own sources: the demo tenant answers itself, nothing reaches Microsoft.
    func ensureDescription(for row: RoleRow) async {
        loadDescriptionsIfNeeded()
        let definition = roleDefinitionId(for: row)
        guard let key = RoleDescriptionCache.key(source: row.source, roleDefinitionId: definition, scope: row.scope),
              roleDescriptions.needsFetch(key), !descriptionFailures.contains(key),
              let account = row.account,
              let source = try? PIMService(sources: sources(for: account)).source(for: row.source) else { return }
        // Several details may ask at once: one read per key.
        descriptionFailures.insert(key)
        let roleName = row.roleName, scope = row.scope
        // Opening a detail never opens a Microsoft sign-in window.
        let text: String?
        do {
            text = try await TokenInteraction.$isBackground.withValue(true) {
                try await source.roleDescription(roleDefinitionId: definition ?? roleName, roleName: roleName, scope: scope)
            }
        } catch {
            return   // no description shown; asked again at the next launch
        }
        descriptionFailures.remove(key)
        roleDescriptions.record(text, for: key)
        saveDescriptions()
    }

    /// After a refresh: keeps the descriptions Graph returned with the roles, and the role definition of each
    /// assignment (a permanent row has no eligible role to read it from).
    func recordDescriptions(_ snapshot: AccountSnapshot, account: Account) {
        loadDescriptionsIfNeeded()
        var cache = roleDescriptions
        let described = snapshot.eligibilities.map { ($0.source, $0.roleDefinitionId, $0.scope, $0.roleDescription) }
            + snapshot.assignments.map { ($0.source, $0.roleDefinitionId, $0.scope, $0.roleDescription) }
        for (source, definition, scope, text) in described {
            guard let text, let key = RoleDescriptionCache.key(source: source, roleDefinitionId: definition, scope: scope)
            else { continue }
            cache.record(text, for: key)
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
        guard cache != roleDescriptions else { return }
        roleDescriptions = cache
        saveDescriptions()
    }

    private func roleDefinitionId(for row: RoleRow) -> String? {
        row.role?.roleDefinitionId ?? row.assignment.flatMap { roleDescriptions.definitions[$0.id] }
    }

    private func loadDescriptionsIfNeeded() {
        guard !descriptionsLoaded else { return }
        descriptionsLoaded = true
        if let descriptionsURL { roleDescriptions = RoleDescriptionCache.load(from: descriptionsURL) }
    }

    private func saveDescriptions() {
        guard let descriptionsURL else { return }
        try? roleDescriptions.save(to: descriptionsURL)
    }
}
