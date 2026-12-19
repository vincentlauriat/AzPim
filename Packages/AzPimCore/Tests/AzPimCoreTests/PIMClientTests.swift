import Foundation
import Testing
@testable import AzPimCore

/// Transport returning queued responses and recording requests.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    struct Reply {
        var status: Int
        var json: Any?
        var headers: [String: String] = [:]
    }

    var replies: [Reply]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Reply]) { self.replies = replies }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let reply = replies.isEmpty ? Reply(status: 500, json: ["error": ["message": "no reply"]]) : replies.removeFirst()
        let data = try reply.json.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
        return (data, response)
    }

    func body(_ index: Int) -> [String: Any] {
        guard let data = requests[index].httpBody else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}

final class ClaimsRecorder: @unchecked Sendable {
    var seen: [String?] = []
}

func client(_ transport: FakeTransport, recorder: ClaimsRecorder = ClaimsRecorder()) -> AuthorizedClient {
    AuthorizedClient(transport: transport, sleep: { _ in }, token: { claims in
        recorder.seen.append(claims)
        return AccessToken(value: "tok", expiresOn: .distantFuture)
    })
}

let rootScope = "/providers/Microsoft.Management/managementGroups/t1"
let readerDef = "/providers/Microsoft.Authorization/roleDefinitions/acdd72a7-3385-48ef-bd42-f606fba81ae7"

func armEligibility(_ schedule: String, scope: String = rootScope, member: String = "Direct") -> [String: Any] {
    ["name": UUID().uuidString, "properties": [
        "roleEligibilityScheduleId": "\(scope)/providers/Microsoft.Authorization/roleEligibilitySchedules/\(schedule)",
        "roleDefinitionId": readerDef, "scope": scope, "memberType": member,
        "expandedProperties": ["roleDefinition": ["displayName": "Reader"],
                               "scope": ["displayName": "Tenant Root Group", "type": "managementgroup"]]]]
}

struct ARMClientTests {
    @Test func parsesAndDeduplicatesEligibilities() async throws {
        let items = [armEligibility("s1"), armEligibility("s1"),
                     armEligibility("s2", scope: "/subscriptions/x/resourceGroups/rg", member: "Group")]
        let transport = FakeTransport([.init(status: 200, json: ["value": items])])
        let list = try await ARMClient(client: client(transport)).eligibilities()
        #expect(list.count == 2)
        #expect(list[0].roleName == "Reader")
        #expect(list[0].scopeName == "Tenant Root Group")
        #expect(list[1].memberType == .group)
        let url = try #require(transport.requests.first?.url?.absoluteString)
        #expect(url.contains("roleEligibilityScheduleInstances"))
        #expect(url.contains("api-version=2020-10-01"))
        #expect(url.contains("asTarget()"))
    }

    @Test func followsNextLink() async throws {
        let transport = FakeTransport([
            .init(status: 200, json: ["value": [armEligibility("s1")], "nextLink": "https://management.azure.com/next?page=2"]),
            .init(status: 200, json: ["value": [armEligibility("s2")]])
        ])
        #expect(try await ARMClient(client: client(transport)).eligibilities().count == 2)
        #expect(transport.requests[1].url?.absoluteString == "https://management.azure.com/next?page=2")
    }

    @Test func parsesAssignmentsWithAzureDates() async throws {
        let item: [String: Any] = ["name": "inst-1", "properties": [
            "roleDefinitionId": readerDef, "scope": rootScope, "assignmentType": "Activated",
            "startDateTime": "2026-11-03T16:47:41.6097598Z", "endDateTime": "2026-11-04T00:47:41.6097598Z",
            "linkedRoleEligibilityScheduleId": "\(rootScope)/providers/Microsoft.Authorization/roleEligibilitySchedules/s1",
            "expandedProperties": ["roleDefinition": ["displayName": "Reader"], "scope": ["displayName": "Tenant Root Group"]]]]
        let list = try await ARMClient(client: client(FakeTransport([.init(status: 200, json: ["value": [item]])]))).assignments()
        let assignment = try #require(list.first)
        #expect(assignment.type == .activated)
        let end = try #require(assignment.endAt)
        #expect(end.timeIntervalSince(assignment.startAt) == 8 * 3600)
    }

    /// A permanent Reader and an activated Reader on the same scope are two rows: dropping the activation
    /// would hide its countdown, notification and Deactivate.
    @Test func keepsActivationNextToPermanentAssignment() async throws {
        func item(_ name: String, _ type: String) -> [String: Any] {
            ["name": name, "properties": ["roleDefinitionId": readerDef, "scope": rootScope, "assignmentType": type,
                                          "startDateTime": "2026-11-03T16:47:41Z"]]
        }
        let answer = ["value": [item("perm", "Assigned"), item("act", "Activated"), item("act-dup", "Activated")]]
        let list = try await ARMClient(client: client(FakeTransport([.init(status: 200, json: answer)]))).assignments()
        #expect(list.map(\.type) == [.assigned, .activated])
    }

    @Test func readsPolicyRules() async throws {
        let rules: [[String: Any]] = [
            ["id": "Expiration_EndUser_Assignment", "maximumDuration": "PT8H", "isExpirationRequired": true],
            ["id": "Enablement_EndUser_Assignment", "enabledRules": ["Justification", "Ticketing", "MultiFactorAuthentication"]],
            ["id": "Approval_EndUser_Assignment", "setting": ["isApprovalRequired": true]]
        ]
        let transport = FakeTransport([.init(status: 200, json: ["value": [["properties": ["effectiveRules": rules]]]])])
        let listing = FakeTransport([.init(status: 200, json: ["value": [armEligibility("s1")]])])
        let eligibility = try #require(try await ARMClient(client: client(listing)).eligibilities().first)
        let policy = try await ARMClient(client: client(transport)).policy(for: eligibility)
        #expect(policy == RolePolicy(maxDuration: "PT8H", requiresJustification: true, requiresTicket: true,
                                     requiresMFA: true, requiresApproval: true))
        #expect(transport.requests[0].url?.absoluteString.contains("roleManagementPolicyAssignments") == true)
    }

    /// An empty lookup must not read as "no approval, no MFA, no maximum" (Extend would then end the role).
    @Test func emptyPolicyLookupIsAnError() async throws {
        let listing = FakeTransport([.init(status: 200, json: ["value": [armEligibility("s1")]])])
        let eligibility = try #require(try await ARMClient(client: client(listing)).eligibilities().first)
        for answer: [String: Any] in [["value": []], ["value": [["properties": ["effectiveRules": []]]]],
                                      ["value": [["properties": ["effectiveRules": [["id": "Other_Admin_Rule"]]]]]]] {
            let transport = FakeTransport([.init(status: 200, json: answer)])
            await #expect(throws: PIMError.self) { try await ARMClient(client: client(transport)).policy(for: eligibility) }
        }
    }

    @Test func activationRequestBody() async throws {
        let transport = FakeTransport([.init(status: 201, json: ["name": "req-1", "properties": ["status": "Provisioned"]])])
        let eligibility = RemoteEligibility(id: "\(rootScope)/providers/Microsoft.Authorization/roleEligibilitySchedules/s1",
                                            source: .azureResource, roleDefinitionId: readerDef, roleName: "Reader",
                                            scope: rootScope, scopeName: "Tenant Root Group", scopeType: "managementgroup",
                                            memberType: .direct)
        let outcome = try await ARMClient(client: client(transport)).activate(
            eligibility, principalId: "oid",
            input: ActivationInput(duration: "PT4H", justification: "deploy", ticketNumber: " INC1 ", ticketSystem: "ServiceNow"))
        // No `id` in the reply: the full resource id is rebuilt from the scope (needed by status and cancel).
        #expect(outcome.status == .provisioned)
        let requestId = try #require(outcome.requestId)
        #expect(requestId.hasPrefix("\(rootScope)/providers/Microsoft.Authorization/roleAssignmentScheduleRequests/"))
        #expect(transport.requests[0].httpMethod == "PUT")
        let path = try #require(transport.requests[0].url?.path)
        #expect(path.hasPrefix("\(rootScope)/providers/Microsoft.Authorization/roleAssignmentScheduleRequests/"))
        let props = try #require(transport.body(0)["properties"] as? [String: Any])
        #expect(props["requestType"] as? String == "SelfActivate")
        #expect(props["principalId"] as? String == "oid")
        #expect(props["linkedRoleEligibilityScheduleId"] as? String == eligibility.id)
        #expect(((props["scheduleInfo"] as? [String: Any])?["expiration"] as? [String: Any])?["duration"] as? String == "PT4H")
        #expect(props["ticketInfo"] as? [String: String] == ["ticketNumber": "INC1", "ticketSystem": "ServiceNow"])
    }

    @Test func deactivationIsSelfDeactivate() async throws {
        let transport = FakeTransport([.init(status: 201, json: ["name": "r", "properties": ["status": "Revoked"]])])
        let eligibility = RemoteEligibility(id: "e", source: .azureResource, roleDefinitionId: readerDef, roleName: "Reader",
                                            scope: rootScope, scopeName: "T", scopeType: "managementgroup", memberType: .direct)
        let outcome = try await ARMClient(client: client(transport)).deactivate(eligibility, principalId: "oid")
        #expect(outcome.status == .provisioned)
        #expect((transport.body(0)["properties"] as? [String: Any])?["requestType"] as? String == "SelfDeactivate")
    }
}

struct AuthorizedClientTests {
    @Test func retriesOn429ThenSucceeds() async throws {
        let transport = FakeTransport([.init(status: 429, json: nil, headers: ["Retry-After": "1"]),
                                       .init(status: 503, json: nil),
                                       .init(status: 200, json: ["ok": true])])
        let result = try await client(transport).json("GET", URL(string: "https://x.test")!)
        #expect(result["ok"] as? Bool == true)
        #expect(transport.requests.count == 3)
    }

    @Test func givesUpAfterMaxRetries() async {
        let transport = FakeTransport(Array(repeating: .init(status: 429, json: nil), count: 5))
        await #expect(throws: PIMError.throttled(retryAfter: nil)) {
            try await client(transport).json("GET", URL(string: "https://x.test")!)
        }
        #expect(transport.requests.count == 4)
    }

    @Test func retriesOnceWithClaimsChallenge() async throws {
        let claims = #"{"access_token":{"acrs":{"essential":true,"value":"c1"}}}"#
        let encoded = Data(claims.utf8).base64EncodedString()
        let transport = FakeTransport([
            .init(status: 401, json: ["error": ["code": "InvalidAuthenticationToken"]],
                  headers: ["WWW-Authenticate": #"Bearer authorization_uri="x", error="insufficient_claims", claims="\#(encoded)""#]),
            .init(status: 200, json: ["ok": true])
        ])
        let recorder = ClaimsRecorder()
        _ = try await client(transport, recorder: recorder).json("GET", URL(string: "https://x.test")!)
        #expect(recorder.seen == [nil, claims])
    }

    /// A write that failed with a 5xx may have been applied: sending it again could activate twice.
    @Test func writesAreNotRetriedOn5xx() async {
        let post = FakeTransport([.init(status: 503, json: nil), .init(status: 200, json: ["ok": true])])
        await #expect(throws: PIMError.self) {
            try await client(post).json("POST", URL(string: "https://x.test")!, body: ["a": 1])
        }
        #expect(post.requests.count == 1)
    }

    /// A 429 means the request was not processed: a write is retried (Extend must not lose the role to throttling).
    @Test func writesAreRetriedOn429() async throws {
        let put = FakeTransport([.init(status: 429, json: nil), .init(status: 200, json: ["ok": true])])
        let result = try await client(put).json("PUT", URL(string: "https://x.test")!, body: ["a": 1])
        #expect(result["ok"] as? Bool == true)
        #expect(put.requests.count == 2)
    }

    /// A 401 claims challenge means the request was not processed: retried once whatever the method.
    @Test func writeIsRetriedOnceWithClaimsChallenge() async throws {
        let claims = #"{"access_token":{"acrs":{"essential":true,"value":"c1"}}}"#
        let encoded = Data(claims.utf8).base64EncodedString()
        let transport = FakeTransport([
            .init(status: 401, json: nil, headers: ["WWW-Authenticate": #"Bearer error="insufficient_claims", claims="\#(encoded)""#]),
            .init(status: 201, json: ["ok": true])
        ])
        let recorder = ClaimsRecorder()
        let result = try await client(transport, recorder: recorder).json("POST", URL(string: "https://x.test")!, body: ["a": 1])
        #expect(result["ok"] as? Bool == true)
        #expect(recorder.seen == [nil, claims])
    }

    /// Graph answers an Entra activation that needs an authentication context with a 400 whose message carries
    /// `&claims=<url-encoded JSON>` (no WWW-Authenticate): step up once with those claims.
    @Test func retriesOnceWithAcrsClaimsFromGraph400() async throws {
        let claims = #"{"access_token":{"acrs":{"essential":true, "value":"c1"}}}"#
        let encoded = claims.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let message = "The following policy rules failed: [\"AcrsRule\"]. The authentication context requirement is not met. "
            + "https://login.microsoftonline.com/common/oauth2/v2.0/authorize?client_id=x&claims=\(encoded)"
        let transport = FakeTransport([
            .init(status: 400, json: ["error": ["code": "RoleAssignmentRequestAcrsValidationFailed", "message": message]]),
            .init(status: 201, json: ["ok": true])
        ])
        let recorder = ClaimsRecorder()
        let result = try await client(transport, recorder: recorder).json("POST", URL(string: "https://x.test")!, body: ["a": 1])
        #expect(result["ok"] as? Bool == true)
        #expect(recorder.seen == [nil, claims])
    }

    /// Same challenge when Graph nests the PIM error as a JSON string inside `message`.
    @Test func acrsClaimsFoundInNestedGraphMessage() async throws {
        let claims = #"{"access_token":{"acrs":{"essential":true,"value":"c2"}}}"#
        let encoded = claims.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let inner = #"{"errorCode":"RoleAssignmentRequestAcrsValidationFailed","message":"Auth context required &claims=\#(encoded)"}"#
        let transport = FakeTransport([
            .init(status: 400, json: ["error": ["code": "UnknownError", "message": inner]]),
            .init(status: 201, json: ["ok": true])
        ])
        let recorder = ClaimsRecorder()
        _ = try await client(transport, recorder: recorder).json("POST", URL(string: "https://x.test")!, body: ["a": 1])
        #expect(recorder.seen == [nil, claims])
    }

    /// A second ACRS failure after the step-up is reported, not looped on.
    @Test func acrsChallengeIsAnsweredOnlyOnce() async {
        let claims = #"{"access_token":{"acrs":{"essential":true,"value":"c1"}}}"#
        let encoded = claims.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let body: [String: Any] = ["error": ["code": "RoleAssignmentRequestAcrsValidationFailed", "message": "x &claims=\(encoded)"]]
        let transport = FakeTransport([.init(status: 400, json: body), .init(status: 400, json: body)])
        await #expect(throws: PIMError.self) {
            try await client(transport).json("POST", URL(string: "https://x.test")!, body: ["a": 1])
        }
        #expect(transport.requests.count == 2)
    }

    @Test func mapsARMErrorMessage() async {
        let transport = FakeTransport([.init(status: 400, json: ["error": ["code": "RoleAssignmentExists",
                                                                           "message": "The Role assignment already exists."]])])
        await #expect(throws: PIMError.http(status: 400, code: "RoleAssignmentExists", message: "The Role assignment already exists.")) {
            try await client(transport).json("PUT", URL(string: "https://x.test")!)
        }
    }

    @Test func mapsGraphConsentErrorToConsentRequired() async {
        let inner = #"{"errorCode":"PermissionScopeNotGranted","message":"Authorization failed due to missing permission scope"}"#
        let transport = FakeTransport([.init(status: 403, json: ["error": ["code": "UnknownError", "message": inner]])])
        await #expect(throws: TokenError.consentRequired) {
            try await client(transport).json("GET", URL(string: "https://x.test")!)
        }
    }
}

struct GraphClientTests {
    @Test func entraEligibilitiesAndActivation() async throws {
        let transport = FakeTransport([
            .init(status: 200, json: ["value": [["id": "i1", "roleEligibilityScheduleId": "sch1", "roleDefinitionId": "def1",
                                                 "directoryScopeId": "/", "memberType": "Direct",
                                                 "roleDefinition": ["displayName": "Application Administrator"]]]]),
            .init(status: 201, json: ["id": "req1", "status": "PendingApproval"])
        ])
        let entra = EntraRoleClient(client: client(transport))
        let eligibility = try #require(try await entra.eligibilities().first)
        #expect(eligibility.roleName == "Application Administrator")
        #expect(eligibility.scopeName == "Directory")
        let input = ActivationInput(duration: "PT1H", justification: "j", ticketNumber: "CHG-7", ticketSystem: "Jira")
        let outcome = try await entra.activate(eligibility, principalId: "oid", input: input)
        #expect(outcome.status == .pendingApproval)
        let body = transport.body(1)
        #expect(body["ticketInfo"] as? [String: String] == ["ticketNumber": "CHG-7", "ticketSystem": "Jira"])
        #expect(body["action"] as? String == "selfActivate")
        #expect(body["directoryScopeId"] as? String == "/")
        #expect(transport.requests[0].url?.absoluteString.contains("filterByCurrentUser(on='principal')") == true)
    }

    @Test func groupActivationUsesGroupAndAccessId() async throws {
        let transport = FakeTransport([
            .init(status: 200, json: ["value": [["id": "i", "eligibilityScheduleId": "g-sch", "groupId": "g1", "accessId": "member",
                                                 "group": ["displayName": "SG-RBAC-PAGES"]]]]),
            .init(status: 201, json: ["id": "r", "status": "Provisioned"])
        ])
        let groups = PIMGroupClient(client: client(transport))
        let eligibility = try #require(try await groups.eligibilities().first)
        #expect(eligibility.scopeName == "SG-RBAC-PAGES")
        _ = try await groups.activate(eligibility, principalId: "oid",
                                      input: ActivationInput(duration: "PT2H", justification: "j", ticketNumber: "INC9",
                                                             ticketSystem: "ServiceNow"))
        #expect(transport.body(1)["groupId"] as? String == "g1")
        #expect(transport.body(1)["ticketInfo"] as? [String: String] == ["ticketNumber": "INC9", "ticketSystem": "ServiceNow"])
        #expect(transport.body(1)["accessId"] as? String == "member")
    }
}

struct PIMServiceTests {
    struct StubSource: PIMSource {
        let source: RoleSource
        var eligible: [RemoteEligibility] = []
        var active: [RemoteAssignment] = []
        var failure: PIMError?

        func eligibilities() async throws -> [RemoteEligibility] {
            if let failure { throw failure }
            return eligible
        }
        func assignments() async throws -> [RemoteAssignment] { active }
        func policy(for eligibility: RemoteEligibility) async throws -> RolePolicy { RolePolicy() }
        func activate(_ eligibility: RemoteEligibility, principalId: String, input: ActivationInput) async throws -> RequestOutcome {
            RequestOutcome(requestId: nil, status: .provisioned)
        }
        func deactivate(_ eligibility: RemoteEligibility, principalId: String) async throws -> RequestOutcome {
            RequestOutcome(requestId: nil, status: .canceled)
        }
        func pendingRequests() async throws -> [RemoteRequest] { [] }
        func status(ofRequest id: String, action: ActivationAction) async throws -> RequestStatus { .provisioned }
        func cancel(request id: String) async throws {}
    }

    @Test func oneFailingSourceDoesNotHideOthers() async {
        let eligibility = RemoteEligibility(id: "E1", source: .azureResource, roleDefinitionId: "d", roleName: "Reader",
                                            scope: "/s", scopeName: "S", scopeType: "subscription", memberType: .direct)
        let active = RemoteAssignment(id: "a", source: .azureResource, roleDefinitionId: "D", roleName: "Reader", scope: "/S",
                                      scopeName: "S", type: .activated, startAt: .now, endAt: nil, linkedEligibilityId: nil)
        let service = PIMService(sources: [
            StubSource(source: .azureResource, eligible: [eligibility], active: [active]),
            StubSource(source: .entraRole, failure: .http(status: 403, code: nil, message: "denied"))
        ])
        let snapshot = await service.refresh()
        #expect(snapshot.eligibilities.count == 1)
        #expect(snapshot.errors[.entraRole] != nil)
        #expect(snapshot.eligibility(for: active)?.id == "E1")  // matched case-insensitively on role + scope
    }
}

#if os(macOS) // Uses the Azure CLI provider.
/// Live read-only check against Azure with the Azure CLI session. Opt-in: AZPIM_LIVE=1
struct LiveARMTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AZPIM_LIVE"] == "1"))
    func liveEligibilitiesAndPolicy() async throws {
        let provider = AzureCLITokenProvider()
        let sources = PIMService.sources(token: { resource, claims in
            try await provider.token(for: resource, tenantId: nil, claims: claims)
        }, directory: false)
        let snapshot = await PIMService(sources: sources).refresh()
        #expect(snapshot.errors.isEmpty)
        for eligibility in snapshot.eligibilities {
            let policy = try await sources[0].policy(for: eligibility)
            print("live:", eligibility.roleName, "@", eligibility.scopeName, eligibility.memberType, policy)
        }
        print("live active:", snapshot.assignments.map { "\($0.roleName) @ \($0.scopeName) \($0.type)" })
        #expect(!snapshot.eligibilities.isEmpty)
        // Read-only: requests sent by the current user that wait for approval.
        let pending = try await sources[0].pendingRequests()
        print("live pending:", pending.map { "\($0.roleName) @ \($0.scopeName)" })
    }
}
#endif
