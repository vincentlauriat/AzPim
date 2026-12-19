import AzPimCore
import Foundation
import SwiftData

/// « Deactivate activation group »: ends, in one action, the activations of an activation group's roles that are active
/// now. Only the timed (PIM) activations of the accounts in use (as `activeActivations`): permanent assignments and roles
/// not active are left alone. Same rules as a row's Deactivate: Azure refuses within 5 minutes of activation (such a role
/// is listed as skipped, nothing is sent for it), a row with a request in flight is listed as in progress and not sent,
/// nothing is sent offline. The question lists a selection; the run sends exactly that selection's deactivatable roles.
extension RoleStore {
    /// Azure refuses deactivation within 5 minutes of activation (BackendSchema › business rules).
    nonisolated static let minimumActiveTime: TimeInterval = 300

    /// An activation as the question showed it: value copies, so a refresh deleting the row does not lose it.
    struct DeactivationTarget: Hashable {
        let rowId: String
        let roleId: String
        let name: String
        let scope: String
        let account: String
    }

    /// The activations of a group's roles: those a deactivation may end, those activated too recently, and those with
    /// another request in flight (an extension, a deactivation).
    struct FavoriteDeactivation: Hashable {
        var deactivatable: [DeactivationTarget] = []
        var tooRecent: [DeactivationTarget] = []
        var inProgress: [DeactivationTarget] = []

        /// No role of the group is active: the action is disabled.
        var isEmpty: Bool { deactivatable.isEmpty && tooRecent.isEmpty && inProgress.isEmpty }
    }

    /// The selection of each group, from one read of the accounts, the activations and the roles (views ask on every
    /// render). `now`: the store clock in views.
    func favoriteDeactivations(_ favorites: [Favorite], now: Date = .now) -> [UUID: FavoriteDeactivation] {
        let accounts = (try? context.fetch(FetchDescriptor<Account>())) ?? []
        let supersession = supersession(accounts)
        let assignments = ((try? context.fetch(FetchDescriptor<ActiveAssignment>(sortBy: [SortDescriptor(\.endAt)]))) ?? [])
            .filter { assignment in
                assignment.assignmentType == .activated && assignment.isLive()
                    && assignment.account.map { !supersession.hides($0.id, assignment.source) } == true
            }
        let roles = (try? context.fetch(FetchDescriptor<EligibleRole>())) ?? []
        let byId = Dictionary(roles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // As `resolvedRole`: a role of a superseded Azure CLI account stands for the Microsoft sign-in's.
        func resolved(_ role: EligibleRole) -> String? {
            guard let account = role.account else { return nil }
            guard supersession.hides(account.id, role.source) else { return role.id }
            return byId[supersession.resolve(eligibleRoleId: role.id, source: role.source)]?.id
        }
        var result: [UUID: FavoriteDeactivation] = [:]
        for favorite in favorites {
            // As `favoriteRole(for:)`: by local id, else by portable key.
            let roleIds = Set(favorite.items.compactMap { item in
                byId[item.eligibleRoleId].flatMap(resolved)
                    ?? (item.roleKey == nil ? nil : FavoriteResolution.role(for: item, among: roles).flatMap(resolved))
            })
            var selection = FavoriteDeactivation()
            for assignment in assignments {
                guard let roleId = assignment.eligibleRole?.id, roleIds.contains(roleId) else { continue }
                let target = DeactivationTarget(rowId: assignment.id, roleId: roleId, name: assignment.displayRoleName,
                                                scope: assignment.displayScopeName, account: Self.accountLine(assignment.account))
                if isBusy(assignment) {
                    selection.inProgress.append(target)
                } else if now.timeIntervalSince(assignment.startAt) < Self.minimumActiveTime {
                    selection.tooRecent.append(target)
                } else {
                    selection.deactivatable.append(target)
                }
            }
            result[favorite.id] = selection
        }
        return result
    }

    func favoriteDeactivation(_ favorite: Favorite, now: Date = .now) -> FavoriteDeactivation {
        favoriteDeactivations([favorite], now: now)[favorite.id] ?? FavoriteDeactivation()
    }

    /// The question asked before deactivating, and the list it shows (role, scope and account; then the roles skipped
    /// because they were activated less than 5 minutes ago, and those with another request in progress).
    static func favoriteDeactivationTitle(_ favorite: Favorite) -> String {
        String(localized: "Deactivate the roles of “\(favorite.name)”?")
    }

    static func favoriteDeactivationMessage(_ selection: FavoriteDeactivation) -> String {
        var lines = selection.deactivatable.map { "• \($0.name) — \($0.scope)\n   \($0.account)" }
        if !selection.tooRecent.isEmpty {
            lines.append(String(localized: "Skipped: deactivation is possible 5 minutes after activation."))
            lines += selection.tooRecent.map { "• \($0.name) — \($0.scope)" }
        }
        if !selection.inProgress.isEmpty {
            lines.append(String(localized: "In progress:"))
            lines += selection.inProgress.map { "• \($0.name) — \($0.scope)" }
        }
        return lines.joined(separator: "\n")
    }

    /// Deactivates the confirmed selection's deactivatable roles one after the other, then refreshes once; its skipped
    /// and in-progress roles are reported, never sent. Returns the summary (« 2 of 3 deactivated — Owner: … »), also the
    /// group's toast.
    @discardableResult
    func deactivateFavorite(_ favorite: Favorite, confirmed selection: FavoriteDeactivation) async -> String {
        // Value copies: the model may be deleted while requests are in flight.
        let favoriteId = favorite.id, favoriteName = favorite.name
        if isOffline {
            favoriteToast = (favoriteId, ActivationBlock.offline.message)
            return ActivationBlock.offline.message
        }
        guard runningFavorites.insert(favoriteId).inserted else {
            return String(localized: "\(favoriteName) is already running.")
        }
        defer { runningFavorites.remove(favoriteId) }
        guard !selection.isEmpty else {
            let text = String(localized: "No role of this activation group is active.")
            favoriteToast = (favoriteId, text)
            return text
        }
        var results: [IntentSummary.Deactivation] = []
        var sent = false
        for target in selection.deactivatable {
            // Read again by id: a refresh may have deleted the row since the question, or another request started.
            let rowId = target.rowId
            guard let assignment = liveAssignment(id: rowId) else {
                results.append(.init(name: target.name, error: String(localized: "no longer active")))
                continue
            }
            guard !isBusy(assignment) else {
                results.append(.init(name: target.name, error: String(localized: "in progress")))
                continue
            }
            sent = true
            let done = await deactivate(assignment, refreshAfter: false) == .done
            results.append(.init(name: target.name, error: done ? nil : rowErrors[rowId] ?? String(localized: "failed")))
        }
        results += selection.tooRecent.map {
            .init(name: $0.name, error: String(localized: "Can't deactivate within 5 minutes of activation"))
        }
        results += selection.inProgress.map { .init(name: $0.name, error: String(localized: "in progress")) }
        if sent { await refresh() }
        let text = IntentSummary.deactivated(results)
        favoriteToast = (favoriteId, text)
        return text
    }

    /// The activation row with this id, if it is still there and live (a refresh may delete it while requests run).
    func liveAssignment(id: String) -> ActiveAssignment? {
        var descriptor = FetchDescriptor<ActiveAssignment>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor).first).flatMap { $0.isLive() ? $0 : nil }
    }

    /// « Deactivate activation group » (Shortcuts): the same list as the apps' question, confirmed first, then exactly
    /// that selection. Not gated by the link setting, as « Deactivate all »: it only removes access. Nothing to
    /// deactivate: says so, asks nothing.
    func intentDeactivateFavorite(id: UUID, confirm: (String) async throws -> Bool) async throws -> String {
        try await intentReady()
        let favorites = (try? context.fetch(FetchDescriptor<Favorite>())) ?? []
        guard let favorite = favorites.first(where: { $0.id == id }) else {
            throw IntentFailure(message: String(localized: "This activation group no longer exists."))
        }
        if isOffline { throw IntentFailure(message: ActivationBlock.offline.message) }
        if runningFavorites.contains(favorite.id) {
            throw IntentFailure(message: String(localized: "\(favorite.name) is already running."))
        }
        let selection = favoriteDeactivation(favorite)
        guard !selection.isEmpty else { return String(localized: "No role of this activation group is active.") }
        // Only roles too recent or in progress: nothing would be sent, the summary says why.
        guard !selection.deactivatable.isEmpty else { return await deactivateFavorite(favorite, confirmed: selection) }
        let text = Self.favoriteDeactivationTitle(favorite) + "\n" + Self.favoriteDeactivationMessage(selection)
        guard try await confirm(text) else { throw Self.intentCancelled }
        return await deactivateFavorite(favorite, confirmed: selection)
    }
}
