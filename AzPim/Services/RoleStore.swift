import AzPimCore
import Foundation
import SwiftData

/// Keeps the SwiftData cache in sync with Azure / Graph and runs activation requests (ImplementationPlan T3.3, T3.6, T3.7).
@MainActor
@Observable
final class RoleStore {
    let context: ModelContext
    let accounts: AccountService
    let notifications: NotificationScheduler
    private var autoRefresh: Task<Void, Never>?
    /// Bumped when the refresh loop is restarted (new interval): an older loop stops at its next wake-up.
    @ObservationIgnored private var autoRefreshGeneration = 0

    private(set) var isRefreshing = false
    private(set) var lastRefresh: Date?
    /// Errors of the last refresh, per account and source, as user messages.
    private(set) var refreshErrors: [UUID: [RoleSource: ErrorKind]] = [:]
    /// Last refresh that reached Microsoft (Offline state: "showing data from …").
    private(set) var lastOnline: Date?
    /// The network is unreachable: actions are disabled, cached data stays visible.
    var isOffline: Bool { refreshErrors.values.contains { $0.values.contains(.offline) } }
    /// Rows with a request in flight (local EligibleRole / ActiveAssignment id): a second request is refused.
    var inFlight: Set<String> = []
    /// Rows shown busy: a request in flight, or an extension (including its waits between attempts).
    var busy: Set<String> { inFlight.union(extending) }
    /// Last error per row (local EligibleRole / ActiveAssignment id).
    var rowErrors: [String: String] = [:]
    /// When the panel was last opened (Activation timing).
    var panelOpenedAt: Date?
    /// Clock for countdowns: ticks every 30 s, every second in the last 5 minutes before an expiry (TRD › Performance).
    private(set) var now = Date.now
    private var clock: Task<Void, Never>?
    /// End date of the last expired activation that already triggered a refresh.
    @ObservationIgnored private var refreshedForExpiry: Date?
    /// Policy reads of the refresh that failed (unknown policy, network): retried after an hour, not on every refresh.
    /// The Activation Sheet and Extend read the policy directly and are not affected.
    @ObservationIgnored private var policyFailedAt: [String: Date] = [:]
    /// Requests waiting for an approver, per account (History Window), and the last error fetching them.
    var pending: [UUID: [RemoteRequest]] = [:]
    var pendingErrors: [UUID: String] = [:]
    /// Favorites being run, and the last result toast per favorite.
    var runningFavorites: Set<UUID> = []
    var favoriteToast: (favoriteId: UUID, text: String)?
    /// Last result of an action the user started, shown inline whether or not it was also notified (`announce`).
    var lastResult: ActionResult?
    /// Last activation error per role, with whether it means "already active" (extend fallback).
    var lastActivationError: [String: (text: String, alreadyActive: Bool)] = [:]
    /// True while the History window is shown: pending requests are then listed on every refresh.
    var historyVisible = false
    /// Request ids (lowercased) the user is cancelling from the app: the poll leaves them alone, so the user's own
    /// cancel is never notified as a decision.
    @ObservationIgnored var cancellingRequests: Set<String> = []
    /// Eligible roles with an extension in flight (a second tap on another notification is refused). Their active
    /// row shows busy through `isBusy`.
    var extending: Set<String> = []
    private var refreshRequested = false
    /// The pending rerun was asked by the user, not by a timer (it may open a sign-in window).
    @ObservationIgnored private var userRefreshRequested = false
    /// Role to show in the Roles Window (notification tap, `azpim://role`); cleared once shown.
    var focusedRoleId: String?
    /// Account filter of the panel (nil = all accounts, T4.4).
    var accountFilter: UUID?
    /// Sources each account loaded without error in this launch: a Microsoft sign-in supersedes an Azure CLI account
    /// source by source, once it has loaded it (stored rows count too, see `Account.facts`).
    var loadedSources: [UUID: Set<RoleSource>] = [:]
    var favoriteSync: FavoriteSyncEngine?   // iCloud (`RoleStore+FavoriteSync`); nil: demo, snapshots, test host
    /// What each role does (`RoleStore+Descriptions`).
    var descriptions = RoleDescriptions()
    #if DEBUG
    /// Snapshot fixtures: never refreshed (no `az`, no Keychain).
    @ObservationIgnored var snapshotFrozen = false
    #endif
    // Seams (unit tests). The defaults are the production behaviour.
    /// Token provider of an account (Azure CLI or MSAL).
    @ObservationIgnored var tokenProvider: @MainActor (Account) throws -> any TokenProvider
    /// PIM sources built on an account's token closure (ARM, plus Entra roles and PIM groups with directory access).
    @ObservationIgnored var makeSources: @MainActor (Account, _ token: @escaping PIMService.TokenSource, _ directory: Bool)
        -> [any PIMSource] = { PIMService.sources(token: $1, directory: $2) }
    /// Waits: between Extend attempts, in the refresh loop and in the countdown clock.
    @ObservationIgnored var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// Last duration per role (`PreferenceKeys.lastDurations` in the user's preferences).
    @ObservationIgnored var durationMemory = DurationMemory.defaults(.standard)
    /// Ticket system per tenant and last ticket number per role (`PreferenceKeys.ticketSystems`, `.lastTickets`).
    @ObservationIgnored var ticketMemory = TicketMemory.defaults(.standard)
    /// Extensions started and not finished, to tell the user about one the app did not survive (`RoleStore+Deactivation`).
    @ObservationIgnored var extendJournal = ExtendJournal.defaults(.standard)
    /// Writes the local store (`persist`).
    @ObservationIgnored var saveContext: @MainActor (ModelContext) throws -> Void = { try $0.save() }
    /// The last write of the local store failed: history and remembered fields may be incomplete, whatever Azure answered.
    var storageFailed = false

    init(context: ModelContext, accounts: AccountService, notifications: NotificationScheduler) {
        self.context = context
        self.accounts = accounts
        self.notifications = notifications
        tokenProvider = { try accounts.provider(for: $0) }
    }

    // MARK: - Refresh

    /// Starts the refresh loop and the countdown clock (once, at launch).
    func start() {
        if autoRefresh == nil { startAutoRefresh() }
        loadDescriptions()
        guard clock == nil else { return }
        // Rows that expired before launch are handled by the launch refresh, not by a second one.
        refreshedForExpiry = expiredActivationEnd()
        clock = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.now = .now
                let next = self.refreshAfterExpiry()
                let interval: Double = next.map { $0.timeIntervalSinceNow <= 300 ? 1 : 30 } ?? 30
                try? await self.sleep(.seconds(interval))
            }
        }
    }

    func startAutoRefresh(after delay: TimeInterval = 0) {
        autoRefreshGeneration += 1
        let generation = autoRefreshGeneration
        // The replaced loop is not cancelled: a cancellation would abort its refresh mid-request.
        let sleep = self.sleep
        autoRefresh = Task { [weak self] in
            if delay > 0 { try? await sleep(.seconds(delay)) }
            while !Task.isCancelled, self?.autoRefreshGeneration == generation {
                // Background: a token that needs the user surfaces as a banner, never as a sign-in window.
                await TokenInteraction.$isBackground.withValue(true) { await self?.refresh() }
                let minutes = self?.accounts.settings.refreshIntervalMinutes ?? 5
                try? await sleep(.seconds(minutes * 60))
            }
        }
    }

    /// A refresh asked while one runs is not dropped: it runs once more right after (an action's result must show).
    /// The end of a pass (reminders) waits too, so it is inside the loop: a request made meanwhile gets its own pass.
    func refresh() async {
        #if DEBUG
        if snapshotFrozen { return }
        #endif
        guard !isRefreshing else {
            refreshRequested = true
            if !TokenInteraction.isBackground { userRefreshRequested = true }
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        var background = TokenInteraction.isBackground
        repeat {
            refreshRequested = false
            userRefreshRequested = false
            await refreshAccounts(background: background)
            await finishPass()
            // A rerun asked by the user (Sign in, ⌘R) may open a sign-in window even if this run started in the background.
            background = !userRefreshRequested
        } while refreshRequested
    }

    private func refreshAccounts(background: Bool) async {
        // A pass the user asked for (⌘R, Sign in, even queued behind a timer refresh) reads the Azure CLI again:
        // `az login` / `az logout` count now.
        if !background { await accounts.clearCLICache() }
        let all = (try? context.fetch(FetchDescriptor<Account>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
        forgetRemovedAccounts(keeping: Set(all.map(\.id)))
        await TokenInteraction.$isBackground.withValue(background) {
            for account in all {
                // An account may be removed while an earlier one loads.
                let list = all.filter(Self.isStored)
                guard Self.isStored(account) else { continue }
                // Decided per account: the Microsoft sign-in may have just loaded its sources in this pass.
                let supersession = self.supersession(list)
                if supersession.isRetired(account.id) {
                    self.retire(account, into: list.first { $0.id == supersession.replacedBy[account.id] },
                                supersession: supersession)
                } else {
                    await self.refresh(account)
                }
            }
        }
    }

    private func finishPass() async {
        if !isOffline { lastOnline = .now }
        lastRefresh = .now
        reconcileFavorites()
        purgeHistory()
        await notifications.reschedule(activations: activeActivations(), leadMinutes: accounts.settings.notificationLeadMinutes)
        persist()   // after reschedule: it records `notifiedAt`
        await reportInterruptedExtensions()
    }

    private func refresh(_ account: Account) async {
        // Accounts that never had directory access offered: one silent try per launch, no window (decision 5).
        if account.mode == .msal, account.directoryAccess == .notRequested {
            await accounts.trySilentDirectoryAccess(for: account)
            guard Self.isStored(account) else { return }
        }
        let service: PIMService
        do {
            service = PIMService(sources: try sources(for: account))
        } catch {
            refreshErrors[account.id] = [.azureResource: ErrorKind.classify(error)]
            return
        }
        let snapshot = await service.refresh()
        // Removed while its refresh was in flight: nothing to store.
        guard Self.isStored(account) else { return }
        var errors: [RoleSource: ErrorKind] = [:]
        for (source, error) in snapshot.errors {
            if case TokenError.consentRequired = error {
                account.directoryAccess = .consentRequired
            } else {
                errors[source] = ErrorKind.classify(error)
            }
        }
        refreshErrors[account.id] = errors
        loadedSources[account.id, default: []].formUnion(service.sources.map(\.source).filter { snapshot.errors[$0] == nil })
        apply(snapshot, to: account, failedSources: Set(snapshot.errors.keys))
        account.lastRefreshAt = snapshot.fetchedAt
        confirmSentRequests(of: account, failedSources: Set(snapshot.errors.keys))
        await refreshPolicies(of: account, service: service)
        guard Self.isStored(account) else { return }
        await refreshPending(of: account, service: service, failedSources: Set(snapshot.errors.keys))
    }

    /// Policies are cached 24 h (BackendSchema › EligibleRole.policyFetchedAt).
    private func refreshPolicies(of account: Account, service: PIMService) async {
        for role in account.eligibleRoles {
            if let fetched = role.policyFetchedAt, Date.now.timeIntervalSince(fetched) < 86_400 { continue }
            if let failed = policyFailedAt[role.id], Date.now.timeIntervalSince(failed) < 3600 { continue }
            guard let source = service.source(for: role.source) else { continue }
            let roleId = role.id
            let policy = try? await source.policy(for: role.remote)
            // The account (and its roles) may be removed while the policy is read.
            guard Self.isStored(account) else { return }
            guard Self.isStored(role) else { continue }
            if let policy { role.policy = policy }
            policyFailedAt[roleId] = policy == nil ? .now : nil
        }
    }

    // MARK: - Actions

    /// Sends an activation request; returns the outcome status, or nil on failure (error stored per row).
    /// `fromPanel` false for deep links and notification actions: no `panelOpenedAt`, so the record stays out of
    /// the time-to-activation median. `refreshAfter` false when the caller refreshes once after a batch.
    /// `discardIfAlreadyActive` true for an attempt the caller will retry when Azure still reports the role as
    /// active: that refusal is removed instead of staying in History as a failure. `remembersDuration` true only from
    /// the Activation Sheet: its duration becomes the role's default (never Shortcuts, quick paths or favorites).
    @discardableResult
    func activate(_ role: EligibleRole, input: ActivationInput, viaFavorite: String? = nil, fromPanel: Bool = true,
                  action: ActivationAction = .activate, refreshAfter: Bool = true,
                  discardIfAlreadyActive: Bool = false, remembersDuration: Bool = false) async -> RequestStatus? {
        guard Self.isStored(role), let account = role.account else { return nil }
        let roleId = role.id
        // One request per row: a second tap, a second sheet or a favorite during an Extend must not submit it twice.
        guard action == .extend || !extending.contains(role.id), inFlight.insert(role.id).inserted else {
            rowErrors[role.id] = ActivationBlock.inProgress.message
            lastActivationError[role.id] = nil
            return nil
        }
        defer { inFlight.remove(roleId) }
        rowErrors[role.id] = nil
        lastActivationError[role.id] = nil
        let record = ActivationRecord(account: account, eligibleRoleId: role.id, roleName: role.roleName,
                                      scopeName: role.scopeName, source: role.source, action: action,
                                      requestedDuration: input.duration, justification: input.justification,
                                      ticketNumber: input.ticketNumber, panelOpenedAt: fromPanel ? recentPanelOpen : nil,
                                      viaFavorite: viaFavorite)
        context.insert(record)
        do {
            guard let source = try PIMService(sources: sources(for: account)).source(for: role.source) else {
                throw TokenError.consentRequired
            }
            let outcome = try await send(input, for: role.remote, principalId: account.objectId, source: source)
            // The account was removed meanwhile: its role and history are gone, only Azure's answer is left.
            guard Self.isStored(record) else { return Self.isRefusal(outcome.status) ? nil : outcome.status }
            record.remoteRequestId = outcome.requestId
            // Azure answered but did not apply the request: a failure, shown on the row (the role can be activated again).
            if Self.isRefusal(outcome.status) { throw RequestRefused(status: outcome.status) }
            record.status = outcome.status
            rowErrors[roleId] = nil   // a refused duplicate meanwhile left its message
            if outcome.status == .provisioned { record.completedAt = .now }
            remember(input, for: role, duration: remembersDuration)
            persist()
            guard refreshAfter else { return outcome.status }
            await refresh()
            // That refresh may have confirmed the request, or read that it was refused (said on the row).
            let final = Self.isStored(record) ? record.status : outcome.status
            return Self.isRefusal(final) ? nil : final
        } catch {
            let alreadyActive = ExtendPlan.isAlreadyActive(error)
            lastActivationError[roleId] = (Self.message(for: error), alreadyActive)
            guard Self.isStored(record) else { return nil }
            if discardIfAlreadyActive && alreadyActive {
                context.delete(record)
            } else {
                record.status = (error as? RequestRefused)?.status ?? .failed
                record.errorMessage = Self.message(for: error)
                rowErrors[roleId] = record.errorMessage
            }
            persist()
            return nil
        }
    }
}

extension RoleStore {
    /// What an accepted request leaves for the next one.
    private func remember(_ input: ActivationInput, for role: EligibleRole, duration: Bool) {
        guard Self.isStored(role) else { return }
        // An empty justification (optional, quick activation) never replaces the one remembered for the sheet,
        // favorites and Extend.
        if !input.justification.isEmpty { role.lastJustification = input.justification }
        if duration { rememberDuration(input.duration, for: role) }   // the Activation Sheet only
        rememberTicket(input, for: role)   // the sheet and the grouped favorite sheet
    }
}

// MARK: - Expiry

extension RoleStore {
    /// Refreshes once when a cached activation has just expired, so the panel, the favorites and Extend
    /// stop relying on it (Azure is the source of truth). Returns the next expiry still to come (one fetch per tick).
    fileprivate func refreshAfterExpiry() -> Date? {
        let activated = ((try? context.fetch(FetchDescriptor<ActiveAssignment>())) ?? []).filter { $0.assignmentType == .activated }
        let now = Date.now
        let expired = activated.compactMap(\.endAt).filter { $0 <= now }.max()
        if let expired, expired != refreshedForExpiry {
            refreshedForExpiry = expired
            Task { await TokenInteraction.$isBackground.withValue(true) { await self.refresh() } }
        }
        return activated.compactMap(\.endAt).filter { $0 > now }.min()
    }

    fileprivate func expiredActivationEnd() -> Date? {
        let all = (try? context.fetch(FetchDescriptor<ActiveAssignment>())) ?? []
        return all.filter { $0.assignmentType == .activated }.compactMap(\.endAt).filter { $0 <= .now }.max()
    }
}

// MARK: - Cache

extension RoleStore {
    /// Per-account state of accounts removed since (an old Offline entry would keep actions disabled).
    func forgetRemovedAccounts(keeping ids: Set<UUID>) {
        for id in refreshErrors.keys where !ids.contains(id) { refreshErrors[id] = nil }
        for id in pending.keys where !ids.contains(id) { pending[id] = nil }
        for id in pendingErrors.keys where !ids.contains(id) { pendingErrors[id] = nil }
        for id in loadedSources.keys where !ids.contains(id) { loadedSources[id] = nil }
        if let filter = accountFilter, !ids.contains(filter) { accountFilter = nil }
        forgetDescriptions(ofAccountsOtherThan: ids)
    }

    /// A superseded account is not refreshed: its cached assignments go (they would count, notify and show twice) and
    /// its errors and pending requests are forgotten (a stale Offline would disable every action). Its eligible roles
    /// stay, hidden, so favorites made on it resolve and the account works again at once if the MSAL one is removed.
    /// Requests still waiting move to the superseding account (same identity, same request id) so they keep being polled.
    fileprivate func retire(_ account: Account, into replacement: Account?, supersession: Supersession) {
        refreshErrors[account.id] = nil
        pending[account.id] = nil
        pendingErrors[account.id] = nil
        loadedSources[account.id] = nil
        if accountFilter == account.id { accountFilter = nil }
        for assignment in account.activeAssignments {
            context.delete(assignment)
        }
        guard let replacement else { return }
        for record in account.records where Self.needsPolling(record) {
            record.eligibleRoleId = supersession.resolve(eligibleRoleId: record.eligibleRoleId, source: record.source)
            record.account = replacement
        }
    }
}

#if DEBUG
extension RoleStore {
    /// Snapshots only: show `account` offline since `lastOnline`, or back online with nil.
    func snapshotOffline(_ account: Account, lastOnline date: Date?) {
        refreshErrors[account.id] = date == nil ? nil : [.azureResource: .offline]
        lastOnline = date
    }

    /// Snapshots only: a fixed last refresh time.
    func snapshotRefreshed(at date: Date) { lastRefresh = date }
}
#endif
