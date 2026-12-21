import Foundation
import SwiftData

// Entities of BackendSchema.md. Enums are stored as raw strings (stable on disk, usable in #Predicate)
// and exposed through typed computed properties.

@Model
public final class Account {
    @Attribute(.unique) public var id: UUID
    public var modeRaw: String
    public var upn: String
    public var objectId: String
    public var tenantId: String
    public var tenantName: String?
    public var msalHomeAccountId: String?
    /// Client id used at sign-in: removal must purge the token cache of that same app (MSAL only).
    public var msalClientId: String?
    public var directoryAccessRaw: String
    public var sortOrder: Int
    public var lastRefreshAt: Date?

    @Relationship(deleteRule: .cascade, inverse: \EligibleRole.account) public var eligibleRoles: [EligibleRole] = []
    @Relationship(deleteRule: .cascade, inverse: \ActiveAssignment.account) public var activeAssignments: [ActiveAssignment] = []
    @Relationship(deleteRule: .cascade, inverse: \ActivationRecord.account) public var records: [ActivationRecord] = []

    public init(mode: SignInMode, upn: String, objectId: String, tenantId: String, tenantName: String? = nil,
                msalHomeAccountId: String? = nil, msalClientId: String? = nil, sortOrder: Int = 0) {
        self.id = UUID()
        self.modeRaw = mode.rawValue
        self.upn = upn
        self.objectId = objectId
        self.tenantId = tenantId
        self.tenantName = tenantName
        self.msalHomeAccountId = msalHomeAccountId
        self.msalClientId = msalClientId
        self.directoryAccessRaw = (mode == .azureCLI ? DirectoryAccess.notApplicable : .notRequested).rawValue
        self.sortOrder = sortOrder
    }

    public var mode: SignInMode { SignInMode(rawValue: modeRaw) ?? .azureCLI }
    public var directoryAccess: DirectoryAccess {
        get { DirectoryAccess(rawValue: directoryAccessRaw) ?? .notApplicable }
        set { directoryAccessRaw = newValue.rawValue }
    }
    /// Unique key (BackendSchema index: tenantId + objectId + mode).
    public var identityKey: String { "\(tenantId.lowercased())|\(objectId.lowercased())|\(modeRaw)" }
}

@Model
public final class EligibleRole {
    /// Local id: `<account id>|<remote schedule id>` (the same role can appear under a CLI and an MSAL account).
    @Attribute(.unique) public var id: String
    /// Remote eligibility schedule id (ARM `roleEligibilityScheduleId`, Graph schedule id).
    public var remoteId: String = ""
    public var account: Account?
    public var sourceRaw: String
    public var roleDefinitionId: String
    public var roleName: String
    public var scope: String
    public var scopeName: String
    public var scopeType: String
    public var memberTypeRaw: String
    public var maxDuration: String?
    public var requiresJustification: Bool
    public var requiresTicket: Bool
    public var requiresMFA: Bool
    public var requiresApproval: Bool
    public var policyFetchedAt: Date?
    public var lastJustification: String?
    public var fetchedAt: Date

    public init(id: String, account: Account, source: RoleSource, roleDefinitionId: String, roleName: String,
                scope: String, scopeName: String, scopeType: String, memberType: MemberType = .direct) {
        self.id = "\(account.id.uuidString)|\(id)"
        self.remoteId = id
        self.account = account
        self.sourceRaw = source.rawValue
        self.roleDefinitionId = roleDefinitionId
        self.roleName = roleName
        self.scope = scope
        self.scopeName = scopeName
        self.scopeType = scopeType
        self.memberTypeRaw = memberType.rawValue
        self.requiresJustification = true
        self.requiresTicket = false
        self.requiresMFA = false
        self.requiresApproval = false
        self.fetchedAt = .now
    }

    public var source: RoleSource { RoleSource(rawValue: sourceRaw) ?? .azureResource }
    public var memberType: MemberType { MemberType(rawValue: memberTypeRaw) ?? .direct }

    /// Portable key of this eligibility (`FavoriteItem.roleKey`); nil without an account, or when its tenant or user id
    /// is unknown (the key would match another user's role).
    public var roleKey: String? {
        guard let account, !account.tenantId.isEmpty, !account.objectId.isEmpty else { return nil }
        return FavoriteItem.roleKey(tenantId: account.tenantId, objectId: account.objectId, matchKey: remote.matchKey)
    }

    public var remote: RemoteEligibility {
        RemoteEligibility(id: remoteId, source: source, roleDefinitionId: roleDefinitionId, roleName: roleName, scope: scope,
                          scopeName: scopeName, scopeType: scopeType, memberType: memberType)
    }

    public var policy: RolePolicy {
        get {
            RolePolicy(maxDuration: maxDuration, requiresJustification: requiresJustification, requiresTicket: requiresTicket,
                       requiresMFA: requiresMFA, requiresApproval: requiresApproval)
        }
        set {
            maxDuration = newValue.maxDuration
            requiresJustification = newValue.requiresJustification
            requiresTicket = newValue.requiresTicket
            requiresMFA = newValue.requiresMFA
            requiresApproval = newValue.requiresApproval
            policyFetchedAt = .now
        }
    }
}

@Model
public final class ActiveAssignment {
    @Attribute(.unique) public var id: String
    public var account: Account?
    public var eligibleRole: EligibleRole?
    public var sourceRaw: String
    public var roleName: String
    public var scope: String
    public var scopeName: String
    public var assignmentTypeRaw: String
    public var startAt: Date
    public var endAt: Date?
    public var notifiedAt: Date?
    public var fetchedAt: Date

    public init(id: String, account: Account, source: RoleSource, roleName: String, scope: String, scopeName: String,
                assignmentType: AssignmentType, startAt: Date, endAt: Date?, eligibleRole: EligibleRole? = nil) {
        self.id = Self.localId(accountId: account.id, remoteId: id)
        self.account = account
        self.eligibleRole = eligibleRole
        self.sourceRaw = source.rawValue
        self.roleName = roleName
        self.scope = scope
        self.scopeName = scopeName
        self.assignmentTypeRaw = assignmentType.rawValue
        self.startAt = startAt
        self.endAt = endAt
        self.fetchedAt = .now
    }

    public var source: RoleSource { RoleSource(rawValue: sourceRaw) ?? .azureResource }
    public var assignmentType: AssignmentType { AssignmentType(rawValue: assignmentTypeRaw) ?? .assigned }

    /// Local id of a remote instance: the same instance under two accounts must not collide.
    public static func localId(accountId: UUID, remoteId: String) -> String { "\(accountId.uuidString)|\(remoteId)" }

    /// False once the end date has passed: the cached row may outlive the activation until the next refresh,
    /// and longer while its source keeps failing.
    public func isLive(at now: Date = .now) -> Bool { endAt.map { $0 > now } ?? true }
}

/// One role inside a Favorite (embedded value, soft reference to EligibleRole.id). Stored as a JSON blob in
/// `Favorite.items`: every field added after 1.0 is Optional, so the items of older stores still decode.
public struct FavoriteItem: Codable, Hashable, Sendable {
    /// Local `EligibleRole.id`: it embeds this device's `Account.id`, so it means nothing on another device.
    public var eligibleRoleId: String
    public var duration: String
    public var justification: String?
    /// Portable reference to the role (`FavoriteItem.roleKey(tenantId:objectId:matchKey:)`), the same on every device
    /// signed in as that user. Nil in items written before 2.1 until their role is seen again (`FavoriteResolution`).
    public var roleKey: String?
    /// Display fallbacks, from the role when the item was last resolved: they show an item whose role is not on this
    /// device (account not signed in here) and travel with it when the favorite syncs.
    public var roleName: String?
    public var scopeName: String?
    /// `RoleSource` raw value.
    public var source: String?

    public init(eligibleRoleId: String, duration: String = "PT8H", justification: String? = nil) {
        self.eligibleRoleId = eligibleRoleId
        self.duration = duration
        self.justification = justification
    }

    /// An item for this role, its portable key and display fallbacks filled.
    public init(role: EligibleRole, duration: String = "PT8H", justification: String? = nil) {
        self.init(eligibleRoleId: role.id, duration: duration, justification: justification)
        describe(role)
    }

    /// `tenantId|objectId|matchKey`, lowercased. The sign-in mode is left out: an Azure CLI and a Microsoft sign-in
    /// of the same user hold the same eligibilities.
    public static func roleKey(tenantId: String, objectId: String, matchKey: String) -> String {
        "\(tenantId)|\(objectId)|\(matchKey)".lowercased()
    }

    /// Points the item at `role`: local id, portable key and display fallbacks. Duration and justification are kept.
    public mutating func describe(_ role: EligibleRole) {
        eligibleRoleId = role.id
        roleKey = role.roleKey ?? roleKey
        roleName = role.roleName
        scopeName = role.scopeName
        source = role.sourceRaw
    }
}

@Model
public final class Favorite {
    @Attribute(.unique) public var id: UUID
    @Attribute(.unique) public var name: String
    public var sortOrder: Int
    public var items: [FavoriteItem]
    /// Last local edit (name, order, items), for last-writer-wins when favorites sync. Favorites from before 2.1 get
    /// the epoch at migration: never edited since. Not bumped by `FavoriteResolution` (a rewrite, not an edit); nudged
    /// by 1 ms when a refresh found names its iCloud copy lacks (`nudge`, `FavoriteSyncEngine.pushRenamed`).
    public var modifiedAt: Date = Date(timeIntervalSince1970: 0)

    public init(name: String, items: [FavoriteItem], sortOrder: Int = 0) {
        self.id = UUID()
        self.name = name
        self.items = items
        self.sortOrder = sortOrder
        self.modifiedAt = .now
    }

    /// Names refreshed from Azure, to be synced: 1 ms after the last edit, not now. A real edit made meanwhile on
    /// another device (its wall clock) still wins; two devices nudging the same edit tie, and the push skips the tie.
    public func nudge() {
        modifiedAt = FavoriteRecord.date(FavoriteRecord.milliseconds(modifiedAt) + 1)
    }
}

extension Favorite {
    /// Display order everywhere: `sortOrder`, then name. Synced favorites can share an order (each device numbers its
    /// own); `name` is unique, so the order is total and the same on every device.
    public static var displayOrder: [SortDescriptor<Favorite>] { [SortDescriptor(\.sortOrder), SortDescriptor(\.name)] }
}

@Model
public final class ActivationRecord {
    @Attribute(.unique) public var id: UUID
    public var account: Account?
    public var eligibleRoleId: String
    public var roleName: String
    public var scopeName: String
    public var sourceRaw: String
    public var actionRaw: String
    public var requestedDuration: String?
    public var justification: String?
    public var ticketNumber: String?
    public var remoteRequestId: String?
    public var statusRaw: String
    public var errorMessage: String?
    public var panelOpenedAt: Date?
    public var sentAt: Date
    public var completedAt: Date?
    public var viaFavorite: String?

    public init(account: Account, eligibleRoleId: String, roleName: String, scopeName: String, source: RoleSource,
                action: ActivationAction, requestedDuration: String? = nil, justification: String? = nil,
                ticketNumber: String? = nil, panelOpenedAt: Date? = nil, viaFavorite: String? = nil) {
        self.id = UUID()
        self.account = account
        self.eligibleRoleId = eligibleRoleId
        self.roleName = roleName
        self.scopeName = scopeName
        self.sourceRaw = source.rawValue
        self.actionRaw = action.rawValue
        self.requestedDuration = requestedDuration
        self.justification = justification
        self.ticketNumber = ticketNumber
        self.statusRaw = RequestStatus.sent.rawValue
        self.panelOpenedAt = panelOpenedAt
        self.sentAt = .now
        self.viaFavorite = viaFavorite
    }

    public var status: RequestStatus {
        get { RequestStatus(rawValue: statusRaw) ?? .sent }
        set { statusRaw = newValue.rawValue }
    }
    public var action: ActivationAction { ActivationAction(rawValue: actionRaw) ?? .activate }
    public var source: RoleSource { RoleSource(rawValue: sourceRaw) ?? .azureResource }
    /// Activation timing (PRD success metric): panel opened → provisioned.
    public var timeToActivation: TimeInterval? {
        guard let start = panelOpenedAt, let end = completedAt else { return nil }
        return end.timeIntervalSince(start)
    }
}

@Model
public final class AppSettings {
    public var refreshIntervalMinutes: Int
    public var notificationLeadMinutes: Int
    public var historyRetentionDays: Int
    public var menuBarStyleRaw: String
    public var azCLIPath: String?
    public var customClientId: String?
    public var launchAtLogin: Bool
    public var onboardingCompleted: Bool

    public init() {
        refreshIntervalMinutes = 5
        notificationLeadMinutes = 15
        historyRetentionDays = 90
        menuBarStyleRaw = MenuBarStyle.iconCountTime.rawValue
        launchAtLogin = true
        onboardingCompleted = false
    }

    public var menuBarStyle: MenuBarStyle {
        get { MenuBarStyle(rawValue: menuBarStyleRaw) ?? .iconCountTime }
        set { menuBarStyleRaw = newValue.rawValue }
    }
}
