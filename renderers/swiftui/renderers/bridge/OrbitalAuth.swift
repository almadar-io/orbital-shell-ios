import Foundation
import Security

/// Where the app's identity provider lives. Declared by the build (Info.plist keys fed from the
/// `ORBITAL_FIREBASE_*` / `ORBITAL_AUTH_EMULATOR_HOST` build settings); nothing is inferred.
struct OrbitalAuthConfig: Equatable {
    let apiKey: String
    let projectId: String
    let emulatorHost: String?

    var identityToolkitBase: String {
        emulatorHost.map { "http://\($0)/identitytoolkit.googleapis.com/v1" } ?? "https://identitytoolkit.googleapis.com/v1"
    }

    var secureTokenBase: String {
        emulatorHost.map { "http://\($0)/securetoken.googleapis.com/v1" } ?? "https://securetoken.googleapis.com/v1"
    }

    /// `nil` when the build declares no provider (the sign-in view then says so; requests stay anonymous).
    /// `emulatorOverride` is the DEBUG launch override and takes precedence over the Info.plist host.
    static func declared(info: [String: AnyCodable], emulatorOverride: String?) -> OrbitalAuthConfig? {
        guard let apiKey = info["OrbitalFirebaseApiKey"]?.stringValue, !apiKey.isEmpty,
              let projectId = info["OrbitalFirebaseProjectId"]?.stringValue, !projectId.isEmpty else { return nil }
        let declaredHost = info["OrbitalAuthEmulatorHost"]?.stringValue
        let host = [emulatorOverride, declaredHost].compactMap { $0 }.first { !$0.isEmpty }
        return OrbitalAuthConfig(apiKey: apiKey, projectId: projectId, emulatorHost: host)
    }
}

/// The publisher's `/__/auth.json` when the app signs in on our own issuer.
struct OrbitalIssuerConfig: Equatable {
    let issuer: String
    let app: String
    let googleClientId: String

    var origin: String { issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer }
}

/// What `<app origin>/__/auth.json` selects: a 200 is the issuer, a 404 is Firebase; anything else is an error, never a fallback.
enum OrbitalAuthDeclaration: Equatable {
    case issuer(OrbitalIssuerConfig)
    case firebase

    static func read(appOrigin: String, transport: AuthTransport) async throws -> OrbitalAuthDeclaration {
        let trimmed = appOrigin.hasSuffix("/") ? String(appOrigin.dropLast()) : appOrigin
        guard let url = URL(string: "\(trimmed)/__/auth.json") else { throw OrbitalAuthError.malformedResponse("url") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let (data, status) = try await transport.send(request)
        if status == 404 { return .firebase }
        guard (200..<300).contains(status) else { throw OrbitalAuthError.provider("auth/internal-error") }
        guard let parsed = try? JSONDecoder().decode(AnyCodable.self, from: data), parsed.dictValue != nil else {
            throw OrbitalAuthError.malformedResponse("/__/auth.json is not a JSON object")
        }
        func field(_ name: String) throws -> String {
            guard let value = parsed[name]?.stringValue, !value.isEmpty else { throw OrbitalAuthError.malformedResponse("/__/auth.json has no \(name)") }
            return value
        }
        return .issuer(OrbitalIssuerConfig(issuer: try field("issuer"), app: try field("app"), googleClientId: try field("googleClientId")))
    }
}

struct OrbitalAuthSession: Codable, Equatable {
    let idToken: String
    let refreshToken: String
    let expiresAt: Date
    let uid: String
}

enum OrbitalAuthError: LocalizedError, Equatable {
    case notConfigured
    case provider(String)
    case malformedResponse(String)
    case notSignedIn

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Sign-in is not configured for this build"
        case .provider(let message): return message
        case .malformedResponse(let what): return "Unexpected sign-in response: \(what)"
        case .notSignedIn: return "Not signed in"
        }
    }
}

protocol AuthTransport {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}

struct URLSessionAuthTransport: AuthTransport {
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }
}

protocol AuthSessionStore {
    func read() -> Data?
    func write(_ data: Data) throws
    func delete()
}

/// The session lives in the iOS Keychain, readable only after first unlock and never synced off the device.
struct KeychainSessionStore: AuthSessionStore {
    let service: String
    private let account = "orbital-auth-session"

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    func read() -> Data? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    func write(_ data: Data) throws {
        delete()
        var request = query
        request[kSecValueData as String] = data
        request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(request as CFDictionary, nil)
        guard status == errSecSuccess else { throw OrbitalAuthError.provider("Keychain write failed (\(status))") }
    }

    func delete() {
        SecItemDelete(query as CFDictionary)
    }
}

/// Native sign-in against the provider's REST API (Firebase Identity Toolkit and Secure Token, or our
/// issuer), the platform twin of `@almadar/shell-browser/auth`. It performs the provider call, holds the
/// session and reports each change; it never routes, hides or gates anything from auth state.
/// With a build-declared `appOrigin` the provider is what `<appOrigin>/__/auth.json` declares, and every
/// provider call waits for that answer; a failed read refuses sign-in rather than falling back.
final class OrbitalAuth: @unchecked Sendable {
    private let config: OrbitalAuthConfig?
    private var issuer: OrbitalIssuerConfig?
    private var declaration: Task<Result<OrbitalIssuerConfig?, OrbitalAuthError>, Never>?
    private let transport: AuthTransport
    private let store: AuthSessionStore
    private let now: () -> Date
    private let sleep: (TimeInterval) async throws -> Void
    private let lock = NSLock()
    private var refreshTask: Task<Void, Never>?
    private var current: OrbitalAuthSession?

    var session: OrbitalAuthSession? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// Fired after every change of the session: sign-in, refresh, restore, sign-out (`nil`).
    var onChange: ((OrbitalAuthSession?) -> Void)?

    init(config: OrbitalAuthConfig?, transport: AuthTransport = URLSessionAuthTransport(), store: AuthSessionStore, now: @escaping () -> Date = Date.init,
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
         issuer: OrbitalIssuerConfig? = nil, appOrigin: String? = nil) {
        self.config = config
        self.issuer = issuer
        self.transport = transport
        self.store = store
        self.now = now
        self.sleep = sleep
        guard let appOrigin = appOrigin, !appOrigin.isEmpty, issuer == nil else { return }
        declaration = Task { [weak self, transport] in
            let result: Result<OrbitalIssuerConfig?, OrbitalAuthError>
            do {
                switch try await OrbitalAuthDeclaration.read(appOrigin: appOrigin, transport: transport) {
                case .issuer(let declared): result = .success(declared)
                case .firebase: result = .success(nil)
                }
            } catch let failure as OrbitalAuthError {
                result = .failure(failure)
            } catch {
                result = .failure(.provider("auth/network-request-failed"))
            }
            if case .success(let declared) = result { self?.setIssuer(declared) }
            return result
        }
    }

    private func setIssuer(_ declared: OrbitalIssuerConfig?) {
        lock.lock()
        issuer = declared
        lock.unlock()
    }

    var isConfigured: Bool {
        lock.lock()
        defer { lock.unlock() }
        return config != nil || issuer != nil
    }

    /// The issuer this host signs in on, once `/__/auth.json` has answered (`nil` is Firebase); a failed read throws.
    func declaredIssuer() async throws -> OrbitalIssuerConfig? {
        if let declaration = declaration { return try await declaration.value.get() }
        lock.lock()
        defer { lock.unlock() }
        return issuer
    }

    func loadStoredSession() {
        guard let data = store.read(), let stored = try? JSONDecoder().decode(OrbitalAuthSession.self, from: data) else { return }
        adopt(stored, persist: false)
    }

    func signIn(email: String, password: String) async throws {
        if let issuer = try await declaredIssuer() {
            try await issuerSession(issuer, "/v1/password/sign-in", ["app": .string(issuer.app), "email": .string(email), "password": .string(password)])
            return
        }
        let config = try requireConfig()
        let body = AnyCodable.dict(["email": .string(email), "password": .string(password), "returnSecureToken": .bool(true)])
        let reply = try await post("\(config.identityToolkitBase)/accounts:signInWithPassword?key=\(config.apiKey)", body)
        adopt(try Self.session(fromSignInReply: reply, now: now()), persist: true)
    }

    func signUp(email: String, password: String, name: String? = nil) async throws {
        let issuer = try await requireIssuer()
        var body: [String: AnyCodable] = ["app": .string(issuer.app), "email": .string(email), "password": .string(password)]
        if let name = name { body["name"] = .string(name) }
        try await issuerSession(issuer, "/v1/password/sign-up", body)
    }

    /// `googleIdToken` is the Google ID token the native Google sign-in yielded.
    func signIn(googleIdToken: String) async throws {
        let issuer = try await requireIssuer()
        try await issuerSession(issuer, "/v1/google", ["app": .string(issuer.app), "idToken": .string(googleIdToken)])
    }

    func sendSignInLink(email: String, continueUrl: String) async throws {
        let issuer = try await requireIssuer()
        _ = try await issuerPost(issuer, "/v1/link/send", ["app": .string(issuer.app), "email": .string(email), "continueUrl": .string(continueUrl)])
    }

    func signIn(email: String, linkCode: String) async throws {
        let issuer = try await requireIssuer()
        try await issuerSession(issuer, "/v1/link/complete", ["app": .string(issuer.app), "email": .string(email), "code": .string(linkCode)])
    }

    func completePasswordSet(email: String, code: String, password: String) async throws {
        let issuer = try await requireIssuer()
        try await issuerSession(issuer, "/v1/password/set", ["app": .string(issuer.app), "email": .string(email), "code": .string(code), "password": .string(password)])
    }

    func signIn(customToken: String) async throws {
        if try await declaredIssuer() != nil { throw OrbitalAuthError.provider("auth/operation-not-allowed") }
        let config = try requireConfig()
        let body = AnyCodable.dict(["token": .string(customToken), "returnSecureToken": .bool(true)])
        let reply = try await post("\(config.identityToolkitBase)/accounts:signInWithCustomToken?key=\(config.apiKey)", body)
        adopt(try Self.session(fromSignInReply: reply, now: now()), persist: true)
    }

    /// Refreshes the ID token when fewer than `margin` seconds remain.
    func refreshIfNeeded(margin: TimeInterval = 60) async throws {
        guard let held = session, held.expiresAt.timeIntervalSince(now()) <= margin else { return }
        if let issuer = try await declaredIssuer() {
            try await issuerSession(issuer, "/v1/refresh", ["app": .string(issuer.app), "refreshToken": .string(held.refreshToken)])
            return
        }
        let config = try requireConfig()
        let body = AnyCodable.dict(["grant_type": .string("refresh_token"), "refresh_token": .string(held.refreshToken)])
        let reply = try await post("\(config.secureTokenBase)/token?key=\(config.apiKey)", body)
        guard let idToken = reply["id_token"]?.stringValue, let refreshToken = reply["refresh_token"]?.stringValue,
              let expiresIn = reply["expires_in"]?.doubleValue else { throw OrbitalAuthError.malformedResponse("token refresh") }
        let uid = try Self.claims(ofIdToken: idToken)["sub"]?.stringValue ?? held.uid
        adopt(OrbitalAuthSession(idToken: idToken, refreshToken: refreshToken, expiresAt: now().addingTimeInterval(expiresIn), uid: uid), persist: true)
    }

    /// Signs out locally, then revokes the refresh token at the issuer; the local sign-out stands even when the revocation fails.
    func revokeAndSignOut() async throws {
        let held = session
        signOut()
        if let held = held, let issuer = try await declaredIssuer() {
            do { _ = try await issuerPost(issuer, "/v1/sign-out", ["refreshToken": .string(held.refreshToken)]) } catch let failure as IssuerRejection { throw OrbitalAuthError.provider(failure.code) }
        }
    }

    func signOut() {
        lock.lock()
        refreshTask?.cancel()
        refreshTask = nil
        current = nil
        lock.unlock()
        store.delete()
        onChange?(nil)
    }

    private func requireIssuer() async throws -> OrbitalIssuerConfig {
        guard let issuer = try await declaredIssuer() else { throw OrbitalAuthError.notConfigured }
        return issuer
    }

    private struct IssuerRejection: Error {
        let code: String
        let status: Int
    }

    private static let issuerErrorCodes: [String: String] = [
        "wrong-credentials": "auth/invalid-credential",
        "password-reset-required": "auth/password-reset-required",
        "email-taken": "auth/email-already-in-use",
        "invalid-refresh-token": "auth/invalid-refresh-token",
    ]

    private func issuerSession(_ issuer: OrbitalIssuerConfig, _ path: String, _ body: [String: AnyCodable]) async throws {
        do {
            let reply = try await issuerPost(issuer, path, body)
            adopt(try Self.session(fromSignInReply: reply, now: now()), persist: true)
        } catch let failure as IssuerRejection {
            if path == "/v1/refresh" && failure.status == 401 { signOut() }
            throw OrbitalAuthError.provider(failure.code)
        }
    }

    private func issuerPost(_ issuer: OrbitalIssuerConfig, _ path: String, _ body: [String: AnyCodable]) async throws -> AnyCodable {
        guard let url = URL(string: "\(issuer.origin)\(path)") else { throw OrbitalAuthError.malformedResponse("url") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(AnyCodable.dict(body))
        let data: Data
        let status: Int
        do { (data, status) = try await transport.send(request) } catch { throw OrbitalAuthError.provider("auth/network-request-failed") }
        let reply = try? JSONDecoder().decode(AnyCodable.self, from: data)
        guard (200..<300).contains(status) else {
            let name = reply?["error"]?.stringValue ?? "status-\(status)"
            let linkStep = path == "/v1/link/complete" || path == "/v1/password/set"
            let code = Self.issuerErrorCodes[name] ?? (linkStep && status < 500 ? "auth/invalid-action-code" : status >= 500 ? "auth/internal-error" : "auth/\(name)")
            throw IssuerRejection(code: code, status: status)
        }
        guard let reply = reply else { throw OrbitalAuthError.malformedResponse("non-JSON body (\(status))") }
        return reply
    }

    private func requireConfig() throws -> OrbitalAuthConfig {
        guard let config = config else { throw OrbitalAuthError.notConfigured }
        return config
    }

    private func adopt(_ next: OrbitalAuthSession, persist: Bool) {
        if persist, let data = try? JSONEncoder().encode(next) { try? store.write(data) }
        let wait = max(next.expiresAt.timeIntervalSince(now()) - 60, 0)
        lock.lock()
        current = next
        refreshTask?.cancel()
        refreshTask = Task { [weak self, sleep] in
            do { try await sleep(wait) } catch { return }
            try? await self?.refreshIfNeeded()
        }
        lock.unlock()
        onChange?(next)
    }

    private func post(_ urlString: String, _ body: AnyCodable) async throws -> AnyCodable {
        guard let url = URL(string: urlString) else { throw OrbitalAuthError.malformedResponse("url") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, status) = try await transport.send(request)
        guard let reply = try? JSONDecoder().decode(AnyCodable.self, from: data) else {
            throw OrbitalAuthError.malformedResponse("non-JSON body (\(status))")
        }
        guard (200..<300).contains(status) else {
            throw OrbitalAuthError.provider(reply["error"]?["message"]?.stringValue ?? "sign-in failed (\(status))")
        }
        return reply
    }

    private static func session(fromSignInReply reply: AnyCodable, now: Date) throws -> OrbitalAuthSession {
        guard let idToken = reply["idToken"]?.stringValue, let refreshToken = reply["refreshToken"]?.stringValue,
              let expiresIn = reply["expiresIn"]?.doubleValue else { throw OrbitalAuthError.malformedResponse("sign-in") }
        guard let uid = try claims(ofIdToken: idToken)["sub"]?.stringValue else { throw OrbitalAuthError.malformedResponse("id token has no subject") }
        return OrbitalAuthSession(idToken: idToken, refreshToken: refreshToken, expiresAt: now.addingTimeInterval(expiresIn), uid: uid)
    }

    /// The ID token's payload claims. The server verifies the token; the client only reads it, as the web does.
    nonisolated static func claims(ofIdToken idToken: String) throws -> [String: AnyCodable] {
        let parts = idToken.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw OrbitalAuthError.malformedResponse("id token is not a JWT") }
        var encoded = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while encoded.count % 4 != 0 { encoded.append("=") }
        guard let data = Data(base64Encoded: encoded), let payload = try? JSONDecoder().decode(AnyCodable.self, from: data),
              let claims = payload.dictValue else { throw OrbitalAuthError.malformedResponse("id token payload") }
        return claims
    }
}

protocol BearerSink: AnyObject {
    func setAuthToken(_ token: String?)
}

/// Applies a session to the `Authorization: Bearer` plumbing every request reads. The host passes the
/// credential through as data and never names a viewer; the server verifies it and binds the identity
/// (EXEC-IDENTITY-4). It only reports whether the signed-in identity changed; what an identity change
/// repaints is the host's call, never inferred here.
final class OrbitalSessionBinding {
    private let api: BearerSink
    private var uid: String?

    init(api: BearerSink) {
        self.api = api
    }

    @discardableResult
    func apply(_ session: OrbitalAuthSession?) -> Bool {
        api.setAuthToken(session?.idToken)
        let changed = uid != session?.uid
        uid = session?.uid
        return changed
    }
}
