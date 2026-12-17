import AzPimCore
import Foundation
import SwiftData

/// « Deactivate group »: ends, in one action, the activations of an activation group's roles that are active now.
/// Only the timed (PIM) activations of the accounts in use (`activeActivations`): permanent assignments and roles not
/// active are left alone. Same rules as a row's Deactivate: Azure refuses within 5 minutes of activation (such a role
/// is listed as skipped, nothing is sent for it), a row with a request in flight is left alone, nothing is sent offline.
extension RoleStore {
    /// Azure refuses deactivation within 5 minutes of activation (BackendSchema › business rules).
    nonisolated static let minimumActiveTime: TimeInterval = 300

    /// The activations of a group's roles: those a deactivation may end, and those activated too recently.
    struct FavoriteDeactivation {
        var deactivatable: [ActiveAssignment] = []
        var tooRecent: [ActiveAssignment] = []

        /// No role of the group is active: the action is disabled.
        var isEmpty: Bool { deactivatable.isEmpty && tooRecent.isEmpty }
        /// Eligible role ids of the activations listed (what a confirmation showed).
        var roleIds: Set<String> { Set((deactivatable + tooRecent).compactMap { $0.eligibleRole?.id }) }
    }

    /// The group's roles active now, as `deactivateFavorite` would treat them. `only`: eligible role ids a confirmation
    /// listed; any other activation is left out.
    func favoriteDeactivation(_ favorite: Favorite, only: Set<String>? = nil, now: Date = .now) -> FavoriteDeactivation {
        // Roles saved under an Azure CLI account now replaced by a Microsoft sign-in resolve to the latter's.
        let roleIds = Set(resolvedFavoriteItems(favorite.items).compactMap { $0.role?.id })
        var result = FavoriteDeactivation()
        for assignment in activeActivations() where !isBusy(assignment) {
            guard let roleId = assignment.eligibleRole?.id, roleIds.contains(roleId),
                  only.map({ $0.contains(roleId) }) != false else { continue }
            if now.timeIntervalSince(assignment.startAt) < Self.minimumActiveTime {
                result.tooRecent.append(assignment)
            } else {
                result.deactivatable.append(assignment)
            }
        }
        return result
    }

    /// The question asked before deactivating, and the list it shows (role, scope and account; then the roles skipped
    /// because they were activated less than 5 minutes ago).
    static func favoriteDeactivationTitle(_ favorite: Favorite) -> String {
        String(localized: "Deactivate the roles of “\(favorite.name)”?")
    }

    static func favoriteDeactivationMessage(_ selection: FavoriteDeactivation) -> String {
        var lines = selection.deactivatable.map {
            "• \($0.displayRoleName) — \($0.displayScopeName)\n   \(accountLine($0.account))"
        }
        if !selection.tooRecent.isEmpty {
            lines.append(String(localized: "Skipped: deactivation is possible 5 minutes after activation."))
            lines += selection.tooRecent.map { "• \($0.displayRoleName) — \($0.displayScopeName)" }
        }
        return lines.joined(separator: "\n")
    }

    /// Deactivates the group's active roles one after the other, then refreshes once. Returns the summary
    /// (« 2 of 3 deactivated — Owner: … »), also the group's toast. A role activated less than 5 minutes ago is not
    /// sent and counts as failed, with the reason. `only`: the eligible role ids the confirmation listed.
    @discardableResult
    func deactivateFavorite(_ favorite: Favorite, only: Set<String>? = nil) async -> String {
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
        let selection = favoriteDeactivation(favorite, only: only)
        guard !selection.isEmpty else {
            let text = String(localized: "No role of this activation group is active.")
            favoriteToast = (favoriteId, text)
            return text
        }
        var results: [IntentSummary.Deactivation] = []
        for assignment in selection.deactivatable {
            // Copies: a refresh may delete the row while its request runs.
            let name = assignment.displayRoleName, rowId = assignment.id
            let done = await deactivate(assignment, refreshAfter: false)
            results.append(.init(name: name, error: done ? nil : rowErrors[rowId] ?? String(localized: "failed")))
        }
        results += selection.tooRecent.map {
            .init(name: $0.displayRoleName, error: String(localized: "Can't deactivate within 5 minutes of activation"))
        }
        if !selection.deactivatable.isEmpty { await refresh() }
        let text = IntentSummary.deactivated(results)
        favoriteToast = (favoriteId, text)
        return text
    }

    /// « Deactivate activation group » (Shortcuts): the same list as the apps' question, confirmed first. Not gated by
    /// the link setting, as « Deactivate all »: it only removes access. Nothing to deactivate: says so, asks nothing.
    func intentDeactivateFavorite(id: UUID, confirm: (String) async throws -> Bool) async throws -> String {
        try await intentReady()
        let favorites = (try? context.fetch(FetchDescriptor<Favorite>())) ?? []
        guard let favorite = favorites.first(where: { $0.id == id }) else {
            throw IntentFailure(message: String(localized: "This activation group no longer exists."))
        }
        if isOffline { throw IntentFailure(message: ActivationBlock.offline.message) }
        let selection = favoriteDeactivation(favorite)
        guard !selection.isEmpty else { return String(localized: "No role of this activation group is active.") }
        // Only roles too recent to deactivate: nothing would be sent, the summary says why.
        guard !selection.deactivatable.isEmpty else { return await deactivateFavorite(favorite, only: selection.roleIds) }
        let text = Self.favoriteDeactivationTitle(favorite) + "\n" + Self.favoriteDeactivationMessage(selection)
        guard try await confirm(text) else { throw Self.intentCancelled }
        return await deactivateFavorite(favorite, only: selection.roleIds)
    }
}
