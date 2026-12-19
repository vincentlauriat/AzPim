#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AzPimCore
import MSAL

/// Token provider backed by MSAL (TRD › Authentication): multi-tenant public client, interactive sign-in with MFA,
/// silent renewal from the Keychain cache, incremental directory scopes, claims challenges.
@MainActor
final class MSALTokenProvider: TokenProvider {
    nonisolated let mode = SignInMode.msal

    private let application: MSALPublicClientApplication
    /// MSAL home account id of the account this provider acts for (nil before sign-in).
    private(set) var homeAccountId: String?

    static let organizationsAuthority = "https://login.microsoftonline.com/organizations"

    /// Client id: runtime override (Settings) first, then the build setting `AZPIM_CLIENT_ID`.
    static func configuredClientId(override: String?) -> String? {
        if let override, Validation.clientId(override) == nil { return override.trimmingCharacters(in: .whitespaces) }
        let built = Bundle.main.object(forInfoDictionaryKey: "AzPimClientID") as? String ?? ""
        return Validation.clientId(built) == nil ? built : nil
    }

    init(clientId: String, homeAccountId: String? = nil) throws {
        let authority = try MSALAADAuthority(url: URL(string: Self.organizationsAuthority)!)
        let redirect = "msauth.\(Bundle.main.bundleIdentifier ?? "fr.vincentlauriat.azpim")://auth"
        let config = MSALPublicClientApplicationConfig(clientId: clientId, redirectUri: redirect, authority: authority)
        #if os(macOS)
        // Explicit token-cache group (S-L5): MSAL prefixes the team id; the entitlement and the embedded profile allow it.
        config.cacheConfig.keychainSharingGroup = "com.microsoft.identity.universalstorage"
        #else
        // iOS: MSAL's default group (com.microsoft.adalcache, AzPimMobile.entitlements). Sign-in goes through
        // Microsoft Authenticator when installed (device compliance, MFA), else the system web session.
        MSALGlobalConfig.brokerAvailability = .auto
        #endif
        application = try MSALPublicClientApplication(configuration: config)
        self.homeAccountId = homeAccountId
    }

    // MARK: - TokenProvider

    func token(for resource: Resource, tenantId: String?, claims: String?) async throws -> AccessToken {
        let result = try await acquire(scopes: resource.baseScopes, tenantId: tenantId, claims: claims)
        return AccessToken(value: result.accessToken, expiresOn: result.expiresOn ?? .now.addingTimeInterval(3000))
    }

    func identity(tenantId: String?) async throws -> SignedInIdentity {
        let token = try await token(for: .arm, tenantId: tenantId, claims: nil)
        guard let claims = JWTClaims(token: token.value), let oid = claims.objectId, let tid = claims.tenantId else {
            throw TokenError.failed(String(localized: "Unreadable Microsoft token"))
        }
        return SignedInIdentity(upn: claims.upn ?? oid, objectId: oid, tenantId: tid, tenantName: nil)
    }

    // MARK: - Interactive flows

    /// First sign-in (account picker). Returns the identity and stores the home account id.
    func signIn() async throws -> SignedInIdentity {
        let result = try await interactive(scopes: Resource.arm.baseScopes, extraScopes: Resource.graph.baseScopes,
                                           tenantId: nil, claims: nil, prompt: .selectAccount)
        homeAccountId = result.account.identifier
        guard let claims = JWTClaims(token: result.accessToken), let oid = claims.objectId, let tid = claims.tenantId else {
            throw TokenError.failed(String(localized: "Unreadable Microsoft token"))
        }
        return SignedInIdentity(upn: result.account.username ?? claims.upn ?? oid, objectId: oid, tenantId: tid,
                                tenantName: nil)
    }

    /// Incremental consent for Entra roles and PIM groups. Throws `.consentRequired` when the tenant admin
    /// has not consented and the user cannot.
    func requestDirectoryAccess(tenantId: String) async throws {
        _ = try await interactive(scopes: GraphScopes.directory, extraScopes: [], tenantId: tenantId, claims: nil,
                                  prompt: .default)
    }

    /// Directory scopes from the token cache only, never a window: true when already consented (by the user before,
    /// or by the tenant admin for everyone). False when MSAL would need the user.
    func silentDirectoryAccess(tenantId: String) async throws -> Bool {
        try await silent(scopes: GraphScopes.directory, tenantId: tenantId) != nil
    }

    /// Removes the account from the MSAL token cache. Throws if the cache cannot be purged, so the caller
    /// never forgets an account whose tokens are still in the Keychain.
    func signOut() throws {
        guard let id = homeAccountId else { return }
        do {
            let account = try application.account(forIdentifier: id)
            try application.remove(account)
        } catch {
            let detail = error.localizedDescription
            throw TokenError.failed(String(localized: "Could not remove the Microsoft session from the Keychain: \(detail)"))
        }
        homeAccountId = nil
    }

    // MARK: - Internals

    /// The sign-in window currently open, if any: concurrent sources wait for it instead of opening a second one.
    private var openSignIn: Task<MSALResult, Error>?

    private func acquire(scopes: [String], tenantId: String?, claims: String?) async throws -> MSALResult {
        if claims == nil, let result = try await silent(scopes: scopes, tenantId: tenantId) { return result }
        while let running = openSignIn {
            // Cancelled or failed: every waiting call ends with it, none opens a window of its own.
            _ = try await running.value
            if claims == nil, let result = try await silent(scopes: scopes, tenantId: tenantId) { return result }
            // Still not enough (other tenant, claims): the first waiter to get here opens the next window,
            // the others wait for that one.
            if openSignIn == running { openSignIn = nil }
        }
        // A background refresh never opens a window: the panel banner offers Sign in instead.
        guard !TokenInteraction.isBackground else { throw TokenError.interactionRequired(claims: claims) }
        let signIn = Task {
            try await interactive(scopes: scopes, extraScopes: [], tenantId: tenantId, claims: claims, prompt: .default)
        }
        openSignIn = signIn
        defer { if openSignIn == signIn { openSignIn = nil } }
        return try await signIn.value
    }

    /// Silent renewal from the Keychain cache; nil when MSAL needs the user or has no cached account.
    private func silent(scopes: [String], tenantId: String?) async throws -> MSALResult? {
        guard let id = homeAccountId, let account = try? application.account(forIdentifier: id) else { return nil }
        let parameters = MSALSilentTokenParameters(scopes: scopes, account: account)
        if let tenantId {
            parameters.authority = try MSALAADAuthority(url: URL(string: "https://login.microsoftonline.com/\(tenantId)")!)
        }
        do {
            return try await withCheckedThrowingContinuation { continuation in
                application.acquireTokenSilent(with: parameters) { result, error in
                    Self.resume(continuation, result, error)
                }
            }
        } catch TokenError.interactionRequired {
            return nil
        }
    }

    /// Accounts load at the same time: the sign-in window of one waits for the other's to close.
    private static let signInGate = SerialGate()

    private func interactive(scopes: [String], extraScopes: [String], tenantId: String?, claims: String?,
                             prompt: MSALPromptType) async throws -> MSALResult {
        let asked = homeAccountId
        return try await Self.signInGate.run {
            // While another window was open: the account was removed, or its own window already gave what is needed.
            guard homeAccountId == asked || asked == nil else { throw TokenError.cancelled }
            // Any error of this silent try leaves the window as the way to sign in.
            if asked != nil, claims == nil, prompt == .default,
               let result = try? await silent(scopes: scopes, tenantId: tenantId) { return result }
            return try await self.present(scopes: scopes, extraScopes: extraScopes, tenantId: tenantId, claims: claims, prompt: prompt)
        }
    }

    private func present(scopes: [String], extraScopes: [String], tenantId: String?, claims: String?,
                         prompt: MSALPromptType) async throws -> MSALResult {
        #if os(iOS)
        let anchor = try Self.presentationController()
        #else
        let anchor = Self.presentationController()
        #endif
        let webview = MSALWebviewParameters(authPresentationViewController: anchor)
        let parameters = MSALInteractiveTokenParameters(scopes: scopes, webviewParameters: webview)
        parameters.promptType = prompt
        if !extraScopes.isEmpty { parameters.extraScopesToConsent = extraScopes }
        if let claims {
            var parseError: NSError?
            let request = MSALClaimsRequest(jsonString: claims, error: &parseError)
            if let parseError { throw TokenError.failed(String(localized: "Invalid claims challenge: \(parseError.localizedDescription)")) }
            parameters.claimsRequest = request
        }
        if let tenantId {
            parameters.authority = try MSALAADAuthority(url: URL(string: "https://login.microsoftonline.com/\(tenantId)")!)
        }
        if let id = homeAccountId, let account = try? application.account(forIdentifier: id) {
            parameters.account = account
        }
        #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        #endif
        return try await withCheckedThrowingContinuation { continuation in
            application.acquireToken(with: parameters) { result, error in
                Self.resume(continuation, result, error)
            }
        }
    }

    private nonisolated static func resume(_ continuation: CheckedContinuation<MSALResult, Error>,
                                           _ result: MSALResult?, _ error: Error?) {
        if let result {
            continuation.resume(returning: result)
        } else {
            continuation.resume(throwing: map(error))
        }
    }

    nonisolated static func map(_ error: Error?) -> TokenError {
        guard let nsError = error as NSError? else { return .failed(String(localized: "Unknown MSAL error")) }
        let description = (nsError.userInfo[MSALErrorDescriptionKey] as? String) ?? nsError.localizedDescription
        // AADSTS65001: consent missing; AADSTS90094 / 90095: admin consent required.
        if description.contains("AADSTS65001") || description.contains("AADSTS90094") || description.contains("AADSTS90095") {
            return .consentRequired
        }
        if nsError.domain == MSALErrorDomain {
            switch MSALError(rawValue: nsError.code) {
            case .userCanceled: return .cancelled
            case .interactionRequired: return .interactionRequired(claims: nil)
            #if os(iOS)
            // Conditional Access "Require app protection policy": needs the Intune App SDK, which AzPim does not
            // ship (PLAN › Version 2.0, step 6). A clear message instead of Microsoft's raw error.
            case .serverProtectionPoliciesRequired:
                return .failed(String(localized: "Your organization requires app protection for this app. Ask IT."))
            #endif
            default: break
            }
        }
        return .failed(description)
    }

    #if os(iOS)
    /// MSAL presents its web view (or hands over to Microsoft Authenticator) from the topmost view controller of the
    /// key window: the root one would be refused while a SwiftUI sheet is up.
    private static func presentationController() throws -> UIViewController {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        guard var controller = window?.rootViewController else {
            throw TokenError.failed(String(localized: "AzPim has no window to show the Microsoft sign-in."))
        }
        while let presented = controller.presentedViewController, !presented.isBeingDismissed { controller = presented }
        return controller
    }
    #else
    /// MSAL needs a view controller to present its web view; use the key window's or a transient one.
    private static func presentationController() -> NSViewController {
        if let controller = NSApp.keyWindow?.contentViewController { return controller }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 640),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = String(localized: "Sign in — AzPim")
        window.isReleasedWhenClosed = false
        let controller = NSViewController()
        controller.view = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentViewController = controller
        window.center()
        window.makeKeyAndOrderFront(nil)
        return controller
    }
    #endif
}
