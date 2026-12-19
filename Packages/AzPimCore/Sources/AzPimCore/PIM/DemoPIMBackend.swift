import Foundation

/// The tenant of the iPhone demo mode (App Store review, Guideline 2.1): fictional roles held in memory and answered
/// through the same `PIMSource` interface as ARM and Graph, so the store, the Activation Sheet, Extend and History run
/// their real paths. Nothing leaves the device: no token is read, no request is sent.
///
/// An activation takes `provisioningDelay` (Azure takes a few seconds) and lasts its requested duration, capped by the
/// role's policy. Azure's refusals the app relies on are reproduced: "already active" (Extend deactivates first), a
/// missing justification or ticket. A deactivation applies at once: the next refresh no longer lists the activation.
public actor DemoPIMBackend {
    private var eligibilities: [RemoteEligibility]
    /// Per eligibility id.
    private var policies: [String: RolePolicy]
    private var assignments: [RemoteAssignment]
    private let provisioningDelay: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var requestCount = 0

    public init(eligibilities: [RemoteEligibility], policies: [String: RolePolicy] = [:],
                assignments: [RemoteAssignment] = [], provisioningDelay: Duration = .milliseconds(1500),
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.eligibilities = eligibilities
        self.policies = policies
        self.assignments = assignments
        self.provisioningDelay = provisioningDelay
        self.sleep = sleep
    }

    /// The roles cached for `account` (the demo fixtures), as the tenant that holds them: the first refresh finds the
    /// same rows under the same ids, so favorites and History keep pointing at them.
    @MainActor
    public static func mirroring(_ account: Account, provisioningDelay: Duration = .milliseconds(1500)) -> DemoPIMBackend {
        let prefix = "\(account.id.uuidString)|"
        let roles = account.eligibleRoles
        let assignments = account.activeAssignments.map { row in
            RemoteAssignment(id: row.id.hasPrefix(prefix) ? String(row.id.dropFirst(prefix.count)) : row.id,
                             source: row.source,
                             roleDefinitionId: row.eligibleRole?.roleDefinitionId
                                ?? BuiltInRoles.named(row.roleName, source: row.source)?.id ?? "demo-\(row.roleName)",
                             roleName: row.roleName, scope: row.scope, scopeName: row.scopeName, type: row.assignmentType,
                             startAt: row.startAt, endAt: row.endAt, linkedEligibilityId: row.eligibleRole?.remoteId)
        }
        return DemoPIMBackend(eligibilities: roles.map(\.remote),
                              policies: Dictionary(roles.map { ($0.remoteId, $0.policy) }, uniquingKeysWith: { first, _ in first }),
                              assignments: assignments, provisioningDelay: provisioningDelay)
    }

    /// One source per kind (Azure resources, Entra roles, PIM groups).
    public nonisolated func sources() -> [any PIMSource] {
        RoleSource.allCases.map { DemoPIMSource(source: $0, backend: self) }
    }

    // MARK: - Reads

    func eligibilities(of source: RoleSource) -> [RemoteEligibility] {
        eligibilities.filter { $0.source == source }
    }

    /// Activations past their end are gone, as in Azure.
    func assignments(of source: RoleSource) -> [RemoteAssignment] {
        let now = Date.now
        return assignments.filter { $0.source == source && ($0.endAt.map { $0 > now } ?? true) }
    }

    func policy(for eligibility: RemoteEligibility) -> RolePolicy {
        policies[eligibility.id] ?? RolePolicy(maxDuration: "PT8H")
    }

    // MARK: - Requests

    func activate(_ eligibility: RemoteEligibility, input: ActivationInput) async throws -> RequestOutcome {
        let policy = policy(for: eligibility)
        if policy.requiresJustification && input.justification.trimmingCharacters(in: .whitespaces).isEmpty {
            throw PIMError.http(status: 400, code: "JustificationRule", message: "A justification is required.")
        }
        if policy.requiresTicket && (input.ticketNumber ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            throw PIMError.http(status: 400, code: "TicketInfoRule", message: "A ticket number is required.")
        }
        try refuseIfActive(eligibility)
        try await sleep(provisioningDelay)
        try refuseIfActive(eligibility)   // another request may have landed meanwhile (actor reentrancy)
        var seconds = ISODuration.seconds(input.duration) ?? 3600
        if let max = policy.maxDuration.flatMap(ISODuration.seconds) { seconds = min(seconds, max) }
        requestCount += 1
        let now = Date.now
        assignments.append(RemoteAssignment(id: "demo-activation-\(requestCount)", source: eligibility.source,
                                            roleDefinitionId: eligibility.roleDefinitionId, roleName: eligibility.roleName,
                                            scope: eligibility.scope, scopeName: eligibility.scopeName, type: .activated,
                                            startAt: now, endAt: now.addingTimeInterval(seconds),
                                            linkedEligibilityId: eligibility.id))
        return RequestOutcome(requestId: "demo-request-\(requestCount)", status: .provisioned)
    }

    func deactivate(_ eligibility: RemoteEligibility) throws -> RequestOutcome {
        guard activation(of: eligibility) != nil else {
            throw PIMError.http(status: 400, code: "RoleAssignmentDoesNotExist", message: "This role is not active.")
        }
        assignments.removeAll { $0.type == .activated && Self.links($0, to: eligibility) }
        requestCount += 1
        return RequestOutcome(requestId: "demo-request-\(requestCount)", status: .provisioned)
    }

    private func refuseIfActive(_ eligibility: RemoteEligibility) throws {
        if activation(of: eligibility) != nil {
            throw PIMError.http(status: 400, code: "RoleAssignmentExists", message: "The role assignment already exists.")
        }
    }

    private func activation(of eligibility: RemoteEligibility) -> RemoteAssignment? {
        assignments(of: eligibility.source).first { $0.type == .activated && Self.links($0, to: eligibility) }
    }

    private static func links(_ assignment: RemoteAssignment, to eligibility: RemoteEligibility) -> Bool {
        assignment.linkedEligibilityId.map { $0 == eligibility.id } ?? (assignment.matchKey == eligibility.matchKey)
    }
}

/// One kind of role of the demo tenant (`DemoPIMBackend.sources()`).
public struct DemoPIMSource: PIMSource {
    public let source: RoleSource
    let backend: DemoPIMBackend

    public func eligibilities() async throws -> [RemoteEligibility] { await backend.eligibilities(of: source) }
    public func assignments() async throws -> [RemoteAssignment] { await backend.assignments(of: source) }
    public func policy(for eligibility: RemoteEligibility) async throws -> RolePolicy { await backend.policy(for: eligibility) }

    public func activate(_ eligibility: RemoteEligibility, principalId: String,
                         input: ActivationInput) async throws -> RequestOutcome {
        try await backend.activate(eligibility, input: input)
    }

    public func deactivate(_ eligibility: RemoteEligibility, principalId: String) async throws -> RequestOutcome {
        try await backend.deactivate(eligibility)
    }

    /// Microsoft's description of the demo's built-in roles, from the app (no request); none for its groups.
    public func roleDescription(roleDefinitionId: String, scope: String) async throws -> RoleDescriptionInfo? {
        RoleDescriptionInfo(text: BuiltInRoles.find(source: source, roleDefinitionId: roleDefinitionId)?.english, isBuiltIn: true)
    }

    /// The demo tenant has no approval role: nothing ever waits.
    public func pendingRequests() async throws -> [RemoteRequest] { [] }
    public func status(ofRequest id: String, action: ActivationAction) async throws -> RequestStatus { .provisioned }
    public func cancel(request id: String) async throws {}
}

/// The token provider of the demo account: never asked (the demo sources take no token), and it refuses if it were.
public struct DemoTokenProvider: TokenProvider {
    public init() {}

    public var mode: SignInMode { .msal }

    public func token(for resource: Resource, tenantId: String?, claims: String?) async throws -> AccessToken {
        throw TokenError.failed("Demo mode: nothing is sent to Microsoft.")
    }

    public func identity(tenantId: String?) async throws -> SignedInIdentity {
        throw TokenError.failed("Demo mode: nothing is sent to Microsoft.")
    }
}
