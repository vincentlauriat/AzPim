import AzPimCore
import Foundation
import SwiftData

/// One account per identity: what the store reads and acts on leaves out a superseded Azure CLI account.
extension RoleStore {
    /// Plans the active roles' reminders now: once notifications are allowed, they need not wait for the next refresh.
    func rescheduleReminders() async {
        await notifications.reschedule(activations: activeActivations(), leadMinutes: accounts.settings.notificationLeadMinutes)
        _ = persist()   // `notifiedAt`
    }

    /// Live activations of the accounts in use (never superseded rows): notifications, Extend, favorites.
    func activeActivations() -> [ActiveAssignment] {
        let all = (try? context.fetch(FetchDescriptor<ActiveAssignment>(sortBy: [SortDescriptor(\.endAt)]))) ?? []
        let supersession = supersession()
        return all.filter { assignment in
            assignment.assignmentType == .activated && assignment.isLive()
                && assignment.account.map { !supersession.hides($0.id, assignment.source) } == true
        }
    }

    /// Onboarding summary of an account just added (after its refresh): its eligible roles and live activations.
    func summary(of account: Account) -> (eligible: Int, active: Int) {
        let active = account.activeAssignments.filter { $0.assignmentType == .activated && $0.isLive() }
        return (account.eligibleRoles.count, active.count)
    }

    /// « Account added: 12 eligible roles, 3 active » (each count pluralized on its own).
    static func summaryText(eligible: Int, active: Int) -> String {
        let roles = String(localized: "\(eligible) eligible roles"), held = String(localized: "\(active) active")
        return String(localized: "Account added: \(roles), \(held)")
    }

    /// Azure CLI accounts replaced by a Microsoft sign-in of the same identity, source by source.
    func supersession(_ accounts: [Account]) -> Supersession {
        AccountSupersede.supersession(accounts.map { $0.facts(loaded: loadedSources[$0.id] ?? []) })
    }

    func supersession() -> Supersession {
        supersession((try? context.fetch(FetchDescriptor<Account>())) ?? [])
    }

    /// The eligible role an id stands for now: a role of a superseded Azure CLI account is the same eligibility under
    /// the Microsoft sign-in that replaced it (favorites, links, notifications). Nil when it no longer exists.
    func resolvedRole(id: String) -> EligibleRole? {
        guard let role = eligibleRole(id: id), let account = role.account else { return nil }
        let supersession = supersession()
        guard supersession.hides(account.id, role.source) else { return role }
        return eligibleRole(id: supersession.resolve(eligibleRoleId: id, source: role.source))
    }

    /// The role a favorite item activates (see `resolvedRole`): the confirmation and the run read the same one. By local
    /// id, else by portable key (`FavoriteResolution`): an item made on another device or under another sign-in.
    func favoriteRole(for item: FavoriteItem) -> EligibleRole? {
        if let role = resolvedRole(id: item.eligibleRoleId) { return role }
        guard item.roleKey != nil else { return nil }
        let roles = (try? context.fetch(FetchDescriptor<EligibleRole>())) ?? []
        return FavoriteResolution.role(for: item, among: roles).flatMap { resolvedRole(id: $0.id) }
    }

    /// Each item with the role it activates (nil: not on this device), every role listed once: two items can resolve to
    /// the same role (an item found only by key next to the local one, a superseded account's item). The first item
    /// wins (its duration and justification); the run, its confirmation and the grouped sheet read this list.
    func resolvedFavoriteItems(_ items: [FavoriteItem]) -> [(item: FavoriteItem, role: EligibleRole?)] {
        var seen = Set<String>()
        return items.compactMap { item in
            let role = favoriteRole(for: item)
            if let role, !seen.insert(role.id).inserted { return nil }
            return (item, role)
        }
    }

    /// After each refresh and each iCloud pull: favorite items get their portable key and display fallbacks, and items found only by key
    /// point at the local role of the account in use, so the views' id lookups find them. Items whose role is not on
    /// this device are kept. `namesReadSince` (after a refresh only): groups whose names differ from their iCloud copy are
    /// sent again (`FavoriteSyncEngine.pushRenamed`), so the other device shows them; only names of roles read from Azure
    /// since then count, never cached ones a failed source left behind.
    func reconcileFavorites(namesReadSince: Date? = nil) {
        let favorites = (try? context.fetch(FetchDescriptor<Favorite>())) ?? []
        guard !favorites.isEmpty else { return }
        let roles = (try? context.fetch(FetchDescriptor<EligibleRole>())) ?? []
        FavoriteResolution.reconcile(favorites, roles: roles) { resolvedRole(id: $0.id) ?? $0 }
        // Favorites written before 2.1 now carry their roles' portable keys: they can go to iCloud (review L1).
        if let namesReadSince {
            favoriteSync?.pushRenamed(readFresh: Set(roles.filter { $0.fetchedAt >= namesReadSince }.compactMap(\.roleKey)))
        } else {
            favoriteSync?.push()
        }
    }

    /// PIM sources of one account, acting only with a token of that account's own identity.
    func sources(for account: Account) throws -> [any PIMSource] {
        let provider = try tokenProvider(account)
        let tenantId = account.tenantId, objectId = account.objectId.lowercased(), upn = account.upn, mode = account.mode
        return makeSources(account, { resource, claims in
            let token = try await provider.token(for: resource, tenantId: tenantId, claims: claims)
            // `az` follows whoever last ran `az login`: never act for one account with another identity's token.
            // Fails closed: a token without readable `oid` and `tid` is refused too (security review, low 1).
            let jwt = JWTClaims(token: token.value)
            guard jwt?.objectId?.lowercased() == objectId, jwt?.tenantId?.lowercased() == tenantId.lowercased() else {
                throw mode == .azureCLI ? TokenError.cliNotSignedIn(command: "az login --tenant \(tenantId)  # as \(upn)")
                    : TokenError.failed(String(localized: "Microsoft returned a token for another identity than \(upn). Sign in again."))
            }
            return token
        }, account.directoryAccess == .enabled)
    }
}
