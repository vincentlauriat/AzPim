import Foundation

extension Account {
    /// Short name in lists and filters: the organization, or the sign-in name when its name is not known or another of
    /// these accounts has the same.
    public func shortLabel(among accounts: [Account]) -> String {
        guard let tenantName, !accounts.contains(where: { $0.id != id && $0.tenantName == tenantName }) else { return upn }
        return tenantName
    }
}
