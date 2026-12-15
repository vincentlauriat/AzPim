import Foundation
import SwiftData

/// Frozen copy of the schema shipped in Mac 1.0 and iPhone 2.0 (stored properties and relationships only). Never edit:
/// SwiftData identifies a store on disk by these models' version hashes, and a version may not share its model classes
/// with another one (duplicate version checksums at container open). Changes go into the live models, the latest
/// version (`AzPimSchemaV2`).
public enum AzPimSchemaV1: VersionedSchema {
    // Computed, not stored: Schema.Version is not Sendable in the macOS 15 SDK (Swift 6.1 rejects a stored static).
    public static var versionIdentifier: Schema.Version { Schema.Version(1, 0, 0) }
    public static var models: [any PersistentModel.Type] {
        [Account.self, EligibleRole.self, ActiveAssignment.self, Favorite.self, ActivationRecord.self, AppSettings.self]
    }

    @Model
    public final class Account {
        @Attribute(.unique) public var id: UUID
        public var modeRaw: String
        public var upn: String
        public var objectId: String
        public var tenantId: String
        public var tenantName: String?
        public var msalHomeAccountId: String?
        public var msalClientId: String?
        public var directoryAccessRaw: String
        public var sortOrder: Int
        public var lastRefreshAt: Date?

        @Relationship(deleteRule: .cascade, inverse: \EligibleRole.account) public var eligibleRoles: [EligibleRole] = []
        @Relationship(deleteRule: .cascade, inverse: \ActiveAssignment.account)
        public var activeAssignments: [ActiveAssignment] = []
        @Relationship(deleteRule: .cascade, inverse: \ActivationRecord.account) public var records: [ActivationRecord] = []

        public init(id: UUID, modeRaw: String, upn: String, objectId: String, tenantId: String, directoryAccessRaw: String,
                    sortOrder: Int) {
            self.id = id
            self.modeRaw = modeRaw
            self.upn = upn
            self.objectId = objectId
            self.tenantId = tenantId
            self.directoryAccessRaw = directoryAccessRaw
            self.sortOrder = sortOrder
        }
    }

    @Model
    public final class EligibleRole {
        @Attribute(.unique) public var id: String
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

        public init(id: String, sourceRaw: String, roleDefinitionId: String, roleName: String, scope: String,
                    scopeName: String, scopeType: String, memberTypeRaw: String) {
            self.id = id
            self.sourceRaw = sourceRaw
            self.roleDefinitionId = roleDefinitionId
            self.roleName = roleName
            self.scope = scope
            self.scopeName = scopeName
            self.scopeType = scopeType
            self.memberTypeRaw = memberTypeRaw
            self.requiresJustification = true
            self.requiresTicket = false
            self.requiresMFA = false
            self.requiresApproval = false
            self.fetchedAt = .now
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

        public init(id: String, sourceRaw: String, roleName: String, scope: String, scopeName: String,
                    assignmentTypeRaw: String, startAt: Date) {
            self.id = id
            self.sourceRaw = sourceRaw
            self.roleName = roleName
            self.scope = scope
            self.scopeName = scopeName
            self.assignmentTypeRaw = assignmentTypeRaw
            self.startAt = startAt
            self.fetchedAt = .now
        }
    }

    /// The 1.0 favorite item, stored as a JSON blob in `Favorite.items`.
    public struct FavoriteItem: Codable, Hashable, Sendable {
        public var eligibleRoleId: String
        public var duration: String
        public var justification: String?
    }

    @Model
    public final class Favorite {
        @Attribute(.unique) public var id: UUID
        @Attribute(.unique) public var name: String
        public var sortOrder: Int
        public var items: [FavoriteItem]

        public init(id: UUID, name: String, sortOrder: Int, items: [FavoriteItem]) {
            self.id = id
            self.name = name
            self.sortOrder = sortOrder
            self.items = items
        }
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

        public init(id: UUID, eligibleRoleId: String, roleName: String, scopeName: String, sourceRaw: String,
                    actionRaw: String, statusRaw: String, sentAt: Date) {
            self.id = id
            self.eligibleRoleId = eligibleRoleId
            self.roleName = roleName
            self.scopeName = scopeName
            self.sourceRaw = sourceRaw
            self.actionRaw = actionRaw
            self.statusRaw = statusRaw
            self.sentAt = sentAt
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
            menuBarStyleRaw = "iconCountTime"
            launchAtLogin = true
            onboardingCompleted = false
        }
    }
}
