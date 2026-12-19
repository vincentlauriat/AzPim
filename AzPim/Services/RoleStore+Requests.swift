import AzPimCore
import Foundation
import SwiftData

/// Extend, favorites and pending requests (ImplementationPlan T4.1–T4.3).
extension RoleStore {
    // MARK: - Extend (T4.1)

    /// Extends an activation (see `ExtendPlan`): Azure keeps one activation per eligibility, so the current one is
    /// ended and the role activated again with its last parameters. Returns the text of the follow-up notification,
    /// which always says whether the role is still held.
    func extend(eligibleRoleId: String) async -> String {
        await runExtend(eligibleRoleId: eligibleRoleId).text
    }

    /// Extend from the expiry notification: the follow-up body never carries an Azure error, only whether the role is
    /// still held; the detail stays on the panel row (`rowErrors`).
    func extendFromNotification(eligibleRoleId: String) async -> String {
        let result = await runExtend(eligibleRoleId: eligibleRoleId)
        return result.notification ?? result.text
    }

    /// `notification`: the generic text for the follow-up notification when `text` holds an error detail.
    private func runExtend(eligibleRoleId: String) async -> (text: String, notification: String?) {
        // A role of a superseded Azure CLI account (an older notification) is extended under the Microsoft sign-in.
        guard let role = resolvedRole(id: eligibleRoleId) else { return (String(localized: "This role is no longer eligible."), nil) }
        let roleId = role.id
        guard !extending.contains(roleId) else { return (String(localized: "An extension is already running for this role."), nil) }
        extending.insert(roleId)
        defer { extending.remove(roleId) }
        guard let current = activeActivations().first(where: { $0.eligibleRole?.id == roleId }) else {
            return (String(localized: "\(role.displayRoleName) is no longer active."), nil)
        }
        // The active row stays busy too (`isBusy`), through the policy read, the deactivation and the waits between
        // attempts, even when a refresh replaces it meanwhile.
        let activeSince = current.startAt
        // The justification and the duration of the request that made this activation, never an older one.
        let records = activationRecords(of: role, since: activeSince)
        let made = records.first { $0.status == .provisioned }
        // Only a request Azure has not confirmed yet: nothing to reuse safely, and no other justification is sent.
        if made == nil, records.contains(where: { $0.status == .sent }) {
            let reason = String(localized: "This activation isn't confirmed yet.")
            return (String(localized: "\(reason) The role is still active."), nil)
        }
        // Never decide on a cached or default policy: ending the activation must be safe to undo.
        guard await refreshPolicy(for: role) else {
            return (String(localized: "Couldn't read the role's policy: not extended, the role is still active."), nil)
        }
        // No such request (activated elsewhere): no justification; the duration remembered for the role, else 1 h.
        switch ExtendPlan.decide(policy: role.policy, lastJustification: made?.justification,
                                 lastDuration: made?.requestedDuration ?? lastDuration(for: role), activeSince: activeSince) {
        case .blocked(let reason):
            return (String(localized: "\(reason) The role is still active."), nil)
        case .reactivate(let input):
            return await reactivate(role, input: input)
        }
    }

    /// The accepted or still unconfirmed activations and extensions of this role sent since the activation started
    /// (5 minutes of clock skew allowed), latest first, under any account the role's account supersedes. Extend is
    /// refused for approval roles, so an accepted request starts at about the time it was sent.
    private func activationRecords(of role: EligibleRole, since activeSince: Date) -> [ActivationRecord] {
        let supersession = supersession()
        let provisioned = RequestStatus.provisioned.rawValue, sent = RequestStatus.sent.rawValue
        let descriptor = FetchDescriptor<ActivationRecord>(predicate: #Predicate {
            $0.statusRaw == provisioned || $0.statusRaw == sent
        })
        let earliest = activeSince.addingTimeInterval(-300)
        return ((try? context.fetch(descriptor)) ?? [])
            .filter {
                ($0.action == .activate || $0.action == .extend) && $0.requestedDuration != nil && $0.sentAt >= earliest
                    && supersession.resolve(eligibleRoleId: $0.eligibleRoleId, source: $0.source) == role.id
            }
            .sorted { $0.sentAt > $1.sentAt }
    }

    /// An active row is busy while its own request runs, or while its role is extended: keyed on the eligible role,
    /// not on the row, so the row a refresh puts in its place during the extension (new instance id) is busy too.
    func isBusy(_ assignment: ActiveAssignment) -> Bool {
        busy.contains(assignment.id) || assignment.eligibleRole.map { extending.contains($0.id) } == true
    }

    private func reactivate(_ role: EligibleRole, input: ActivationInput) async -> (text: String, notification: String?) {
        let roleId = role.id
        guard let current = activeActivations().first(where: { $0.eligibleRole?.id == roleId }) else {
            return (String(localized: "\(role.displayRoleName) is no longer active."), nil)
        }
        // Noted until the end: if the app stops in between, the next launch says the role is no longer active.
        extendJournal.set(.now, for: roleId)
        defer { extendJournal.set(nil, for: roleId) }
        if let stopped = await endBeforeExtending(current, name: role.displayRoleName) { return stopped }
        let restarted = Date.now
        let status = await activateAgain(roleId, input: input)
        await refresh()
        return extensionText(settledStatus(status, of: roleId, since: restarted), roleId: roleId, input: input)
    }

    /// First half of an extension. Nil once Azure confirmed the role is no longer held; else the text that says why the
    /// extension stops there, and nothing is activated.
    private func endBeforeExtending(_ current: ActiveAssignment, name: String) async -> (text: String, notification: String?)? {
        let currentId = current.id
        switch await deactivate(current, refreshAfter: false) {
        case .done: return nil
        case .unconfirmed:
            // Activating now could be refused, or be ended by the deactivation still on its way.
            await refresh()
            return (String(localized: """
                \(name) was not extended: Azure has not confirmed the deactivation. Check the role in the panel or in the \
                Azure portal before activating it again.
                """), nil)
        case .failed:
            let detail = rowErrors[currentId] ?? String(localized: "deactivation failed")
            return (String(localized: "Couldn't extend: \(detail). The role is still active."),
                    String(localized: "Couldn't extend. The role is still active; the panel shows why."))
        }
    }

    /// Second half. Azure may still report the old activation for a few seconds after the deactivation. Refusals that
    /// are retried leave no record: History shows one extension, plus the last refusal if every attempt failed.
    private func activateAgain(_ roleId: String, input: ActivationInput) async -> RequestStatus? {
        var status: RequestStatus?
        let delays = [0, 3, 6, 12]
        for (attempt, delay) in delays.enumerated() {
            if delay > 0 { try? await sleep(.seconds(delay)) }
            // Read again by id: a refresh may have removed the role during the deactivation.
            guard let role = eligibleRole(id: roleId) else {
                rowErrors[roleId] = String(localized: "This role is no longer eligible.")
                return nil
            }
            status = await activate(role, input: input, fromPanel: false, action: .extend, refreshAfter: false,
                                    discardIfAlreadyActive: attempt < delays.count - 1)
            if status != nil || lastActivationError[roleId]?.alreadyActive != true { break }
        }
        return status
    }

    private func extensionText(_ status: RequestStatus?, roleId: String,
                               input: ActivationInput) -> (text: String, notification: String?) {
        switch status {
        case .provisioned?:
            let end = Date.now.addingTimeInterval(ISODuration.seconds(input.duration) ?? 0)
            return (String(localized: "Extended until \(end.appFormatted(date: .omitted, time: .shortened))."), nil)
        case .pendingApproval?:
            return (String(localized: "Role deactivated; the new activation is waiting for approval."), nil)
        case .sent?:
            return (String(localized: "Role deactivated; the new activation was sent but not confirmed yet. Check the panel in a moment."),
                    nil)
        default:
            let detail = rowErrors[roleId] ?? String(localized: "unknown error")
            return (String(localized: "Role deactivated; re-activation failed: \(detail). Activate it from the panel."),
                    String(localized: "Role deactivated; re-activation failed. Activate it from the panel, which shows why."))
        }
    }

    /// A request Microsoft answered with Failed, Denied or Canceled: nothing was activated.
    struct RequestRefused: LocalizedError {
        let status: RequestStatus
        var errorDescription: String? {
            String(localized: "Microsoft answered “\(status.rawValue)”: the request was not applied. Check the role in the Azure portal.")
        }
    }

    /// Panel open time if recent: a stale value (panel `onAppear` not called again) would inflate the median.
    var recentPanelOpen: Date? {
        guard let opened = panelOpenedAt, Date.now.timeIntervalSince(opened) < 600 else { return nil }
        return opened
    }

    static func message(for error: Error) -> String {
        ErrorKind.classify(error).message
    }

    func eligibleRole(id: String) -> EligibleRole? {
        var descriptor = FetchDescriptor<EligibleRole>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    // MARK: - Favorites (T4.2)

    /// Activates every role of a favorite without a sheet. Returns the toast text. `answers`: what the grouped favorite
    /// sheet asked (`favoriteNeeds`); without them a role that requires a ticket is not sent. `requireKnownPolicy`
    /// (links, Shortcuts): the policy is never read here, and a role whose policy was never read is not sent. `only`:
    /// the eligible role ids a confirmation listed as sent; any other role is not sent. `retrying`: these roles alone.
    @discardableResult
    func run(_ favorite: Favorite, fromPanel: Bool = true, answers: FavoriteAnswers? = nil,
             requireKnownPolicy: Bool = false, only: Set<String>? = nil) async -> String {
        await runFavorite(favorite, fromPanel: fromPanel, answers: answers, requireKnownPolicy: requireKnownPolicy, only: only).text
    }

    /// `run`, with each role's result: links tell a full success (notified) from anything else (a dialog).
    func runFavorite(_ favorite: Favorite, fromPanel: Bool = true, answers: FavoriteAnswers? = nil,
                     requireKnownPolicy: Bool = false, only: Set<String>? = nil,
                     retrying: Set<String>? = nil) async -> FavoriteOutcome {
        // Value copies: the model may be deleted while requests are in flight.
        let favoriteId = favorite.id, favoriteName = favorite.name, items = favorite.items
        guard !runningFavorites.contains(favoriteId) else {
            return FavoriteOutcome(text: String(localized: "\(favoriteName) is already running."), results: [], alreadyRunning: true)
        }
        runningFavorites.insert(favoriteId)
        defer { runningFavorites.remove(favoriteId) }
        let active = Set(activeActivations().compactMap { $0.eligibleRole?.id })
        var results: [FavoriteRoleResult] = [], sent: [(index: Int, roleId: String)] = []
        let start = Date.now
        for (item, resolved) in favoriteTargets(items, retrying: retrying) {
            // Roles saved under an Azure CLI account now replaced by a Microsoft sign-in run under the latter.
            guard let role = resolved, Self.isStored(role) else {
                results.append(.init(roleName: String(localized: "Unknown role"), status: nil,
                                     error: String(localized: "no longer eligible")))
                continue
            }
            let roleId = role.id, name = role.displayRoleName   // a refresh may delete the role meanwhile
            if active.contains(roleId) {
                results.append(.init(roleName: name, status: .provisioned))
                continue
            }
            // A request still waiting (approval, or sent and not confirmed) is not submitted a second time.
            if let waiting = waitingRequest(for: role) {
                results.append(.init(roleName: name, status: waiting.status))
                continue
            }
            if !requireKnownPolicy { await ensurePolicy(for: role) }
            // Links and Shortcuts send only what their confirmation showed: never on a policy's defaults, never a role
            // whose policy was read only after it.
            let refusal = !Self.isStored(role) ? String(localized: "no longer eligible")
                : requireKnownPolicy && role.policyFetchedAt == nil ? String(localized: "unreadable policy")
                : only.map { $0.contains(roleId) } == false ? String(localized: "not confirmed") : nil
            if let refusal {
                results.append(.init(roleName: name, status: nil, error: refusal))
                continue
            }
            switch FavoriteRun.input(for: item, policy: role.policy, lastJustification: role.lastJustification,
                                     answers: answers, tenantId: role.account?.tenantId ?? "") {
            case .failure(let failure):
                results.append(.init(roleName: name, status: nil, error: failure.userMessage))
            case .success(let input):
                let status = await activate(role, input: input, viaFavorite: favoriteName, fromPanel: fromPanel,
                                            refreshAfter: false)
                sent.append((results.count, roleId))
                results.append(.init(roleName: name, status: status, error: rowErrors[roleId]))
            }
        }
        await refresh()
        settle(&results, sent: sent, since: start)
        let text = FavoriteRun.summary(results)
        favoriteToast = (favoriteId, text)
        let refused = Set(sent.filter { results[$0.index].status == nil }.map(\.roleId))
        favoriteRetry = FavoriteRetry(favoriteId: favoriteId, roleIds: refused, answers: answers)
        return FavoriteOutcome(text: text, results: results)
    }

    /// The request of this role still waiting for its outcome, if any (`ActivationRecord.isWaiting`), including one
    /// sent for the same eligibility through an Azure CLI account the role's account has since superseded.
    /// Only undecided records are fetched (the sheet asks on every clock tick). `now`: the store clock in views, so a
    /// sent request stops blocking once its 15-minute window is over.
    func waitingRequest(for role: EligibleRole, at now: Date = .now) -> ActivationRecord? {
        let supersession = supersession()
        let pending = RequestStatus.pendingApproval.rawValue, sent = RequestStatus.sent.rawValue
        let descriptor = FetchDescriptor<ActivationRecord>(predicate: #Predicate {
            $0.statusRaw == pending || $0.statusRaw == sent
        })
        let records = (try? context.fetch(descriptor)) ?? []
        return records.first {
            $0.isWaiting(at: now) && supersession.resolve(eligibleRoleId: $0.eligibleRoleId, source: $0.source) == role.id
        }
    }

    func favorite(named name: String) -> Favorite? {
        let all = (try? context.fetch(FetchDescriptor<Favorite>())) ?? []
        return all.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    // MARK: - History (T4.3)

    /// Cancels a pending request (local record or request made elsewhere).
    func cancel(requestId: String, source: RoleSource, account: Account) async -> String? {
        let key = requestId.lowercased()
        cancellingRequests.insert(key)
        defer { cancellingRequests.remove(key) }
        do {
            guard let pim = try PIMService(sources: sources(for: account)).source(for: source) else {
                throw TokenError.consentRequired
            }
            try await pim.cancel(request: requestId)
            guard Self.isStored(account) else { return nil }
            for record in account.records where record.remoteRequestId?.lowercased() == requestId.lowercased() {
                record.status = .canceled
                record.completedAt = .now
            }
            pending[account.id]?.removeAll { $0.id.lowercased() == requestId.lowercased() }
            persist()
            return nil
        } catch {
            return Self.message(for: error)
        }
    }

    // MARK: - Pending requests and retention

    /// Pending approvals: lists them, and updates local records whose request was decided meanwhile (T4.3).
    /// ARM has no status filter on requests, so the full listing only runs while History is open or when local
    /// requests are still undecided.
    func refreshPending(of account: Account, service: PIMService, failedSources: Set<RoleSource>) async {
        let undecided = account.records.filter(Self.needsPolling)
        guard historyVisible || !undecided.isEmpty else {
            pending[account.id] = []
            pendingErrors[account.id] = nil
            return
        }
        let accountId = account.id
        var list: [RemoteRequest] = []
        var failure: String?
        for source in service.sources where !failedSources.contains(source.source) {
            do {
                list += try await source.pendingRequests()
            } catch {
                failure = Self.message(for: error)
            }
        }
        // Removed while its requests were listed: nothing to keep.
        guard Self.isStored(account) else { return }
        pending[accountId] = list.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
        pendingErrors[accountId] = failure
        let open = Set(list.map { $0.id.lowercased() })
        for record in undecided {
            await settle(record, service: service, open: open)
        }
    }

    /// Reads the outcome of a request no longer listed as pending, records it, then announces an approver's decision.
    private func settle(_ record: ActivationRecord, service: PIMService, open: Set<String>) async {
        guard Self.isStored(record), let requestId = record.remoteRequestId, !open.contains(requestId.lowercased()),
              let source = service.source(for: record.source),
              let status = try? await source.status(ofRequest: requestId, action: record.action),
              status != .pendingApproval, status != .sent, Self.isStored(record),
              // Checked after the await: a cancel from the app may have started or ended meanwhile.
              !cancellingRequests.contains(requestId.lowercased()), Self.needsPolling(record) else { return }
        let wasPending = record.status == .pendingApproval, opened = record.panelOpenedAt
        record.status = status
        if status == .provisioned {
            record.completedAt = .now
            // The approver's delay is not app speed: keep it out of the time-to-activation median.
            if wasPending { record.panelOpenedAt = nil }
        } else if !wasPending {
            showRefusal(record)
        }
        // The decision is recorded before it is announced. Not recorded: it waits for the next refresh, else it would
        // be announced now and again after a restart.
        guard persist() else {
            if wasPending {
                record.status = .pendingApproval
                record.completedAt = nil
                record.panelOpenedAt = opened
            }
            return
        }
        if wasPending { await announceDecision(record) }
    }

    private func announceDecision(_ record: ActivationRecord) async {
        guard record.action != .deactivate, Date.now.timeIntervalSince(record.sentAt) < 86_400,
              let text = RequestDecision.notification(status: record.status, roleName: record.displayRoleName,
                                                      scopeName: record.displayScopeName) else { return }
        // No banner to read: VoiceOver says the decision, as `announce` does for a result.
        if await !notifications.notify(title: text.title, body: text.body) {
            VoiceOverAnnouncer.post("\(text.title). \(text.body)")
        }
    }

    /// Requests still waiting for a decision, polled for 7 days at most (older ones may hold a name-only ARM id).
    static func needsPolling(_ record: ActivationRecord) -> Bool {
        (record.status == .pendingApproval || record.status == .sent) && record.remoteRequestId != nil
            && Date.now.timeIntervalSince(record.sentAt) < Double(Retention.pollDays) * 86_400
    }

    /// Deletes history older than the retention setting (pending requests are kept).
    func purgeHistory() {
        let records = (try? context.fetch(FetchDescriptor<ActivationRecord>())) ?? []
        Retention.markAbandoned(records)
        let expired = Retention.expired(records, days: accounts.settings.historyRetentionDays)
        for record in expired {
            context.delete(record)
        }
        // A justification is kept only while a record still holds it (TRD: deleted with history).
        let removed = Set(expired.map(\.id))
        let kept = records.filter { !removed.contains($0.id) }
        for role in (try? context.fetch(FetchDescriptor<EligibleRole>())) ?? [] where role.lastJustification != nil {
            if !kept.contains(where: { $0.eligibleRoleId == role.id && $0.justification == role.lastJustification }) {
                role.lastJustification = nil
            }
        }
        pruneDurations()
    }
}
