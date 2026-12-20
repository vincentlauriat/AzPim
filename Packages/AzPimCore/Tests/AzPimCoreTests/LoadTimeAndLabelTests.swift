@testable import AzPimCore
import Foundation
import Testing

struct LoadTimeLogTests {
    private func entry(_ total: Double, policies: Int = 0) -> LoadTime {
        LoadTime(date: .now, first: total / 2, total: total, roles: 10, policies: policies)
    }

    @Test func cachedAndUncachedRefreshesAreApart() {
        var log = LoadTimeLog()
        #expect(log.usualTotal(readingPolicies: false) == nil)
        for total in [1.0, 2, 30] { log.add(entry(total)) }
        log.add(entry(8, policies: 10))
        #expect(log.usualTotal(readingPolicies: false) == 2)   // one slow refresh does not change the usual one
        #expect(log.usualTotal(readingPolicies: true) == 8)
        #expect(log.usualFirst == 2.5)
    }

    @Test func onlyTheLastOnesAreKept() {
        var log = LoadTimeLog()
        for index in 0..<(LoadTimeLog.limit + 5) { log.add(entry(Double(index))) }
        #expect(log.entries.count == LoadTimeLog.limit)
        #expect(log.entries.first?.total == 5)
    }
}

struct AccountLabelTests {
    private func account(_ upn: String, _ tenantName: String?, tenantId: String = "t") -> Account {
        Account(mode: .msal, upn: upn, objectId: upn, tenantId: tenantId, tenantName: tenantName)
    }

    /// A ticket typed for one organization must not go to its namesake.
    @Test func organizationsOfTheSameNameAreToldApart() {
        let first = account("a@x", "Default Directory", tenantId: "11111111-aaaa")
        let same = account("b@x", "Default Directory", tenantId: "11111111-AAAA")
        let other = account("a@x", "Default Directory", tenantId: "22222222-bbbb"), unnamed = account("c@x", nil, tenantId: "33333333")
        #expect(first.organizationLabel(among: [first, same, unnamed]) == "Default Directory")
        #expect(unnamed.organizationLabel(among: [first, unnamed]) == "33333333")
        #expect([first, other].map { $0.organizationLabel(among: [first, other]) }
                == ["Default Directory (11111111)", "Default Directory (22222222)"])
        // The same person in both: the sign-in name would not tell them apart.
        #expect([first, other].map { $0.shortLabel(among: [first, other]) }
                == ["Default Directory (11111111)", "Default Directory (22222222)"])
    }

    @Test func theOrganizationNamesAnAccountUnlessAnotherHasTheSame() {
        let first = account("a@x", "Contoso"), other = account("b@y", "Fabrikam"), unnamed = account("c@z", nil)
        #expect([first, other, unnamed].map { $0.shortLabel(among: [first, other, unnamed]) } == ["Contoso", "Fabrikam", "c@z"])
        let admin = account("admin@x", "Contoso")
        #expect([first, admin].map { $0.shortLabel(among: [first, admin, other]) } == ["a@x", "admin@x"])
    }
}

struct TenantNameTests {
    private func name(_ tenants: [[String: Any]]) async throws -> (String?, URL?) {
        let transport = FakeTransport([.init(status: 200, json: ["value": tenants])])
        let name = try await ARMClient(client: client(transport)).tenantName(of: "AAAA-1")
        return (name, transport.requests.first?.url)
    }

    @Test func readsTheNameOfTheAccountsTenant() async throws {
        let (found, url) = try await name([["tenantId": "bbbb-2", "displayName": "Fabrikam"],
                                          ["tenantId": "aaaa-1", "displayName": "Contoso"]])
        #expect(found == "Contoso")
        #expect(url?.absoluteString == "https://management.azure.com/tenants?api-version=2022-12-01")
    }

    @Test func anUnnamedOrMissingTenantHasNoName() async throws {
        #expect(try await name([["tenantId": "aaaa-1", "displayName": " "]]).0 == nil)
        #expect(try await name([["tenantId": "aaaa-1"]]).0 == nil)
        #expect(try await name([]).0 == nil)
    }
}
