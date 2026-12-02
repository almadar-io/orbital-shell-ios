import Foundation
import XCTest
@testable import __APP_MODULE__

final class FakeAuthTransport: AuthTransport {
    struct Reply { let status: Int; let body: String }
    var replies: [Reply] = []
    private(set) var requests: [URLRequest] = []

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        requests.append(request)
        let reply = replies.removeFirst()
        return (Data(reply.body.utf8), reply.status)
    }
}

final class MemoryStore: AuthSessionStore {
    var data: Data?
    func read() -> Data? { data }
    func write(_ data: Data) throws { self.data = data }
    func delete() { data = nil }
}

func jwt(_ claims: String) -> String {
    let payload = Data(claims.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    return "e30.\(payload).sig"
}

final class OrbitalAuthTests: XCTestCase {
    private let emulator = OrbitalAuthConfig(apiKey: "k", projectId: "demo-app", emulatorHost: "127.0.0.1:9099")
    private let production = OrbitalAuthConfig(apiKey: "k", projectId: "app", emulatorHost: nil)
    private let epoch = Date(timeIntervalSince1970: 1_000_000)

    private func signInReply(token: String, expiresIn: Int = 3600) -> FakeAuthTransport.Reply {
        .init(status: 200, body: "{\"idToken\":\"\(token)\",\"refreshToken\":\"r1\",\"expiresIn\":\"\(expiresIn)\"}")
    }

    private let never: (TimeInterval) async throws -> Void = { _ in try await Task.sleep(nanoseconds: UInt64.max) }

    private func auth(_ config: OrbitalAuthConfig?, _ transport: FakeAuthTransport, _ store: MemoryStore = MemoryStore(),
                      now: (() -> Date)? = nil, sleep: ((TimeInterval) async throws -> Void)? = nil) -> OrbitalAuth {
        OrbitalAuth(config: config, transport: transport, store: store, now: now ?? { self.epoch }, sleep: sleep ?? never)
    }

    func test_email_sign_in_posts_to_the_emulator_and_stores_the_session() async throws {
        let transport = FakeAuthTransport()
        transport.replies = [signInReply(token: jwt("{\"sub\":\"u1\"}"))]
        let store = MemoryStore()
        let sut = auth(emulator, transport, store)
        var seen: [OrbitalAuthSession?] = []
        sut.onChange = { seen.append($0) }

        try await sut.signIn(email: "a@b.c", password: "pw")

        XCTAssertEqual(transport.requests.first?.url?.absoluteString, "http://127.0.0.1:9099/identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=k")
        XCTAssertEqual(sut.session?.uid, "u1")
        XCTAssertEqual(sut.session?.expiresAt, epoch.addingTimeInterval(3600))
        XCTAssertNotNil(store.data)
        XCTAssertEqual(seen.count, 1)
    }

    func test_production_sign_in_uses_the_google_hosts_and_a_failure_stores_nothing() async {
        let transport = FakeAuthTransport()
        transport.replies = [.init(status: 400, body: "{\"error\":{\"code\":400,\"message\":\"INVALID_PASSWORD\"}}")]
        let store = MemoryStore()
        let sut = auth(production, transport, store)
        var changes = 0
        sut.onChange = { _ in changes += 1 }

        do {
            try await sut.signIn(email: "a@b.c", password: "bad")
            XCTFail("a provider rejection must throw")
        } catch {
            XCTAssertEqual(error as? OrbitalAuthError, .provider("INVALID_PASSWORD"))
        }

        XCTAssertEqual(transport.requests.first?.url?.host, "identitytoolkit.googleapis.com")
        XCTAssertNil(sut.session)
        XCTAssertNil(store.data)
        XCTAssertEqual(changes, 0)
    }

    func test_unconfigured_build_refuses_without_a_request() async {
        let transport = FakeAuthTransport()
        let sut = auth(nil, transport)
        XCTAssertFalse(sut.isConfigured)
        do {
            try await sut.signIn(email: "a@b.c", password: "pw")
            XCTFail("an unconfigured build must throw")
        } catch {
            XCTAssertEqual(error as? OrbitalAuthError, .notConfigured)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func test_custom_token_sign_in_adopts_the_session() async throws {
        let transport = FakeAuthTransport()
        transport.replies = [signInReply(token: jwt("{\"sub\":\"p-1\",\"role\":\"admin\"}"))]
        let sut = auth(emulator, transport)

        try await sut.signIn(customToken: "ct")

        XCTAssertTrue(transport.requests[0].url?.absoluteString.contains("accounts:signInWithCustomToken") == true)
        XCTAssertEqual(sut.session?.uid, "p-1")
    }

    func test_refresh_runs_only_when_the_token_is_near_expiry() async throws {
        let transport = FakeAuthTransport()
        transport.replies = [
            signInReply(token: jwt("{\"sub\":\"u1\"}"), expiresIn: 30),
            .init(status: 200, body: "{\"id_token\":\"\(jwt("{\"sub\":\"u1\"}"))\",\"refresh_token\":\"r2\",\"expires_in\":\"3600\"}"),
        ]
        let sut = auth(emulator, transport)
        try await sut.signIn(email: "a@b.c", password: "pw")

        try await sut.refreshIfNeeded()

        XCTAssertTrue(transport.requests[1].url?.absoluteString.contains("securetoken.googleapis.com/v1/token?key=k") == true)
        XCTAssertEqual(sut.session?.refreshToken, "r2")
        XCTAssertEqual(sut.session?.expiresAt, epoch.addingTimeInterval(3600))

        try await sut.refreshIfNeeded()
        XCTAssertEqual(transport.requests.count, 2, "a fresh token must not be refreshed again")
    }

    func test_a_session_schedules_its_refresh_a_minute_before_expiry_and_the_refresh_adopts_the_new_token() async throws {
        let transport = FakeAuthTransport()
        transport.replies = [
            signInReply(token: jwt("{\"sub\":\"u1\"}"), expiresIn: 3600),
            .init(status: 200, body: "{\"id_token\":\"\(jwt("{\"sub\":\"u1\"}"))\",\"refresh_token\":\"r2\",\"expires_in\":\"3600\"}"),
        ]
        var waits: [TimeInterval] = []
        var clock = epoch
        let refreshed = expectation(description: "refresh adopted")
        let sut = auth(emulator, transport, now: { clock }, sleep: {
            waits.append($0)
            if waits.count > 1 { try await Task.sleep(nanoseconds: UInt64.max) }
            clock = clock.addingTimeInterval($0)
        })
        sut.onChange = { if $0?.refreshToken == "r2" { refreshed.fulfill() } }

        try await sut.signIn(email: "a@b.c", password: "pw")
        await fulfillment(of: [refreshed], timeout: 2)

        XCTAssertEqual(waits.first, 3540)
        XCTAssertEqual(sut.session?.refreshToken, "r2")
    }

    func test_sign_out_clears_the_stored_session_and_reports_nil() async throws {
        let transport = FakeAuthTransport()
        transport.replies = [signInReply(token: jwt("{\"sub\":\"u1\"}"))]
        let store = MemoryStore()
        let sut = auth(emulator, transport, store)
        try await sut.signIn(email: "a@b.c", password: "pw")
        var last: OrbitalAuthSession?? = .none
        sut.onChange = { last = .some($0) }

        sut.signOut()

        XCTAssertNil(sut.session)
        XCTAssertNil(store.data)
        XCTAssertEqual(last, .some(nil))
    }

    func test_restore_adopts_the_stored_session_and_an_empty_store_restores_nothing() async throws {
        let transport = FakeAuthTransport()
        transport.replies = [signInReply(token: jwt("{\"sub\":\"u1\"}"))]
        let store = MemoryStore()
        try await auth(emulator, transport, store).signIn(email: "a@b.c", password: "pw")

        let restored = auth(emulator, FakeAuthTransport(), store)
        restored.loadStoredSession()
        XCTAssertEqual(restored.session?.uid, "u1")

        let empty = auth(emulator, FakeAuthTransport())
        empty.loadStoredSession()
        XCTAssertNil(empty.session)
    }

    private let issuerConfig = OrbitalIssuerConfig(issuer: "https://auth.example.io/", app: "kflow", googleClientId: "g")

    private func issuerReply(token: String, refresh: String = "r1", expiresIn: Int = 3600) -> FakeAuthTransport.Reply {
        .init(status: 200, body: "{\"idToken\":\"\(token)\",\"refreshToken\":\"\(refresh)\",\"expiresIn\":\(expiresIn),\"user\":{\"uid\":\"u1\"}}")
    }

    private func issuerAuth(_ transport: FakeAuthTransport, _ store: MemoryStore = MemoryStore()) -> OrbitalAuth {
        OrbitalAuth(config: nil, transport: transport, store: store, now: { self.epoch }, sleep: never, issuer: issuerConfig)
    }

    private func body(_ request: URLRequest) -> String { String(decoding: request.httpBody ?? Data(), as: UTF8.self) }

    private let declaration = FakeAuthTransport.Reply(status: 200, body: "{\"issuer\":\"https://auth.example.io\",\"app\":\"kflow\",\"googleClientId\":\"g\"}")

    private func declaredAuth(_ config: OrbitalAuthConfig?, _ transport: FakeAuthTransport, appOrigin: String?) -> OrbitalAuth {
        OrbitalAuth(config: config, transport: transport, store: MemoryStore(), now: { self.epoch }, sleep: never, appOrigin: appOrigin)
    }

    private func line(_ request: URLRequest) -> String { "\(request.httpMethod ?? "") \(request.url?.absoluteString ?? "")" }

    func test_a_declared_app_origin_whose_auth_json_answers_200_signs_in_on_the_issuer() async throws {
        let transport = FakeAuthTransport()
        transport.replies = [declaration, issuerReply(token: jwt("{\"sub\":\"u1\"}"))]
        let sut = declaredAuth(production, transport, appOrigin: "https://kflow.example.io/")
        try await sut.signIn(email: "a@b.c", password: "pw")
        XCTAssertEqual(transport.requests.map(line), ["GET https://kflow.example.io/__/auth.json", "POST https://auth.example.io/v1/password/sign-in"])
        let declared = try await sut.declaredIssuer()
        XCTAssertEqual(declared, OrbitalIssuerConfig(issuer: "https://auth.example.io", app: "kflow", googleClientId: "g"))
    }

    func test_control_a_declared_app_origin_whose_auth_json_answers_404_signs_in_on_firebase() async throws {
        let transport = FakeAuthTransport()
        transport.replies = [.init(status: 404, body: ""), signInReply(token: jwt("{\"sub\":\"u1\"}"))]
        let sut = declaredAuth(production, transport, appOrigin: "https://kflow.example.io")
        try await sut.signIn(email: "a@b.c", password: "pw")
        XCTAssertTrue(transport.requests[1].url!.absoluteString.hasPrefix("https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword"))
        let declared = try await sut.declaredIssuer()
        XCTAssertNil(declared)
    }

    func test_control_no_declared_app_origin_reads_no_declaration() async throws {
        let transport = FakeAuthTransport()
        transport.replies = [signInReply(token: jwt("{\"sub\":\"u1\"}"))]
        try await declaredAuth(production, transport, appOrigin: nil).signIn(email: "a@b.c", password: "pw")
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertTrue(transport.requests[0].url!.absoluteString.hasPrefix("https://identitytoolkit.googleapis.com/"))
    }

    func test_a_declaration_that_cannot_be_read_refuses_sign_in_and_never_falls_back_to_firebase() async throws {
        let transport = FakeAuthTransport()
        transport.replies = [.init(status: 500, body: "")]
        let sut = declaredAuth(production, transport, appOrigin: "https://kflow.example.io")
        do {
            try await sut.signIn(email: "a@b.c", password: "pw")
            XCTFail("a failed declaration must refuse sign-in")
        } catch let error as OrbitalAuthError {
            XCTAssertEqual(error, .provider("auth/internal-error"))
        }
        XCTAssertEqual(transport.requests.count, 1)
    }

    func test_a_build_with_no_firebase_config_is_configured_by_its_declared_issuer() async throws {
        let issuerTransport = FakeAuthTransport()
        issuerTransport.replies = [declaration]
        let issuerOnly = declaredAuth(nil, issuerTransport, appOrigin: "https://kflow.example.io")
        _ = try await issuerOnly.declaredIssuer()
        XCTAssertTrue(issuerOnly.isConfigured)
        let firebaseTransport = FakeAuthTransport()
        firebaseTransport.replies = [.init(status: 404, body: "")]
        let firebaseDeclared = declaredAuth(nil, firebaseTransport, appOrigin: "https://kflow.example.io")
        _ = try await firebaseDeclared.declaredIssuer()
        XCTAssertFalse(firebaseDeclared.isConfigured, "control: a 404 with no Firebase config leaves sign-in unconfigured")
    }

    func test_a_200_declaration_selects_the_issuer_and_a_404_selects_firebase() async throws {
        let ok = FakeAuthTransport()
        ok.replies = [.init(status: 200, body: "{\"issuer\":\"https://auth.example.io\",\"app\":\"kflow\",\"googleClientId\":\"g\"}")]
        let declared = try await OrbitalAuthDeclaration.read(appOrigin: "https://kflow.example.io/", transport: ok)
        XCTAssertEqual(declared, .issuer(OrbitalIssuerConfig(issuer: "https://auth.example.io", app: "kflow", googleClientId: "g")))
        XCTAssertEqual(ok.requests.first?.url?.absoluteString, "https://kflow.example.io/__/auth.json")

        let missing = FakeAuthTransport()
        missing.replies = [.init(status: 404, body: "")]
        let firebase = try await OrbitalAuthDeclaration.read(appOrigin: "https://kflow.example.io", transport: missing)
        XCTAssertEqual(firebase, .firebase)
    }

    func test_control_any_other_answer_or_a_malformed_declaration_is_an_error_not_a_fallback() async {
        let server = FakeAuthTransport()
        server.replies = [.init(status: 500, body: "")]
        do { _ = try await OrbitalAuthDeclaration.read(appOrigin: "https://a.io", transport: server); XCTFail("a 500 must throw") } catch {
            XCTAssertEqual(error as? OrbitalAuthError, .provider("auth/internal-error"))
        }
        let malformed = FakeAuthTransport()
        malformed.replies = [.init(status: 200, body: "{\"issuer\":\"https://auth.example.io\"}")]
        do { _ = try await OrbitalAuthDeclaration.read(appOrigin: "https://a.io", transport: malformed); XCTFail("a partial file must throw") } catch {
            XCTAssertEqual(error as? OrbitalAuthError, .malformedResponse("/__/auth.json has no app"))
        }
    }

    func test_a_google_id_token_is_posted_to_the_issuer_and_the_session_is_adopted() async throws {
        let transport = FakeAuthTransport()
        transport.replies = [issuerReply(token: jwt("{\"sub\":\"u1\"}"))]
        let store = MemoryStore()
        let sut = issuerAuth(transport, store)
        XCTAssertTrue(sut.isConfigured)

        try await sut.signIn(googleIdToken: "google-id-token")

        XCTAssertEqual(transport.requests.first?.url?.absoluteString, "https://auth.example.io/v1/google")
        XCTAssertTrue(body(transport.requests[0]).contains("\"idToken\":\"google-id-token\""))
        XCTAssertEqual(sut.session?.uid, "u1")
        XCTAssertNotNil(store.data)
    }

    func test_password_and_link_sign_in_reach_their_issuer_endpoints() async throws {
        let transport = FakeAuthTransport()
        let ok = issuerReply(token: jwt("{\"sub\":\"u1\"}"))
        transport.replies = [ok, .init(status: 200, body: "{\"sent\":true}"), ok, ok, ok]
        let sut = issuerAuth(transport)
        try await sut.signIn(email: "a@b.c", password: "pw")
        try await sut.sendSignInLink(email: "a@b.c", continueUrl: "https://kflow.example.io/")
        try await sut.signIn(email: "a@b.c", linkCode: "code1")
        try await sut.signUp(email: "a@b.c", password: "pw", name: "A")
        try await sut.completePasswordSet(email: "a@b.c", code: "code2", password: "pw2")
        XCTAssertEqual(transport.requests.map { $0.url?.path }, ["/v1/password/sign-in", "/v1/link/send", "/v1/link/complete", "/v1/password/sign-up", "/v1/password/set"])
    }

    func test_control_issuer_failures_carry_firebase_shaped_codes_and_store_nothing() async {
        let transport = FakeAuthTransport()
        transport.replies = [
            .init(status: 401, body: "{\"error\":\"wrong-credentials\"}"),
            .init(status: 403, body: "{\"error\":\"password-reset-required\"}"),
            .init(status: 409, body: "{\"error\":\"email-taken\"}"),
            .init(status: 400, body: "{\"error\":\"nope\"}"),
        ]
        let store = MemoryStore()
        let sut = issuerAuth(transport, store)
        func code(_ block: () async throws -> Void) async -> OrbitalAuthError? {
            do { try await block(); return nil } catch { return error as? OrbitalAuthError }
        }
        let a = await code { try await sut.signIn(email: "a@b.c", password: "x") }
        let b = await code { try await sut.signIn(email: "a@b.c", password: "x") }
        let c = await code { try await sut.signUp(email: "a@b.c", password: "x") }
        let d = await code { try await sut.signIn(email: "a@b.c", linkCode: "bad") }
        XCTAssertEqual(a, .provider("auth/invalid-credential"))
        XCTAssertEqual(b, .provider("auth/password-reset-required"))
        XCTAssertEqual(c, .provider("auth/email-already-in-use"))
        XCTAssertEqual(d, .provider("auth/invalid-action-code"))
        XCTAssertNil(store.data)
    }

    func test_the_issuer_refresh_rotates_the_pair_and_a_401_signs_the_user_out() async throws {
        let transport = FakeAuthTransport()
        transport.replies = [issuerReply(token: jwt("{\"sub\":\"u1\"}"), expiresIn: 30), issuerReply(token: jwt("{\"sub\":\"u1\"}"), refresh: "r2")]
        let sut = issuerAuth(transport)
        try await sut.signIn(email: "a@b.c", password: "pw")
        try await sut.refreshIfNeeded()
        XCTAssertEqual(transport.requests[1].url?.absoluteString, "https://auth.example.io/v1/refresh")
        XCTAssertTrue(body(transport.requests[1]).contains("\"refreshToken\":\"r1\""))
        XCTAssertEqual(sut.session?.refreshToken, "r2")

        let expiring = FakeAuthTransport()
        expiring.replies = [issuerReply(token: jwt("{\"sub\":\"u1\"}"), expiresIn: 30), .init(status: 401, body: "{\"error\":\"invalid-refresh-token\"}")]
        let store = MemoryStore()
        let out = issuerAuth(expiring, store)
        try await out.signIn(email: "a@b.c", password: "pw")
        do { try await out.refreshIfNeeded(); XCTFail("a revoked refresh token must throw") } catch {
            XCTAssertEqual(error as? OrbitalAuthError, .provider("auth/invalid-refresh-token"))
        }
        XCTAssertNil(out.session)
        XCTAssertNil(store.data)
    }

    func test_the_issuer_does_not_offer_custom_tokens() async {
        let transport = FakeAuthTransport()
        do { try await issuerAuth(transport).signIn(customToken: "ct"); XCTFail("must throw") } catch {
            XCTAssertEqual(error as? OrbitalAuthError, .provider("auth/operation-not-allowed"))
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func test_config_needs_key_and_project_and_the_debug_override_wins() {
        let info: [String: AnyCodable] = ["OrbitalFirebaseApiKey": .string("k"), "OrbitalFirebaseProjectId": .string("p"), "OrbitalAuthEmulatorHost": .string("plist:9099")]
        XCTAssertEqual(OrbitalAuthConfig.declared(info: info, emulatorOverride: "env:9099")?.emulatorHost, "env:9099")
        XCTAssertEqual(OrbitalAuthConfig.declared(info: info, emulatorOverride: nil)?.emulatorHost, "plist:9099")
        XCTAssertNil(OrbitalAuthConfig.declared(info: ["OrbitalFirebaseApiKey": .string(""), "OrbitalFirebaseProjectId": .string("p")], emulatorOverride: nil))
        XCTAssertNil(OrbitalAuthConfig.declared(info: ["OrbitalFirebaseApiKey": .string("k")], emulatorOverride: nil))
        XCTAssertNil(OrbitalAuthConfig.declared(info: ["OrbitalFirebaseApiKey": .string("k"), "OrbitalFirebaseProjectId": .string("p")], emulatorOverride: nil)?.emulatorHost)
    }
}

final class RecordingApi: BearerSink {
    var tokens: [String?] = []
    func setAuthToken(_ token: String?) { tokens.append(token) }
}

final class OrbitalSessionBindingTests: XCTestCase {
    private func session(_ uid: String, token: String? = nil) -> OrbitalAuthSession {
        OrbitalAuthSession(idToken: token ?? jwt("{\"sub\":\"\(uid)\",\"role\":\"admin\"}"), refreshToken: "r", expiresAt: Date(timeIntervalSince1970: 2_000_000), uid: uid)
    }

    func test_a_session_attaches_its_token_and_sign_out_clears_it() {
        let api = RecordingApi()
        let binding = OrbitalSessionBinding(api: api)
        let signedIn = session("u1")

        XCTAssertTrue(binding.apply(signedIn))
        XCTAssertEqual(api.tokens, [signedIn.idToken])

        XCTAssertTrue(binding.apply(nil))
        XCTAssertEqual(api.tokens.last ?? "unset", nil)
    }

    func test_a_refresh_of_the_same_identity_is_not_an_identity_change() {
        let binding = OrbitalSessionBinding(api: RecordingApi())
        XCTAssertTrue(binding.apply(session("u1")))
        XCTAssertFalse(binding.apply(session("u1", token: jwt("{\"sub\":\"u1\",\"iat\":2}"))))
        XCTAssertTrue(binding.apply(session("u2")))
    }

    func test_signing_out_when_nobody_is_signed_in_changes_nothing() {
        XCTAssertFalse(OrbitalSessionBinding(api: RecordingApi()).apply(nil))
    }
}
