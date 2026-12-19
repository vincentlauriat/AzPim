import Foundation

/// Transport used by the ARM and Graph clients (faked in tests).
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(timeout: TimeInterval = 20) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.httpAdditionalHeaders = ["User-Agent": "AzPim/\(AzPimCore.version)"]
        session = URLSession(configuration: config, delegate: SameHostRedirects(), delegateQueue: nil)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PIMError.decoding("non-HTTP response") }
        return (data, http)
    }
}

/// Follows a redirect only to the same https host: the bearer token set on the request must never reach another host
/// (security review, low 4). A refused redirect returns the 3xx response, reported as an HTTP error.
final class SameHostRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static func allows(from original: URL?, to target: URL?) -> Bool {
        guard let original, let target, target.scheme == "https" else { return false }
        return original.host()?.lowercased() == target.host()?.lowercased()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        Self.allows(from: task.originalRequest?.url, to: request.url) ? request : nil
    }
}

/// Authenticated JSON client with retries on 429 / 5xx (TRD › Reliability: 1 s, 2 s, 4 s, honoring Retry-After)
/// and claims-challenge detection. A 429 is retried for every method (the request was not processed); a 5xx only
/// for reads (GET): an activation, deactivation or cancel request that failed with a 5xx may still have been applied,
/// and sending it again could submit it twice.
public struct AuthorizedClient: Sendable {
    public typealias TokenSource = @Sendable (_ claims: String?) async throws -> AccessToken

    let transport: HTTPTransport
    let token: TokenSource
    let maxRetries: Int
    let sleep: @Sendable (Duration) async throws -> Void
    private let throttle = ThrottleGate()

    public init(transport: HTTPTransport = URLSessionTransport(), maxRetries: Int = 3,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                token: @escaping TokenSource) {
        self.transport = transport
        self.token = token
        self.maxRetries = maxRetries
        self.sleep = sleep
    }

    /// Another request of this client was told to slow down, maybe again while this one waited.
    private func waitForThrottle() async throws {
        for _ in 0...maxRetries {
            let pause = await throttle.remaining()
            guard pause > 0 else { return }
            try await sleep(.seconds(pause))
        }
    }

    public func json(_ method: String, _ url: URL, body: [String: Any]? = nil) async throws -> [String: Any] {
        var claims: String?
        var attempt = 0
        try await waitForThrottle()
        while true {
            let access = try await token(claims)
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue("Bearer \(access.value)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, response) = try await transport.send(request)
            let status = response.statusCode

            if (200..<300).contains(status) {
                if data.isEmpty { return [:] }
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw PIMError.decoding("not a JSON object")
                }
                return object
            }
            if status == 401, claims == nil, let challenge = Self.claimsChallenge(response) {
                // One retry with the claims (MSAL answers interactively; Azure CLI mode throws).
                claims = challenge
                continue
            }
            if status == 400, claims == nil, let challenge = Self.acrsChallenge(data) {
                // Entra PIM: a role whose policy requires an authentication context fails with a 400 carrying the
                // claims in its message. The request was rejected, so stepping up and sending it again is safe.
                claims = challenge
                continue
            }
            let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            // Capped: a huge Retry-After must not hold the refresh (and queued actions) for hours.
            let delay = min(retryAfter ?? pow(2, Double(attempt)), 30)
            if status == 429 { await throttle.hold(delay) }
            if status == 429 || (status >= 500 && method == "GET"), attempt < maxRetries {
                try await sleep(.seconds(delay))
                attempt += 1
                continue
            }
            throw Self.error(status: status, data: data, response: response)
        }
    }

    /// Follows `nextLink` / `@odata.nextLink` pages and concatenates `value` arrays.
    public func list(_ url: URL) async throws -> [[String: Any]] {
        var items: [[String: Any]] = []
        var next: URL? = url
        while let page = next {
            let object = try await json("GET", page)
            items += (object["value"] as? [[String: Any]]) ?? []
            next = ((object["nextLink"] ?? object["@odata.nextLink"]) as? String).flatMap(URL.init(string:))
            // The bearer token only goes back to the host it was meant for.
            if let link = next, link.scheme != "https" || link.host() != url.host() {
                throw PIMError.decoding("unexpected nextLink host")
            }
        }
        return items
    }

    static func claimsChallenge(_ response: HTTPURLResponse) -> String? {
        guard let header = response.value(forHTTPHeaderField: "WWW-Authenticate"),
              header.contains("insufficient_claims") || header.contains("claims="),
              let match = header.firstMatch(of: /claims="([^"]+)"/) else { return nil }
        let raw = String(match.1)
        // ARM sends base64-encoded claims; Graph may send them as JSON.
        if raw.hasPrefix("{") { return raw }
        var base64 = raw
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64).flatMap { String(bytes: $0, encoding: .utf8) } ?? raw
    }

    /// Claims JSON from a Graph `RoleAssignmentRequestAcrsValidationFailed` error: the message (possibly nested as a
    /// JSON string) ends with `&claims=<url-encoded JSON>`.
    static func acrsChallenge(_ data: Data) -> String? {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard var message = (object?["error"] as? [String: Any])?["message"] as? String else { return nil }
        if let inner = message.data(using: .utf8),
           let nested = (try? JSONSerialization.jsonObject(with: inner)) as? [String: Any],
           let innerMessage = nested["message"] as? String {
            message = innerMessage
        }
        guard let match = message.firstMatch(of: /claims=([^\s&"]+)/),
              let decoded = String(match.1).removingPercentEncoding,
              let json = decoded.data(using: .utf8),
              let claims = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              claims["access_token"] != nil else { return nil }
        return decoded
    }

    static func error(status: Int, data: Data, response: HTTPURLResponse) -> Error {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        let code = error?["code"] as? String
        var message = (error?["message"] as? String) ?? HTTPURLResponse.localizedString(forStatusCode: status)
        // Graph wraps PIM errors as a JSON string inside `message`.
        if let inner = message.data(using: .utf8),
           let nested = (try? JSONSerialization.jsonObject(with: inner)) as? [String: Any],
           let innerMessage = nested["message"] as? String {
            if (nested["errorCode"] as? String) == "PermissionScopeNotGranted" { return TokenError.consentRequired }
            message = innerMessage
        }
        if status == 429 {
            return PIMError.throttled(retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        }
        if status == 403, message.contains("PermissionScopeNotGranted") || message.contains("AADSTS65001") {
            return TokenError.consentRequired
        }
        return PIMError.http(status: status, code: code, message: message)
    }
}
