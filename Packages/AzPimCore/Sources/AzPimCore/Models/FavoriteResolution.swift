import Foundation

/// Maps favorite items to this device's eligible roles: by local id first, else by portable key (`FavoriteItem.roleKey`),
/// so a favorite made on another device, or under another sign-in of the same user, finds its roles here.
public enum FavoriteResolution {
    /// The role `item` stands for among `roles`: the one with its local id, else one whose portable key matches (the
    /// lowest id when several do: an Azure CLI and a Microsoft sign-in of the same user). Nil: not on this device.
    public static func role(for item: FavoriteItem, among roles: [EligibleRole]) -> EligibleRole? {
        if let local = roles.first(where: { $0.id == item.eligibleRoleId }) { return local }
        guard let key = item.roleKey else { return nil }
        return roles.filter { $0.roleKey == key }.min { $0.id < $1.id }
    }

    /// Brings the items in line with `roles`: an item found by local id gets its portable key and display fallbacks
    /// (items written before 2.1); an item found by key is rewritten to the local id of `inUse(match)` (the role of
    /// the account in use, after supersession). Items found nowhere are kept as they are. A rewrite that would repeat
    /// an id already in the favorite is skipped (the item stays unresolved by id). Not an edit: `modifiedAt` is left
    /// alone. Returns true when an item changed.
    @discardableResult
    public static func reconcile(_ favorites: [Favorite], roles: [EligibleRole],
                                 inUse: (EligibleRole) -> EligibleRole = { $0 }) -> Bool {
        let byId = Dictionary(roles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var byKey: [String: EligibleRole] = [:]
        for role in roles.sorted(by: { $0.id < $1.id }) {
            if let key = role.roleKey, byKey[key] == nil { byKey[key] = role }
        }
        var changed = false
        for favorite in favorites {
            var items = favorite.items
            for index in items.indices {
                let item = items[index]
                if let local = byId[item.eligibleRoleId] {
                    items[index].describe(local)
                } else if let key = item.roleKey, let match = byKey[key] {
                    let role = inUse(match)
                    guard !items.contains(where: { $0.eligibleRoleId == role.id }) else { continue }
                    items[index].describe(role)
                }
            }
            if items != favorite.items {
                favorite.items = items
                changed = true
            }
        }
        return changed
    }
}
