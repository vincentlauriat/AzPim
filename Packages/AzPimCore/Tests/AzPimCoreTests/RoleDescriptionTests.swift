import Foundation
import Testing
@testable import AzPimCore

/// Role explanations: Microsoft's payloads, the JSON cache, the curated table and the rules picking the text.
struct RoleDescriptionTests {
    // MARK: Parsing

    @Test func parsesGraphAndARMDescriptions() {
        #expect(RoleDescriptionParser.graph(["description": "  Can read everything.\n"]) == "Can read everything.")
        #expect(RoleDescriptionParser.graph(["description": "   "]) == nil)
        #expect(RoleDescriptionParser.graph(["displayName": "Global Reader"]) == nil)
        #expect(RoleDescriptionParser.arm(["properties": ["description": "View all resources."]]) == "View all resources.")
        #expect(RoleDescriptionParser.arm(["description": "top level is not ARM"]) == nil)
    }

    @Test func entraEligibilityCarriesTheExpandedDescription() async throws {
        let item: [String: Any] = ["id": "i1", "roleEligibilityScheduleId": "s1",
                                   "roleDefinitionId": "f2ef992c-3afb-46b9-b7cf-a126ee74c451", "directoryScopeId": "/",
                                   "roleDefinition": ["displayName": "Global Reader",
                                                      "description": "Can read everything that a Global Administrator can."]]
        let transport = FakeTransport([.init(status: 200, json: ["value": [item]])])
        let list = try await EntraRoleClient(client: client(transport)).eligibilities()
        #expect(list.first?.roleDescription == "Can read everything that a Global Administrator can.")
    }

    @Test func entraFetchSelectsTheDescription() async throws {
        let transport = FakeTransport([.init(status: 200, json: ["description": "Can manage product licenses."])])
        let text = try await EntraRoleClient(client: client(transport))
            .roleDescription(roleDefinitionId: "4d6ac14f-3453-41d0-bef9-a3e0c569773a", roleName: "License Administrator", scope: "/")
        #expect(text == "Can manage product licenses.")
        let url = try #require(transport.requests.first?.url?.absoluteString)
        #expect(url.hasPrefix("https://graph.microsoft.com/v1.0/roleManagement/directory/roleDefinitions/4d6ac14f-3453-41d0-bef9-a3e0c569773a"))
        #expect(url.contains("$select=description"))
    }

    @Test func groupFetchReadsTheGroup() async throws {
        let transport = FakeTransport([.init(status: 200, json: ["description": "SQL admins of production"])])
        let text = try await PIMGroupClient(client: client(transport))
            .roleDescription(roleDefinitionId: "member", roleName: "Member", scope: "g-123")
        #expect(text == "SQL admins of production")
        #expect(transport.requests.first?.url?.path() == "/v1.0/groups/g-123")
    }

    @Test func armFetchReadsTheDefinitionThenFallsBackToTheTenantRoot() async throws {
        let scoped = "/subscriptions/s1/providers/Microsoft.Authorization/roleDefinitions/acdd72a7-3385-48ef-bd42-f606fba81ae7"
        let transport = FakeTransport([
            .init(status: 403, json: ["error": ["code": "AuthorizationFailed", "message": "no"]]),
            .init(status: 200, json: ["properties": ["description": "View all resources."]])
        ])
        let text = try await ARMClient(client: client(transport))
            .roleDescription(roleDefinitionId: scoped, roleName: "Reader", scope: "/subscriptions/s1")
        #expect(text == "View all resources.")
        #expect(transport.requests.count == 2)
        #expect(transport.requests[0].url?.path() == scoped)
        #expect(transport.requests[0].url?.query()?.contains("api-version=2022-04-01") == true)
        #expect(transport.requests[1].url?.path() == readerDef)
    }

    @Test func demoSourceAnswersWithoutNetwork() async throws {
        let source = DemoPIMBackend(eligibilities: []).sources().first { $0.source == .azureResource }
        let text = try await source?.roleDescription(roleDefinitionId: "def-Reader", roleName: "Reader", scope: "/")
        #expect(text == "View all resources, but does not allow you to make any changes.")
    }

    // MARK: Cache

    @Test func cacheKeys() {
        let arm = "/subscriptions/S1/providers/Microsoft.Authorization/roleDefinitions/ACDD72A7-3385-48EF-BD42-F606FBA81AE7"
        #expect(RoleDescriptionCache.key(source: .azureResource, roleDefinitionId: arm, scope: "/subscriptions/S1")
                == "azureResource|acdd72a7-3385-48ef-bd42-f606fba81ae7")
        #expect(RoleDescriptionCache.key(source: .entraRole, roleDefinitionId: "62E90394-69F5-4237-9190-012177145E10", scope: "/")
                == "entraRole|62e90394-69f5-4237-9190-012177145e10")
        // A group's description is its own: keyed by the group, not by member / owner.
        #expect(RoleDescriptionCache.key(source: .pimGroup, roleDefinitionId: "member", scope: "G-1") == "pimGroup|g-1")
        #expect(RoleDescriptionCache.key(source: .entraRole, roleDefinitionId: nil, scope: "/") == nil)
    }

    @Test func cacheRoundTripAndExpiry() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "azpim-tests-\(UUID().uuidString)/RoleDescriptions.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let fetched = Date(timeIntervalSince1970: 1_800_000_000)
        var cache = RoleDescriptionCache()
        cache.record("View all resources.", for: "azureResource|reader", at: fetched)
        cache.record("  ", for: "pimGroup|g-1", at: fetched)
        cache.definitions["acc|p-1"] = "fe930be7-5e62-47db-91af-98c3a49a38b1"
        try cache.save(to: url)

        let loaded = RoleDescriptionCache.load(from: url)
        #expect(loaded == cache)
        #expect(loaded.text(for: "azureResource|reader") == "View all resources.")
        #expect(loaded.text(for: "pimGroup|g-1") == nil)
        #expect(!loaded.needsFetch("pimGroup|g-1", now: fetched + 86_400))   // known to have none
        #expect(!loaded.needsFetch("azureResource|reader", now: fetched + 29 * 86_400))
        #expect(loaded.needsFetch("azureResource|reader", now: fetched + 31 * 86_400))
        #expect(loaded.needsFetch("entraRole|unknown", now: fetched))
        #expect(RoleDescriptionCache.load(from: url.appending(path: "missing")) == RoleDescriptionCache())
    }

    // MARK: Curated table and rules

    @Test func curatedTableIsWellFormed() {
        let roles = BuiltInRoles.all
        #expect(roles.count >= 25)
        #expect(Set(roles.map { "\($0.source.rawValue)|\($0.id)" }).count == roles.count)
        for role in roles {
            #expect(UUID(uuidString: role.id) != nil, "\(role.name)")
            #expect(role.id == role.id.lowercased(), "\(role.name)")
            #expect(!role.french.isEmpty && role.french != role.english, "\(role.name)")
        }
    }

    @Test func findsByTemplateIdThenByNameWithoutId() {
        #expect(BuiltInRoles.find(source: .entraRole, roleDefinitionId: "62E90394-69F5-4237-9190-012177145E10",
                                  roleName: "whatever")?.name == "Global Administrator")
        #expect(BuiltInRoles.find(source: .azureResource, roleDefinitionId: "/subscriptions/s1" + readerDef,
                                  roleName: "Reader")?.name == "Reader")
        // A custom role reusing a built-in name keeps its own description.
        #expect(BuiltInRoles.find(source: .azureResource, roleDefinitionId: UUID().uuidString, roleName: "Reader") == nil)
        // Permanent assignments and the demo tenant carry no GUID.
        #expect(BuiltInRoles.find(source: .azureResource, roleDefinitionId: nil, roleName: "key vault secrets officer")?.id
                == "b86a8fe4-44ce-4948-aee5-eccb2c155cd7")
        #expect(BuiltInRoles.find(source: .entraRole, roleDefinitionId: "def-User Administrator",
                                  roleName: "User Administrator")?.id == "fe930be7-5e62-47db-91af-98c3a49a38b1")
        // Same name, other source.
        #expect(BuiltInRoles.find(source: .entraRole, roleDefinitionId: nil, roleName: "Security Reader")?.id
                == "5d6b6bb7-de71-4623-b4af-96380a352509")
        #expect(BuiltInRoles.find(source: .azureResource, roleDefinitionId: nil, roleName: "Security Reader")?.id
                == "39bc4728-0917-49c7-9d2c-d95423bc2eb4")
    }

    @Test func frenchPrefersCuratedThenMicrosoftEnglish() {
        let owner = RoleExplanation.resolve(source: .azureResource, roleDefinitionId: "8e3af657-a8ff-443c-a75c-2fe8c4bcb635",
                                            roleName: "Owner", microsoft: "Grants full access.", locale: french)
        #expect(owner?.origin == .curated)
        #expect(owner?.text.hasPrefix("Accès complet") == true)

        let custom = RoleExplanation.resolve(source: .azureResource, roleDefinitionId: UUID().uuidString,
                                             roleName: "App Deployer", microsoft: "Deploys the app.", locale: french)
        #expect(custom == RoleExplanation(text: "Deploys the app.", origin: .microsoftEnglish))
        #expect(RoleExplanation.resolve(source: .azureResource, roleDefinitionId: UUID().uuidString,
                                        roleName: "App Deployer", microsoft: nil, locale: french) == nil)
    }

    @Test func englishPrefersMicrosoftThenCuratedEnglish() {
        let reader = RoleExplanation.resolve(source: .azureResource, roleDefinitionId: readerDef, roleName: "Reader",
                                             microsoft: "From Microsoft.", locale: english)
        #expect(reader == RoleExplanation(text: "From Microsoft.", origin: .microsoft))
        let offline = RoleExplanation.resolve(source: .azureResource, roleDefinitionId: readerDef, roleName: "Reader",
                                              microsoft: nil, locale: english)
        #expect(offline?.text == "View all resources, but does not allow you to make any changes.")
        // No English text curated for this one: nothing until Microsoft's is known.
        #expect(RoleExplanation.resolve(source: .azureResource, roleDefinitionId: "8e3af657-a8ff-443c-a75c-2fe8c4bcb635",
                                        roleName: "Owner", microsoft: nil, locale: english) == nil)
    }

    @Test func pimGroupUsesItsDescriptionElseAGenericSentence() {
        let described = RoleExplanation.resolve(source: .pimGroup, roleDefinitionId: "member", roleName: "Member",
                                                microsoft: "SQL admins", locale: french)
        #expect(described == RoleExplanation(text: "SQL admins", origin: .group))

        let member = RoleExplanation.resolve(source: .pimGroup, roleDefinitionId: "member", roleName: "Member",
                                             microsoft: nil, locale: french)
        #expect(member?.origin == .generic)
        #expect(member?.text.hasPrefix("Les membres de ce groupe") == true)
        let owner = RoleExplanation.resolve(source: .pimGroup, roleDefinitionId: "owner", roleName: "Owner",
                                            microsoft: nil, locale: english)
        #expect(owner?.text.hasPrefix("Owners manage this group") == true)
    }
}
