import Foundation
import Testing
@testable import AzPimCore

/// Role explanations: Microsoft's payloads, the JSON cache, the curated table and the rules picking the text.
struct RoleDescriptionTests {
    // MARK: Parsing

    @Test func parsesGraphAndARMDescriptions() {
        #expect(RoleDescriptionParser.graph(["description": "  Can read everything.\n", "isBuiltIn": true])
                == RoleDescriptionInfo(text: "Can read everything.", isBuiltIn: true))
        #expect(RoleDescriptionParser.graph(["description": "   "]) == RoleDescriptionInfo(text: nil, isBuiltIn: false))
        #expect(RoleDescriptionParser.arm(["properties": ["description": "View all resources.", "type": "BuiltInRole"]])
                == RoleDescriptionInfo(text: "View all resources.", isBuiltIn: true))
        #expect(RoleDescriptionParser.arm(["properties": ["description": "Deploys", "type": "CustomRole"]]).isBuiltIn == false)
        #expect(RoleDescriptionParser.arm(["description": "top level is not ARM"]).text == nil)
    }

    @Test func entraEligibilityCarriesTheExpandedDescription() async throws {
        let item: [String: Any] = ["id": "i1", "roleEligibilityScheduleId": "s1",
                                   "roleDefinitionId": "f2ef992c-3afb-46b9-b7cf-a126ee74c451", "directoryScopeId": "/",
                                   "roleDefinition": ["displayName": "Global Reader", "isBuiltIn": true,
                                                      "description": "Can read everything."]]
        var bare = item
        bare["roleEligibilityScheduleId"] = "s2"
        bare["roleDefinition"] = ["displayName": "Custom"]
        var unexpanded = item
        unexpanded["roleEligibilityScheduleId"] = "s3"
        unexpanded["roleDefinition"] = nil
        let transport = FakeTransport([.init(status: 200, json: ["value": [item, bare, unexpanded]])])
        let list = try await EntraRoleClient(client: client(transport)).eligibilities()
        #expect(list[0].roleDescription == RoleDescriptionInfo(text: "Can read everything.", isBuiltIn: true))
        // Expanded without description: a known "none", not asked again.
        #expect(list[1].roleDescription == RoleDescriptionInfo(text: nil, isBuiltIn: false))
        #expect(list[2].roleDescription == nil)
    }

    @Test func entraFetchSelectsTheDescription() async throws {
        let transport = FakeTransport([.init(status: 200, json: ["description": "Can manage product licenses."])])
        let licenses = "4d6ac14f-3453-41d0-bef9-a3e0c569773a"
        let text = try await EntraRoleClient(client: client(transport)).roleDescription(roleDefinitionId: licenses, scope: "/")
        #expect(text?.text == "Can manage product licenses.")
        let url = try #require(transport.requests.first?.url)
        #expect(url.path() == "/v1.0/roleManagement/directory/roleDefinitions/\(licenses)")
        let absolute = url.absoluteString
        #expect(absolute.contains("$select=description"))
    }

    @Test func groupFetchReadsTheGroup() async throws {
        let transport = FakeTransport([.init(status: 200, json: ["description": "SQL admins of production"])])
        let text = try await PIMGroupClient(client: client(transport))
            .roleDescription(roleDefinitionId: "member", scope: "g-123")
        #expect(text == RoleDescriptionInfo(text: "SQL admins of production", isBuiltIn: false))
        #expect(transport.requests.first?.url?.path() == "/v1.0/groups/g-123")
    }

    @Test func armFetchReadsTheDefinitionThenFallsBackToTheTenantRoot() async throws {
        let scoped = "/subscriptions/s1/providers/Microsoft.Authorization/roleDefinitions/acdd72a7-3385-48ef-bd42-f606fba81ae7"
        let transport = FakeTransport([
            .init(status: 403, json: ["error": ["code": "AuthorizationFailed", "message": "no"]]),
            .init(status: 200, json: ["properties": ["description": "View all resources.", "type": "BuiltInRole"]])
        ])
        let text = try await ARMClient(client: client(transport))
            .roleDescription(roleDefinitionId: scoped, scope: "/subscriptions/s1")
        #expect(text == RoleDescriptionInfo(text: "View all resources.", isBuiltIn: true))
        #expect(transport.requests.count == 2)
        #expect(transport.requests[0].url?.path() == scoped)
        #expect(transport.requests[0].url?.query()?.contains("api-version=2022-04-01") == true)
        #expect(transport.requests[1].url?.path() == readerDef)
    }

    @Test func demoSourceAnswersWithoutNetwork() async throws {
        let source = DemoPIMBackend(eligibilities: []).sources().first { $0.source == .azureResource }
        let text = try await source?.roleDescription(roleDefinitionId: readerDef, scope: "/")
        #expect(text?.text == "View all resources, but does not allow you to make any changes.")
        #expect(text?.isBuiltIn == true)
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
        cache.record(RoleDescriptionInfo(text: "View all resources.", isBuiltIn: true), for: "azureResource|reader", at: fetched)
        cache.record(RoleDescriptionInfo(text: "  ", isBuiltIn: false), for: "pimGroup|g-1", at: fetched)
        cache.definitions["acc|p-1"] = "fe930be7-5e62-47db-91af-98c3a49a38b1"
        try cache.save(to: url)

        let loaded = RoleDescriptionCache.load(from: url)
        #expect(loaded == cache)
        #expect(loaded.description(for: "azureResource|reader")?.text == "View all resources.")
        #expect(loaded.description(for: "pimGroup|g-1") == RoleDescriptionInfo(text: nil, isBuiltIn: false))
        #expect(!loaded.needsFetch("pimGroup|g-1", now: fetched + 86_400))   // known to have none
        #expect(!loaded.needsFetch("azureResource|reader", now: fetched + 29 * 86_400))
        #expect(loaded.needsFetch("azureResource|reader", now: fetched + 31 * 86_400))
        #expect(loaded.needsFetch("entraRole|unknown", now: fetched))
        #expect(RoleDescriptionCache.load(from: url.appending(path: "missing")) == RoleDescriptionCache())
    }

    @Test func refreshRewritesOnlyChangesOrOldEntries() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let reader = RoleDescriptionInfo(text: "View all resources.", isBuiltIn: true)
        var cache = RoleDescriptionCache()
        let changed = RoleDescriptionInfo(text: "New text", isBuiltIn: true)
        let results = [cache.refresh(reader, for: "k", at: start), cache.refresh(reader, for: "k", at: start + 3600),
                       cache.refresh(changed, for: "k", at: start + 7200),
                       cache.refresh(changed, for: "k", at: start + 7200 + 86_401)]
        #expect(results == [true, false, true, true])
    }

    @Test func keepsTheDefinitionsOfRemainingAccounts() {
        let kept = UUID(), removed = UUID()
        var cache = RoleDescriptionCache()
        cache.definitions = ["\(kept.uuidString)|a": "x", "\(removed.uuidString)|b": "y", "not-an-account|c": "z"]
        cache.keepDefinitions(ofAccounts: [kept])
        #expect(cache.definitions == ["\(kept.uuidString)|a": "x"])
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

    @Test func findsByGUIDOnly() {
        #expect(BuiltInRoles.find(source: .entraRole, roleDefinitionId: "62E90394-69F5-4237-9190-012177145E10")?.name
                == "Global Administrator")
        #expect(BuiltInRoles.find(source: .azureResource, roleDefinitionId: "/subscriptions/s1" + readerDef)?.name == "Reader")
        #expect(BuiltInRoles.find(source: .azureResource, roleDefinitionId: UUID().uuidString) == nil)
        #expect(BuiltInRoles.find(source: .azureResource, roleDefinitionId: nil) == nil)
        // Same GUID table, other source.
        #expect(BuiltInRoles.find(source: .entraRole, roleDefinitionId: readerDef) == nil)
        // By name: the demo fixtures only.
        #expect(BuiltInRoles.named("key vault secrets officer", source: .azureResource)?.id == "b86a8fe4-44ce-4948-aee5-eccb2c155cd7")
        #expect(BuiltInRoles.named("Security Reader", source: .entraRole)?.id == "5d6b6bb7-de71-4623-b4af-96380a352509")
        #expect(BuiltInRoles.named("Security Reader", source: .azureResource)?.id == "39bc4728-0917-49c7-9d2c-d95423bc2eb4")
    }

    @Test func frenchPrefersCuratedThenTheDescription() {
        let ownerId = "8e3af657-a8ff-443c-a75c-2fe8c4bcb635"
        let owner = RoleExplanation.resolve(source: .azureResource, roleDefinitionId: ownerId, roleName: "Owner",
                                            described: RoleDescriptionInfo(text: "Grants full access.", isBuiltIn: true),
                                            locale: french)
        #expect(owner?.origin == .curated)
        #expect(owner?.text.hasPrefix("Accès complet") == true)
        #expect(RoleExplanation.isCurated(source: .azureResource, roleDefinitionId: ownerId, locale: french))
        #expect(!RoleExplanation.isCurated(source: .azureResource, roleDefinitionId: ownerId, locale: english))

        let builtIn = RoleExplanation.resolve(source: .entraRole, roleDefinitionId: UUID().uuidString, roleName: "New role",
                                              described: RoleDescriptionInfo(text: "Does things.", isBuiltIn: true),
                                              locale: french)
        #expect(builtIn == RoleExplanation(text: "Does things.", origin: .microsoftEnglish))
        // A custom role's text is the tenant's: no "Microsoft's description" caption.
        let custom = RoleExplanation.resolve(source: .azureResource, roleDefinitionId: UUID().uuidString,
                                             roleName: "App Deployer",
                                             described: RoleDescriptionInfo(text: "Déploie l’app.", isBuiltIn: false),
                                             locale: french)
        #expect(custom == RoleExplanation(text: "Déploie l’app.", origin: .tenant))
        #expect(RoleExplanation.resolve(source: .azureResource, roleDefinitionId: UUID().uuidString,
                                        roleName: "App Deployer", described: nil, locale: french) == nil)
    }

    @Test func englishPrefersTheDescriptionThenCuratedEnglish() {
        let reader = RoleExplanation.resolve(source: .azureResource, roleDefinitionId: readerDef, roleName: "Reader",
                                             described: RoleDescriptionInfo(text: "From Microsoft.", isBuiltIn: true),
                                             locale: english)
        #expect(reader == RoleExplanation(text: "From Microsoft.", origin: .microsoft))
        let offline = RoleExplanation.resolve(source: .azureResource, roleDefinitionId: readerDef, roleName: "Reader",
                                              described: nil, locale: english)
        #expect(offline?.text == "View all resources, but does not allow you to make any changes.")
        // No English text curated for this one: nothing until Microsoft's is known.
        #expect(RoleExplanation.resolve(source: .azureResource, roleDefinitionId: "8e3af657-a8ff-443c-a75c-2fe8c4bcb635",
                                        roleName: "Owner", described: nil, locale: english) == nil)
    }

    @Test func pimGroupUsesItsDescriptionElseAGenericSentence() {
        let described = RoleExplanation.resolve(source: .pimGroup, roleDefinitionId: "member", roleName: "Member",
                                                described: RoleDescriptionInfo(text: "SQL admins", isBuiltIn: false),
                                                locale: french)
        #expect(described == RoleExplanation(text: "SQL admins", origin: .tenant))

        let member = RoleExplanation.resolve(source: .pimGroup, roleDefinitionId: "member", roleName: "Member",
                                             described: RoleDescriptionInfo(text: nil, isBuiltIn: false), locale: french)
        #expect(member?.origin == .generic)
        #expect(member?.text.hasPrefix("Les membres de ce groupe") == true)
        let owner = RoleExplanation.resolve(source: .pimGroup, roleDefinitionId: "owner", roleName: "Owner",
                                            described: nil, locale: english)
        #expect(owner?.text.hasPrefix("Owners manage this group") == true)
    }
}
