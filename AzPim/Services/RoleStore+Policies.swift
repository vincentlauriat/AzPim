import AzPimCore
import Foundation

// MARK: - Policies

extension RoleStore {
    /// Fetches the policy now if it was never read (Activation Sheet needs it before validating).
    func ensurePolicy(for role: EligibleRole) async {
        guard role.policyFetchedAt == nil, let account = role.account,
              let source = try? PIMService(sources: sources(for: account)).source(for: role.source),
              let policy = try? await source.policy(for: role.remote), Self.isStored(role) else { return }
        role.policy = policy
        persist()
    }

    /// Reads the policy from Azure / Graph now, ignoring the 24 h cache. False if it could not be read.
    func refreshPolicy(for role: EligibleRole) async -> Bool {
        guard let account = role.account,
              let source = try? PIMService(sources: sources(for: account)).source(for: role.source),
              let policy = try? await source.policy(for: role.remote), Self.isStored(role) else { return false }
        role.policy = policy
        persist()
        return true
    }
}
