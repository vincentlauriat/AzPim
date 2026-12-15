import Foundation
import SQLite3
import SwiftData
import Testing
@testable import AzPimCore

/// Upgrade of a store written by the released schema (Mac 1.0, iPhone 2.0: `Fixtures/AzPim-v1.store`, written by the
/// code at tag v1.0, see `Fixtures/Generator`) to the current one. Always on a temporary copy, never the user's store.
@MainActor
struct SchemaMigrationTests {
    let root: URL
    let store: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "azpim-schema-\(UUID().uuidString)")
        store = root.appending(path: "AzPim/AzPim.store")
        try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fixture = try #require(Bundle.module.url(forResource: "AzPim-v1", withExtension: "store",
                                                     subdirectory: "Fixtures"))
        try FileManager.default.copyItem(at: fixture, to: store)
    }

    private static let accountId = "33333333-CCCC-4000-8000-000000000003"

    /// The store's SwiftData metadata (`Z_METADATA`): version identifiers and model hashes digest.
    private func metadata() throws -> [String: Any] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open_v2(store.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        try #require(sqlite3_prepare_v2(db, "SELECT Z_PLIST FROM Z_METADATA", -1, &statement, nil) == SQLITE_OK)
        try #require(sqlite3_step(statement) == SQLITE_ROW)
        let bytes = try #require(sqlite3_column_blob(statement, 0))
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    private func versions() throws -> [String] {
        try metadata()["NSStoreModelVersionIdentifiers"] as? [String] ?? []
    }

    private func digest() throws -> String? {
        try metadata()["NSStoreModelVersionHashesDigest"] as? String
    }

    /// The frozen V1 models hash exactly as the released ones: opening the fixture with V1 alone migrates nothing.
    /// Fails if someone edits `AzPimSchemaV1` (the stage could no longer recognize real 1.0 stores).
    @Test func frozenV1MatchesTheReleasedStore() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try versions() == ["1.0.0"])
        let before = try digest()
        do {
            let schema = Schema(versionedSchema: AzPimSchemaV1.self)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: store))
            let favorites = try container.mainContext.fetch(FetchDescriptor<AzPimSchemaV1.Favorite>())
            #expect(favorites.count == 2)
        }
        #expect(try digest() == before)
        #expect(try versions() == ["1.0.0"])
    }

    /// Every non-favorite row of the fixture, as the 1.0 code wrote it.
    private func expectReleasedRows(in context: ModelContext) throws {
        let readerId = "\(Self.accountId)|sched-reader", adminId = "\(Self.accountId)|sched-admin"
        let account = try #require(try context.fetch(FetchDescriptor<Account>()).first)
        #expect(try context.fetchCount(FetchDescriptor<Account>()) == 1)
        #expect(account.id.uuidString == Self.accountId)
        #expect(account.mode == .msal && account.upn == "ada@contoso.com" && account.tenantName == "Contoso")
        #expect(account.msalHomeAccountId == "home.1" && account.msalClientId == "client-1")
        #expect(account.directoryAccess == .notRequested)

        let roles = try context.fetch(FetchDescriptor<EligibleRole>(sortBy: [SortDescriptor(\.id)]))
        #expect(roles.map(\.id) == [adminId, readerId])
        let reader = try #require(roles.last)
        #expect(reader.remoteId == "sched-reader" && reader.account?.id == account.id)
        #expect(reader.maxDuration == "PT8H" && reader.lastJustification == "Deploy")
        #expect(reader.source == .azureResource && reader.scopeName == "Prod")
        #expect(roles.first?.source == .entraRole)

        let assignment = try #require(try context.fetch(FetchDescriptor<ActiveAssignment>()).first)
        #expect(assignment.id == "\(Self.accountId)|inst-1")
        #expect(assignment.eligibleRole?.id == readerId && assignment.account?.id == account.id)
        #expect(assignment.endAt == Date(timeIntervalSince1970: 1_800_003_600))

        let record = try #require(try context.fetch(FetchDescriptor<ActivationRecord>()).first)
        #expect(record.eligibleRoleId == readerId && record.status == .provisioned)
        #expect(record.viaFavorite == "Morning deploy" && record.requestedDuration == "PT4H")
        #expect(record.account?.id == account.id)

        let settings = try context.fetch(FetchDescriptor<AppSettings>())
        #expect(settings.count == 1)
        #expect(settings.first?.refreshIntervalMinutes == 7 && settings.first?.onboardingCompleted == true)
    }

    @Test func releasedStoreOpensWithEverythingKept() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let readerId = "\(Self.accountId)|sched-reader", adminId = "\(Self.accountId)|sched-admin"
        do {
            let container = try AzPimStore.makeContainer(url: store)
            let context = container.mainContext

            let favorites = try context.fetch(FetchDescriptor<Favorite>(sortBy: [SortDescriptor(\.sortOrder)]))
            #expect(favorites.map(\.name) == ["Morning deploy", "Empty"])
            #expect(favorites.map(\.sortOrder) == [0, 1])
            #expect(favorites.allSatisfy { $0.modifiedAt == Date(timeIntervalSince1970: 0) })
            let morning = try #require(favorites.first)
            #expect(morning.items == [FavoriteItem(eligibleRoleId: readerId, duration: "PT4H", justification: "Deploy"),
                                      FavoriteItem(eligibleRoleId: adminId, duration: "PT1H")])
            #expect(morning.items.allSatisfy { $0.roleKey == nil })
            #expect(favorites.last?.items.isEmpty == true)

            try expectReleasedRows(in: context)
            let roles = try context.fetch(FetchDescriptor<EligibleRole>(sortBy: [SortDescriptor(\.id)]))

            // Backfilled like the app does after a refresh, then an edit: both are saved in the new schema.
            #expect(FavoriteResolution.reconcile(favorites, roles: roles))
            morning.modifiedAt = Date(timeIntervalSince1970: 1_900_000_000)
            try context.save()
        }
        #expect(try versions() == ["2.0.0"])

        // Second launch: opens without another migration, the new fields kept.
        let reopened = try AzPimStore.makeContainer(url: store)
        let morning = try #require(try reopened.mainContext.fetch(FetchDescriptor<Favorite>(
            predicate: #Predicate { $0.name == "Morning deploy" })).first)
        #expect(morning.modifiedAt == Date(timeIntervalSince1970: 1_900_000_000))
        #expect(morning.items.map(\.eligibleRoleId) == [readerId, adminId])
        #expect(morning.items.first?.roleKey
            == "22222222-bbbb-4000-8000-000000000002|11111111-aaaa-4000-8000-000000000001|azureresource|"
            + "/providers/microsoft.authorization/roledefinitions/acdd72a7|/subscriptions/sub-1")
        #expect(morning.items.map(\.roleName) == ["Reader", "Global Administrator"])
        #expect(morning.items.first?.justification == "Deploy")
        #expect(try versions() == ["2.0.0"])
    }
}
