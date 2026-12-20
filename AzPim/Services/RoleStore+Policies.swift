import AzPimCore
import Foundation

// MARK: - Policies

extension RoleStore {
    /// Reads the policies not read for 24 h (`PolicyCache`), a few at a time; each is stored as it arrives. Once the
    /// service throttles, the rest waits for the next refresh.
    func refreshPolicies(of account: Account, service: PIMService) async {
        struct Read: Sendable {
            let roleId: String
            let remote: RemoteEligibility
            let source: any PIMSource
        }
        let reads = account.eligibleRoles.filter(Self.isStored).compactMap { role -> Read? in
            guard policyCache.needsRead(role.id, fetchedAt: role.policyFetchedAt) else { return nil }
            return service.source(for: role.source).map { Read(roleId: role.id, remote: role.remote, source: $0) }
        }
        await BoundedTasks.run(reads, limit: PolicyCache.maxConcurrentReads) { read in
            await Result { try await read.source.policy(for: read.remote) }
        } receive: { read, result in
            switch result {
            case .success(let policy):
                policyCache.succeeded(read.roleId)
                policiesRead += 1
                // By id: the account, or the role, may be removed while the policies are read.
                eligibleRole(id: read.roleId)?.policy = policy
                return true
            case .failure(let error) where Self.isCancellation(error):
                policyReadsFailed = true
                return false   // nothing learnt about the policy: read at the next refresh
            case .failure(let error):
                policyCache.failed(read.roleId, error: error)
                policyReadsFailed = true
                if case PIMError.throttled = error { return false }
                return true
            }
        }
    }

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

private extension Result where Failure == Error {
    init(_ operation: () async throws -> Success) async {
        do { self = .success(try await operation()) } catch { self = .failure(error) }
    }
}
