import AzPimCore
import Foundation
import SwiftData

/// What a deactivation did. Anything but `done` leaves its message on the row (`rowErrors`).
enum DeactivationResult: Equatable {
    /// Azure confirmed the role is no longer held.
    case done
    /// Azure took the request without confirming it (or waits for an approver): the role may still be active.
    case unconfirmed
    /// Refused, canceled or not sent: the role is still active.
    case failed
}

// MARK: - Deactivate

extension RoleStore {
    /// Waits between the checks of a deactivation Azure accepted without confirming it (30 s in all).
    nonisolated static let confirmationDelays = [2, 4, 8, 16]

    /// Ends an activation. `done` only once Azure says it is applied or no longer lists the activation.
    @discardableResult
    func deactivate(_ assignment: ActiveAssignment, refreshAfter: Bool = true) async -> DeactivationResult {
        guard let account = assignment.account, let role = assignment.eligibleRole else {
            rowErrors[assignment.id] = String(localized: "This assignment is permanent and cannot be deactivated.")
            return .failed
        }
        // The row may be deleted by a refresh while the request runs: use copies after the first `await`.
        let rowId = assignment.id, remote = role.remote
        guard inFlight.insert(rowId).inserted else {
            rowErrors[rowId] = ActivationBlock.inProgress.message
            return .unconfirmed
        }
        defer { inFlight.remove(rowId) }
        rowErrors[rowId] = nil
        let record = ActivationRecord(account: account, eligibleRoleId: role.id, roleName: role.roleName,
                                      scopeName: role.scopeName, source: role.source, action: .deactivate)
        context.insert(record)
        var pim: (any PIMSource)?
        do {
            guard let source = try PIMService(sources: sources(for: account)).source(for: remote.source) else {
                throw TokenError.consentRequired
            }
            pim = source
            let outcome = try await source.deactivate(remote, principalId: account.objectId)
            if Self.isStored(record) {
                record.remoteRequestId = outcome.requestId
                record.status = outcome.status
                persist()   // the request id survives a quit during the checks below
            }
            var status = outcome.status
            if status == .sent { status = await confirmDeactivation(outcome.requestId, of: remote, source: source) }
            return await finishDeactivation(record, rowId: rowId, status: status, refreshAfter: refreshAfter)
        } catch {
            // No usable answer, or Azure no longer knows the activation: what it lists decides. It may list an
            // activation for a few seconds after its end, so one that is still there proves nothing.
            if Self.mayHaveBeenApplied(error), let pim {
                let gone = await isActive(remote, source: pim) == false
                let status = gone ? .provisioned : await confirmDeactivation(nil, of: remote, source: pim)
                return await finishDeactivation(record, rowId: rowId, status: status, refreshAfter: refreshAfter)
            }
            fail(record, rowId: rowId, status: .failed, message: Self.message(for: error))
            return .failed
        }
    }

    private func finishDeactivation(_ record: ActivationRecord, rowId: String, status: RequestStatus,
                                    refreshAfter: Bool) async -> DeactivationResult {
        // A refresh confirmed it during the checks.
        if Self.isStored(record), record.status == .provisioned, status != .provisioned { return .done }
        let result: DeactivationResult
        switch status {
        case .provisioned:
            result = .done
            if Self.isStored(record) {
                record.status = .provisioned
                record.completedAt = .now
            }
        case .sent, .pendingApproval:
            result = .unconfirmed
            if Self.isStored(record) { record.status = status }
            rowErrors[rowId] = status == .sent
                ? String(localized: "Deactivation sent, not confirmed yet: the role may still be active. Check it in the Azure portal.")
                : String(localized: "The deactivation is waiting for approval: the role is still active.")
        case .denied, .canceled, .failed:
            fail(record, rowId: rowId, status: status, message: RequestRefused(status: status).localizedDescription)
            return .failed
        }
        persist()
        if refreshAfter { await refresh() }
        return result
    }

    private func fail(_ record: ActivationRecord, rowId: String, status: RequestStatus, message: String) {
        rowErrors[rowId] = message
        guard Self.isStored(record) else { return }
        record.status = status
        record.errorMessage = message
        persist()
    }

    /// Asks Azure about a deactivation it only accepted, until it is decided, the activation is gone, or 30 s passed
    /// (`sent`: still not known).
    private func confirmDeactivation(_ requestId: String?, of remote: RemoteEligibility,
                                     source: any PIMSource) async -> RequestStatus {
        let start = ContinuousClock.now
        // On a bad network each check can take a while too: no new one after 45 s.
        for delay in Self.confirmationDelays where ContinuousClock.now - start < .seconds(45) {
            try? await sleep(.seconds(delay))
            if let requestId, let status = try? await source.status(ofRequest: requestId, action: .deactivate), status != .sent {
                return status
            }
            if await isActive(remote, source: source) == false { return .provisioned }
        }
        return .sent
    }

    /// Whether Azure lists an activation of this eligibility now; nil when it could not be read.
    private func isActive(_ remote: RemoteEligibility, source: any PIMSource) async -> Bool? {
        await listedActivations(of: remote, source: source).map { !$0.isEmpty }
    }

    func listedActivations(of remote: RemoteEligibility, source: any PIMSource) async -> [RemoteAssignment]? {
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

// MARK: - Requests confirmed by a refresh

extension RoleStore {
    /// Settles the requests Azure accepted without confirming from what it lists now: an activation whose role became
    /// active since, a deactivation whose role is no longer active. Sources that failed say nothing.
    func confirmSentRequests(of account: Account, failedSources: Set<RoleSource>) {
        let sent = account.records.filter {
            $0.status == .sent && !failedSources.contains($0.source) && (Self.needsPolling($0) || Self.lostItsAnswer($0))
        }
        guard !sent.isEmpty else { return }
        // Rows the refresh just deleted stay in the relationship until the save.
        let live = account.activeAssignments.filter { Self.isStored($0) && $0.assignmentType == .activated && $0.isLive() }
        for record in sent {
            // Unknown role (no longer eligible): nothing to match the activations with.
            guard account.eligibleRoles.contains(where: { $0.id == record.eligibleRoleId }) else { continue }
            let rows = live.filter { $0.eligibleRole?.id == record.eligibleRoleId }
            // 5 minutes of clock skew; an activation being extended is older than that (Azure's own rule).
            if record.action == .deactivate {
                // A row that started later is another activation, if one was asked for since (never on the dates alone:
                // this device's clock may be wrong).
                let askedAgain = lastRequest(of: record.eligibleRoleId, [.activate, .extend], since: record.sentAt) != nil
                guard !rows.contains(where: { !askedAgain || $0.startAt <= record.sentAt }) else { continue }
                record.completedAt = .now
            } else {
                let started = rows.first { $0.startAt > record.sentAt.addingTimeInterval(-Self.minimumActiveTime) }
                guard let started else { continue }
                // When the role became active, not when a refresh noticed.
                record.completedAt = max(record.sentAt, started.startAt)
            }
            record.status = .provisioned
        }
    }

    /// A deactivation whose answer never came: no request to ask about, only the list of activations can settle it,
    /// for 15 minutes (later, the activation may simply have ended).
    private static func lostItsAnswer(_ record: ActivationRecord) -> Bool {
        record.action == .deactivate && record.remoteRequestId == nil
            && Date.now.timeIntervalSince(record.sentAt) < ActivationRecord.sentWaitSeconds
    }
}

// MARK: - Interrupted extensions

/// Where the extensions in progress are noted: `[eligible role id: start]`. An Extend deactivates, then activates again;
/// if the app ends in between, the next launch says the role is not active any more.
struct ExtendJournal {
    var load: () -> [String: Date]
    var save: ([String: Date]) -> Void

    static let key = "extensionsInProgress"

    static func defaults(_ defaults: UserDefaults) -> ExtendJournal {
        ExtendJournal(load: { defaults.dictionary(forKey: key)?.compactMapValues { $0 as? Date } ?? [:] },
                      save: { $0.isEmpty ? defaults.removeObject(forKey: key) : defaults.set($0, forKey: key) })
    }

    /// Nothing written to disk (tests, snapshots, demo).
    static func inMemory() -> ExtendJournal {
        final class Box { var values: [String: Date] = [:] }
        let box = Box()
        return ExtendJournal(load: { box.values }, save: { box.values = $0 })
    }

    func set(_ date: Date?, for roleId: String) {
        var all = load()
        all[roleId] = date
        save(all)
    }
}

extension RoleStore {
    /// After a refresh: an extension noted by an earlier run of the app, whose role is not active, is announced once.
    /// The role is not activated again on its own: the user may no longer need it.
    func reportInterruptedExtensions() async {
        for (roleId, start) in extendJournal.load() where !extending.contains(roleId) {
            guard let role = resolvedRole(id: roleId), let account = role.account else {
                // Its account may not have loaded yet, or it is gone for good.
                if Date.now.timeIntervalSince(start) > 86_400 { extendJournal.set(nil, for: roleId) }
                continue
            }
            // Only on what Azure just listed.
            guard loadedSources[account.id]?.contains(role.source) == true,
                  refreshErrors[account.id]?[role.source] == nil else { continue }
            // One of its requests is still undecided: too early to say.
            if lastRequest(of: role.id, [.deactivate, .extend, .activate], since: start)?.status == .sent,
               Date.now.timeIntervalSince(start) < ActivationRecord.sentWaitSeconds { continue }
            extendJournal.set(nil, for: roleId)
            guard Date.now.timeIntervalSince(start) < 86_400,
                  !activeActivations().contains(where: { $0.eligibleRole?.id == role.id }) else { continue }
            await announce(title: "\(role.displayRoleName) — \(role.displayScopeName)",
                           body: String(localized: """
                            AzPim closed during an extension: the role is not active. \
                            Activate it again if you need it.
                            """),
                           roleId: role.id)
        }
    }
}
