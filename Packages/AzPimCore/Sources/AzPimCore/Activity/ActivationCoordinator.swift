import Foundation

/// The exchanges with Azure behind an activation, a deactivation and an extension: what to do when an answer is lost or
/// only says "accepted". It never sends a write twice, and stores nothing: the caller keeps the records.
@MainActor
public struct ActivationCoordinator {
    /// Waits before each look at the list when the answer to an activation is lost (14 s in all).
    public static let lostAnswerDelays = [0, 2, 4, 8]
    /// Waits between the checks of a deactivation Azure accepted without confirming it (30 s in all).
    public static let confirmationDelays = [2, 4, 8, 16]
    /// Waits before each activation of an extension: Azure may still report the old one for a few seconds.
    public static let extensionDelays = [0, 3, 6, 12]
    /// On a bad network each check can take a while too: no new one after this long.
    private let checksLimit: Duration
    private let sleep: @Sendable (Duration) async throws -> Void

    public init(checksLimit: Duration = .seconds(45), sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.checksLimit = checksLimit
        self.sleep = sleep
    }

    // MARK: - Activation

    /// Sends an activation. When its answer is lost, Azure's list says whether it was applied, for 14 s; else the error.
    public func activate(_ input: ActivationInput, for remote: RemoteEligibility, principalId: String,
                         source: any PIMSource) async throws -> RequestOutcome {
        let start = Date.now
        do {
            return try await source.activate(remote, principalId: principalId, input: input)
        } catch where Self.mayHaveBeenApplied(error) {
            let lost = ContinuousClock.now
            for delay in Self.lostAnswerDelays where ContinuousClock.now - lost < checksLimit {
                if delay > 0 { try? await sleep(.seconds(delay)) }
                let rows = await listedActivations(of: remote, source: source) ?? []
                // A minute of clock skew: the activation that was there before is at least 5 minutes old.
                if rows.contains(where: { $0.startAt > start.addingTimeInterval(-60) }) {
                    return RequestOutcome(requestId: nil, status: .provisioned)
                }
            }
            throw error
        }
    }

    /// Second half of an extension: runs `attempt` until it answers false (do not try again) or the last one is done.
    public func activateAgain(_ attempt: (_ isLast: Bool) async -> Bool) async {
        for (index, delay) in Self.extensionDelays.enumerated() {
            if delay > 0 { try? await sleep(.seconds(delay)) }
            guard await attempt(index == Self.extensionDelays.count - 1) else { return }
        }
    }

    // MARK: - Deactivation

    /// Ends an activation and says what it became: `provisioned` only once Azure says it is applied or no longer lists
    /// the activation, `sent` when that is still unknown after the checks. `accepted` gets Azure's first answer, before
    /// the checks. Throws when the request was certainly not applied.
    public func deactivate(_ remote: RemoteEligibility, principalId: String, source: any PIMSource,
                           accepted: (RequestOutcome) -> Void) async throws -> RequestStatus {
        let outcome: RequestOutcome
        do {
            outcome = try await source.deactivate(remote, principalId: principalId)
        } catch where Self.mayHaveBeenApplied(error) {
            // No usable answer, or Azure no longer knows the activation: what it lists decides. It may list an
            // activation for a few seconds after its end, so one that is still there proves nothing.
            if await isActive(remote, source: source) == false { return .provisioned }
            return await confirmDeactivation(nil, of: remote, source: source)
        }
        accepted(outcome)
        guard outcome.status == .sent else { return outcome.status }
        return await confirmDeactivation(outcome.requestId, of: remote, source: source)
    }

    /// Asks Azure about a deactivation it only accepted, until it is decided, the activation is gone, or 30 s passed
    /// (`sent`: still not known).
    private func confirmDeactivation(_ requestId: String?, of remote: RemoteEligibility,
                                     source: any PIMSource) async -> RequestStatus {
        let start = ContinuousClock.now
        for delay in Self.confirmationDelays where ContinuousClock.now - start < checksLimit {
            try? await sleep(.seconds(delay))
            if let requestId, let status = try? await source.status(ofRequest: requestId, action: .deactivate), status != .sent {
                return status
            }
            if await isActive(remote, source: source) == false { return .provisioned }
        }
        return .sent
    }

    // MARK: - What Azure lists

    /// Whether Azure lists an activation of this eligibility now; nil when it could not be read.
    private func isActive(_ remote: RemoteEligibility, source: any PIMSource) async -> Bool? {
        await listedActivations(of: remote, source: source).map { !$0.isEmpty }
    }

    private func listedActivations(of remote: RemoteEligibility, source: any PIMSource) async -> [RemoteAssignment]? {
        guard let list = try? await source.assignments() else { return nil }
        return list.filter {
            $0.type == .activated && ($0.endAt ?? .distantFuture) > .now
                && ($0.linkedEligibilityId?.lowercased() == remote.id.lowercased() || $0.matchKey == remote.matchKey)
        }
    }

    /// Errors after which the request may have reached Azure and been applied (a write is never sent twice).
    nonisolated static func mayHaveBeenApplied(_ error: Error) -> Bool {
        switch error {
        case PIMError.http(let status, let code, _):
            if status >= 500 || code?.caseInsensitiveCompare("RoleAssignmentDoesNotExist") == .orderedSame { return true }
        case PIMError.decoding: return true   // accepted, with an answer AzPim could not read
        default: break
        }
        if let url = error as? URLError { return url.code == .timedOut || url.code == .networkConnectionLost }
        return false
    }
}
