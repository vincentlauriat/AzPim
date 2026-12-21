import AzPimCore
import Foundation

/// Names the core writes as data when Azure gives none: « Directory » for the tenant-wide scope of an Entra role,
/// « Owner » / « Member » for a PIM group role. Translated when shown only: the store, the dedup keys, the search on
/// raw names and the CSV keep the English data.
enum DisplayName {
    static func role(_ name: String, source: RoleSource) -> String {
        guard source == .pimGroup else { return name }
        switch name {
        case "Owner": return String(localized: "Owner")
        case "Member": return String(localized: "Member")
        default: return name
        }
    }

    static func scope(_ name: String, source: RoleSource) -> String {
        source == .entraRole && name == "Directory" ? String(localized: "Directory") : name
    }
}

extension Date {
    /// `formatted(date:time:)` in the app's language (`AppLanguage`), with the user's region.
    func appFormatted(date: Date.FormatStyle.DateStyle, time: Date.FormatStyle.TimeStyle) -> String {
        formatted(Date.FormatStyle(date: date, time: time).locale(AppLanguage.locale))
    }
}

extension EligibleRole {
    var displayRoleName: String { DisplayName.role(roleName, source: source) }
    var displayScopeName: String { DisplayName.scope(scopeName, source: source) }
}

extension ActiveAssignment {
    var displayRoleName: String { DisplayName.role(roleName, source: source) }
    var displayScopeName: String { DisplayName.scope(scopeName, source: source) }
}

extension ActivationRecord {
    var displayRoleName: String { DisplayName.role(roleName, source: source) }
    var displayScopeName: String { DisplayName.scope(scopeName, source: source) }
}

extension RemoteRequest {
    var displayRoleName: String { DisplayName.role(roleName, source: source) }
    var displayScopeName: String { DisplayName.scope(scopeName, source: source) }
}

extension FavoriteItem {
    /// An item whose role is not on this device (its account is not signed in here, or the role is no longer eligible):
    /// the names stored with it, synced from the device that resolved it, else « No longer eligible » and its id (an item
    /// written before 2.1 whose role was never seen again).
    var unresolvedTitle: (name: String, scope: String) {
        let source = source.flatMap(RoleSource.init(rawValue:)) ?? .azureResource
        guard let roleName else { return (String(localized: "No longer eligible"), eligibleRoleId) }
        return (DisplayName.role(roleName, source: source), scopeName.map { DisplayName.scope($0, source: source) } ?? "")
    }

    /// Shown under an unresolved item that has stored names: they alone cannot tell which of the two it is.
    var unresolvedNote: String? {
        guard roleName != nil else { return nil }
        return String(localized: "Not available on this device: sign in with its account here, or the role is no longer eligible.")
    }
}
