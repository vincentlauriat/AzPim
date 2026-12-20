import Foundation

/// The app's own UserDefaults keys (`@AppStorage`), in one place so the legacy copy cannot miss one.
public enum PreferenceKeys {
    public static let allowLinkActivation = "deepLinks.allowActivation"
    public static let panelShowActive = "panel.showActive"
    public static let panelShowPermanent = "panel.showPermanent"
    public static let panelShowFavorites = "panel.showFavorites"
    public static let panelShowEligible = "panel.showEligible"
    /// Permanent assignments group of the Active card, collapsed by default (a new key: `panel.showPermanent` was
    /// expanded by default and would keep the group open for whoever already had it stored).
    public static let panelShowPermanentGroup = "panel.showPermanentGroup"
    /// Eligible card groups, by role type.
    public static let panelShowEligibleEntra = "panel.showEligibleEntra"
    public static let panelShowEligibleAzure = "panel.showEligibleAzure"
    public static let panelShowEligibleGroups = "panel.showEligibleGroups"
    /// Last activation duration per eligible role: `[ActivationDuration.roleKey: ISO 8601 duration]`.
    public static let lastDurations = "activation.lastDurations"
    /// Ticket system per tenant: `[TicketRecall.tenantKey: system]`.
    public static let ticketSystems = "activation.ticketSystems"
    /// Last ticket number per eligible role: `[ActivationDuration.roleKey: ["number": String, "usedAt": Date]]`.
    public static let lastTickets = "activation.lastTickets"
    /// Global shortcut of the quick-activate palette (`GlobalShortcut.storageValue`, « none » when off; unset = ⌃⌥P).
    public static let quickActivateShortcut = "shortcut.quickActivate"
    /// Settings › Sync favorites with iCloud (unset = on). Not copied from AzurePim, which had no sync.
    public static let favoritesSync = "sync.favorites"
    /// Durations of the last refreshes (`LoadTimeLog`, JSON). Not copied from AzurePim either.
    public static let loadTimes = "diagnostics.loadTimes"

    public static let all: [String] = [allowLinkActivation, panelShowActive, panelShowPermanent,
                                       panelShowFavorites, panelShowEligible, panelShowPermanentGroup,
                                       panelShowEligibleEntra, panelShowEligibleAzure, panelShowEligibleGroups,
                                       lastDurations, ticketSystems, lastTickets, quickActivateShortcut]

    /// Defaults domain of the 0.9.x releases, shipped as AzurePim (non-sandboxed: ~/Library/Preferences/<domain>.plist).
    /// It is also AzurePim's bundle id.
    public static let legacyDomain = "fr.vincentlauriat.azurepim"

    /// Set once the AzurePim setup (preferences, login item) was carried over. Not a legacy key: never copied.
    public static let legacyAdopted = "legacy.adopted"

    /// The app's keys set in `old` and not yet set in `current`. Sparkle `SU*`, AppKit `NS*` window state and any
    /// other key stay behind.
    public static func legacyValues(from old: [String: Any], notIn current: [String: Any]) -> [String: Any] {
        old.filter { all.contains($0.key) && current[$0.key] == nil }
    }

    /// Copies the app's keys from the AzurePim domain into `domain`, never overwriting a value already set there.
    /// Reads persistent domains only (no global or registration domain). Returns the copied keys, sorted.
    @discardableResult
    public static func copyLegacy(from oldDomain: String = legacyDomain, into defaults: UserDefaults,
                                  domain: String) -> [String] {
        copyLegacy(old: defaults.persistentDomain(forName: oldDomain) ?? [:],
                   current: defaults.persistentDomain(forName: domain) ?? [:]) { defaults.set($1, forKey: $0) }
    }

    /// Same copy on plain dictionaries (tests use no real defaults domain): writes each missing app key through
    /// `write`. Returns the copied keys, sorted.
    @discardableResult
    public static func copyLegacy(old: [String: Any], current: [String: Any],
                                  write: (_ key: String, _ value: Any) -> Void) -> [String] {
        let values = legacyValues(from: old, notIn: current)
        values.forEach { write($0.key, $0.value) }
        return values.keys.sorted()
    }
}
