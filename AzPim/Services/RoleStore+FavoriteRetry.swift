import AzPimCore
import Foundation

/// The roles of an activation group's last run that Azure refused, and what the run was given.
struct FavoriteRetry {
    let favoriteId: UUID
    let roleIds: Set<String>
    let answers: FavoriteAnswers?
}

extension RoleStore {
    /// How many roles « Retry » would send for this group; 0 when there is none, or the group is running.
    func retryCount(_ favoriteId: UUID) -> Int {
        guard let retry = favoriteRetry, retry.favoriteId == favoriteId, !runningFavorites.contains(favoriteId) else { return 0 }
        return retry.roleIds.count
    }

    /// The items a run sends: all of them, or the roles it tries again.
    func favoriteTargets(_ items: [FavoriteItem], retrying: Set<String>?) -> [(FavoriteItem, EligibleRole?)] {
        let all = resolvedFavoriteItems(items)
        guard let retrying else { return all }
        return all.filter { _, role in role.map { retrying.contains($0.id) } == true }
    }

    /// Sends again only the roles the last run failed on, with the same answers. The ones that went through are not
    /// touched.
    @discardableResult
    func retryFailedRoles(of favorite: Favorite) async -> String? {
        guard retryCount(favorite.id) > 0, let retry = favoriteRetry else { return nil }
        return await runFavorite(favorite, answers: retry.answers, retrying: retry.roleIds).text
    }
}
