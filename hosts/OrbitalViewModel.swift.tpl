import Foundation
import SwiftUI
import Combine
import os

class OrbitalViewModel: ObservableObject {
    @Published var states: [String: String] = [:]
    /// Per-trait `main`-slot render output, keyed by SOURCE trait — resolves
    /// `@trait.X` (mirrors `ClientCore.trait_content`). The page body reads
    /// `traitContent[pageTrait]`; peer traits that render only to an overlay
    /// slot are still indexed here so a splice can reach them.
    @Published var traitContent: [String: AnyCodable] = [:]
    /// Bumped on every fold.
    @Published private(set) var paintGeneration: UInt64 = 0

    /// Predicted skeletons (`AwaitRenders`) of round trips that have outlasted the theme's busy
    /// delay: by the trait that will render `main`, and by any other slot name.
    @Published private(set) var awaitingMain: [String: AwaitRender] = [:]
    @Published private(set) var awaitingSlots: [String: AwaitRender] = [:]
    /// Inputs still awaiting their legs, and the predictions each raised once the busy delay passed.
    private var awaitingPending: Set<UInt64> = []
    private var awaitingRaised: [UInt64: [AwaitRender]] = [:]
    /// `traitContent`, with a `skeleton` node for an awaiting trait that has not rendered yet.
    var contentWithAwaiting: [String: AnyCodable] {
        var content = traitContent.mapValues(paintedRowSets)
        for (name, render) in awaitingMain where content[name] == nil {
            content[name] = .dict(["type": .string("skeleton"), "spec": render.skeleton])
        }
        return content
    }
    /// `value` with every row-set marker replaced by the rows the kernel's one resolver answers now, re-checked
    /// for the signed-in viewer (EXEC-RENDER-3). A rows-changed repaint re-applies the render and lands here again.
    /// A reference the kernel cannot resolve paints that slot as an `error-state` node carrying the typed failure.
    private func paintedRowSets(_ value: AnyCodable) -> AnyCodable {
        guard let kernel else { return value }
        do { return try kernel.resolvingRowSets(value) }
        catch { return .dict(["type": .string("error-state"), "message": .string(String(describing: error))]) }
    }
    /// `uiSlots`, with a `skeleton` node in an awaiting slot that is still empty.
    var slotsWithAwaiting: [String: AnyCodable] {
        var slots = uiSlots.mapValues(paintedRowSets)
        for (slot, render) in awaitingSlots where slots[slot] == nil {
            slots[slot] = .dict(["type": .string("skeleton"), "spec": render.skeleton])
        }
        return slots
    }
    /// `mainOrder`, then awaiting `main` traits that have not rendered yet.
    var mainOrderWithAwaiting: [String] {
        mainOrder + awaitingMain.keys.filter { !mainOrder.contains($0) && traitContent[$0] == nil && !Self.embeddedTraits.contains($0) }.sorted()
    }
    /// Traits whose `main`-slot render-ui is live, in first-write order (a re-render keeps
    /// its position, a clear removes only that trait). A page stacks its bound traits found
    /// here, mirroring `useUISlots.aggregateSlot`; `traitContent` also indexes overlay-only peers.
    @Published var mainOrder: [String] = []
    /// The trait that most recently wrote `main` (cleared when that trait clears).
    @Published var lastMainWriter: String?
    /// Non-main slots only (`modal`/`drawer`/`toast`/…) — a `main`-role
    /// render-ui is NEVER stored here, see `traitContent`.
    @Published var uiSlots: [String: AnyCodable] = [:]
    @Published var entityData: [String: [AnyCodable]] = [:]
    @Published var fields: [String: AnyCodable] = [:]
    /// The kernel's frames as last painted, with the version they are at (EXEC-DIST-7); `fields` mirrors them by frame key.
    private var frameView = KernelFrameView()
    @Published var navigationPath: NavigationPath = NavigationPath() {
        didSet { syncRoute() }
    }
    /// The page at the root of the NavigationStack; every other page is pushed onto `navigationPath`.
    @Published var rootRoute: String = OrbitalViewModel.startRoute
    @Published var alertMessage: String?
    /// The signed-in session (`OrbitalAuth`), or nil while signed out.
    @Published var session: OrbitalAuthSession?
    // set by the kernel snapshot (wave B7)
    @Published var theme: AlmadarTheme = .fallback
    /// The kernel-resolved mode of `theme` (`resolvedMode` of the web `useTheme()` context).
    @Published private(set) var themeIsDark: Bool = false
    /// The kernel's `canvasTheme` (orbital-core `canvas_theme`): what the Rust-drawn canvases paint with.
    @Published private(set) var canvasTheme: AnyCodable?
    /// The kernel's resolved `motion` (orbital-core `resolve_motion`): what entries and surfaces animate.
    @Published private(set) var motion: AnyCodable?
    /// False until the in-app kernel has loaded `resolved_schema.json` and
    /// mounted (B7) — the app root shows a loading state until this flips.
    @Published var isReady: Bool = false

    /// Owns the in-process `RuntimeKernel` (`orbital-ffi`, B5/B7) — every
    /// dispatch runs through this handle, never a direct HTTP call.
    private var kernel: OrbitalKernel?
    private let api: OrbitalAPI
    let auth: OrbitalAuth
    private lazy var sessionBinding = OrbitalSessionBinding(api: api)
    /// Per-launch id, the live-broadcast origin-exclusion key — mirrors the
    /// web bridge's `crypto.randomUUID()` (`useOrbitalBridge.ts`).
    private let clientId = UUID().uuidString
    private var didStart = false
    private var didInitAllTraits = false
    /// The traits this page has entered on the port, in entry order; a new identity is a new mount key.
    private var enteredTraits: [String] = []
    private var mountGeneration = 0
    private var mountKey: String { "app#\(mountGeneration)" }
    private var feedStream: LiveFeedStream?
    private var isForeground = false
    /// What each posted input was, for its failure notice only.
    private var posted: [UInt64: String] = [:]
    /// The wake the port last named; replaced by every `nextWake`.
    private var wake: DispatchWorkItem?
    private let kernelRuns = DispatchQueue(label: "orbital.kernel.run", qos: .userInitiated, attributes: .concurrent)

    private static let traitsWithInit: [String] = __TRAITS_WITH_INIT__
    private static let gatedPageTraits: [String: [String]] = __GATED_PAGE_TRAITS__
    /// Viewer each gated trait was last INITed for: a new viewer re-INITs it (the web keys the page by viewer).
    private var gatedInitViewer: [String: String] = [:]
    /// A gated page that appeared before the kernel mounted; mounted right after `initAllTraits`.
    private var pendingGatedMount: (path: String, viewer: String)?
    private static let knownRoutes: [String] = __KNOWN_ROUTES__
    /// Traits embedded via `@trait.X` by a sibling: indexed in `traitContent` for the splice, never a `main` owner.
    static let embeddedTraits: Set<String> = __EMBEDDED_TRAITS__
    private static let startRoute = "__START_ROUTE__"
    private static let notFoundRoute: String? = __NOT_FOUND_ROUTE__
    /// The host's own sign-in route (`HOST_SIGN_IN_ROUTE`): no page declares it, `GeneratedApp` renders `OrbitalSignInView`.
    static let hostSignInRoute = "__HOST_SIGN_IN_ROUTE__"
    /// The event name a renderer emits for a `navigatesTo` action or a nav item; the page routes it
    /// to `navigate(to:)` before kernel dispatch, as the web router hears the unscoped `UI:NAVIGATE`.
    static let navigateEvent = "NAVIGATE"
    private var routeStack: [String] = []
    private static let eventLog = Logger(subsystem: "com.orbital", category: "dispatch")

    /// One owner for every `clientEffectsByTrait` entry — render-ui indexing/slot
    /// writes and `emit` re-dispatch live in `EffectHandlers.apply`, never
    /// duplicated here.
    private lazy var effectHandlers: EffectHandlers = EffectHandlers(viewModel: self)

    init(api: OrbitalAPI = OrbitalAPI(baseUrl: OrbitalViewModel.resolvedBaseUrl()), auth: OrbitalAuth = OrbitalViewModel.makeAuth()) {
        self.api = api
        self.auth = auth
#if DEBUG
        if let token = OrbitalViewModel.launchAuthToken() {
            api.setAuthToken(token)
        }
#endif
    }

    /// The build-declared provider (`OrbitalFirebaseApiKey`, `OrbitalFirebaseProjectId`, `OrbitalAuthEmulatorHost`
    /// in Info.plist); a DEBUG launch may point sign-in at another Auth emulator with `ORBITAL_AUTH_EMULATOR_HOST`.
    /// `OrbitalAppOrigin` names the web origin whose `/__/auth.json` selects our issuer (200) or Firebase (404).
    static func makeAuth() -> OrbitalAuth {
        var info: [String: AnyCodable] = [:]
        for key in ["OrbitalFirebaseApiKey", "OrbitalFirebaseProjectId", "OrbitalAuthEmulatorHost"] {
            if let value = Bundle.main.object(forInfoDictionaryKey: key) as? String { info[key] = .string(value) }
        }
        var emulatorOverride: String?
#if DEBUG
        emulatorOverride = ProcessInfo.processInfo.environment["ORBITAL_AUTH_EMULATOR_HOST"]
#endif
        let appOrigin = (Bundle.main.object(forInfoDictionaryKey: "OrbitalAppOrigin") as? String).flatMap { $0.isEmpty ? nil : $0 }
        return OrbitalAuth(
            config: OrbitalAuthConfig.declared(info: info, emulatorOverride: emulatorOverride),
            store: KeychainSessionStore(service: Bundle.main.bundleIdentifier ?? "orbital"),
            appOrigin: appOrigin
        )
    }

    func signOut() {
        auth.signOut()
    }

    /// Answers one `host-ask` client effect (`ClientEffect::HostAsk`): `auth/sign-out` ends the session and
    /// `auth/sign-in` signs in by email or custom token and returns its answer to `completion`; an ask this host has
    /// no action for, or one with arguments it does not take, is refused by name (and fails the ask's failure route).
    func answerHostAsk(op: String, args: [AnyCodable], completion: AnyCodable? = nil) {
        switch op {
        case "auth/sign-out":
            guard args.isEmpty else {
                OrbitalViewModel.eventLog.error("host-ask auth/sign-out refused: it takes no arguments")
                return
            }
            signOut()
        case "auth/sign-in":
            Task { @MainActor [weak self] in await self?.answerSignIn(args: args, completion: completion) }
        case "auth/consent":
            OrbitalViewModel.eventLog.error("host-ask auth/consent refused: this host has no web authentication session")
            returnHostAsk(completion, error: "auth/consent: this host has no web authentication session", kind: "unavailable")
        default:
            OrbitalViewModel.eventLog.error("host-ask \(op, privacy: .public) refused: this host has no action for it")
            returnHostAsk(completion, error: "\(op): this host has no action for it", kind: "unavailable")
        }
    }

    private func answerSignIn(args: [AnyCodable], completion: AnyCodable?) async {
        guard args.count == 1, let request = args[0].dictValue, let method = request["method"]?.stringValue else {
            returnHostAsk(completion, error: "auth/sign-in takes one request object with a method", kind: "invalid")
            return
        }
        do {
            switch method {
            case "email":
                guard request.count == 3, let email = request["email"]?.stringValue, !email.isEmpty, let password = request["password"]?.stringValue, !password.isEmpty else {
                    returnHostAsk(completion, error: "auth/sign-in: email takes an email and a password", kind: "invalid")
                    return
                }
                try await auth.signIn(email: email, password: password)
            case "customToken":
                guard request.count == 2, let token = request["token"]?.stringValue, !token.isEmpty else {
                    returnHostAsk(completion, error: "auth/sign-in: customToken takes a token", kind: "invalid")
                    return
                }
                try await auth.signIn(customToken: token)
            case "google", "emailLink":
                returnHostAsk(completion, error: "auth/sign-in: this host has no \(method) sign-in", kind: "unavailable")
                return
            default:
                returnHostAsk(completion, error: "auth/sign-in: method must be google, email, emailLink or customToken", kind: "invalid")
                return
            }
            guard let uid = auth.session?.uid else {
                returnHostAsk(completion, error: "auth/sign-in: the provider returned no session", kind: "unavailable")
                return
            }
            returnHostAsk(completion, ok: ["uid": .string(uid)])
        } catch OrbitalAuthError.provider(let message) {
            returnHostAsk(completion, error: message, kind: "denied")
        } catch {
            returnHostAsk(completion, error: error.localizedDescription, kind: "unavailable")
        }
    }

    /// Returns a host ask's answer: the kernel names the dispatch its outcome starts (the rule every client host returns
    /// its asks through). An ask that declared no route for the outcome fires nothing.
    private func returnHostAsk(_ completion: AnyCodable?, ok: [String: AnyCodable]? = nil, error: String = "", kind: String = "") {
        guard let completion = completion, let kernel = kernel else { return }
        let outcome: AnyCodable = ok.map { .dict(["ok": .dict($0)]) } ?? .dict(["error": .string(error), "kind": .string(kind)])
        do {
            guard let route = try kernel.hostAskRoute(completion: completion, outcome: outcome) else { return }
            sendEvent(trait: route.trait, event: route.event, payload: route.payload, entityId: route.entityId)
        } catch {
            alertMessage = String(describing: error)
        }
    }

    private func apply(resolvedTheme: KernelResolvedTheme?) {
        guard let resolved = resolvedTheme else { return }
        themeIsDark = resolved.mode == "dark"
        theme = AlmadarTheme.from(tokens: resolved.tokens, mode: themeIsDark ? .dark : .light, fallbackChain: nil)
    }

    /// The host's `toggleMode`: asks the kernel for the opposite mode (`orbital_kernel_set_theme_mode`)
    /// and re-resolves the theme from its snapshot.
    func toggleThemeMode() {
        guard let kernel = kernel else { return }
        kernel.setThemeMode(themeIsDark ? "light" : "dark")
        do {
            let snap = try kernel.snapshot()
            apply(resolvedTheme: snap.theme)
            canvasTheme = snap.canvasTheme
            motion = snap.motion
        } catch {
            alertMessage = String(describing: error)
        }
    }

    /// What the host's auth has resolved the viewer to be. A DEBUG launch carrying the persona
    /// token is authenticated by it (the stored session is deliberately kept out in that case).
    var isAuthenticated: Bool {
        if session != nil { return true }
#if DEBUG
        return OrbitalViewModel.launchAuthToken() != nil
#else
        return false
#endif
    }

    /// `PageAccessHost`'s `onDenied`: a gated page the viewer is not admitted to is replaced by the
    /// app's declared `signIn` route, once it is the page on top. Without a declared route it stays empty.
    func denyPageAccess(path: String, signIn: String) {
        guard !signIn.isEmpty, (routeStack.last ?? rootRoute) == path else { return }
        if routeStack.isEmpty {
            rootRoute = signIn
            navigationPath = NavigationPath()
            opened(signIn)
        } else {
            routeStack.removeLast()
            navigationPath.removeLast()
            pushRoute(signIn)
        }
        syncRoute()
    }

#if DEBUG
    /// The persona's ID token: a DEBUG build launched with `ORBITAL_AUTH_TOKEN` sends it as
    /// `Authorization: Bearer` on every request. Release builds never read it.
    static func launchAuthToken() -> String? {
        guard let token = ProcessInfo.processInfo.environment["ORBITAL_AUTH_TOKEN"], !token.isEmpty else { return nil }
        return token
    }
#endif

    /// The compiled-in server URL; a DEBUG build launched with
    /// `ORBITAL_API_BASE_URL` talks to that server instead.
    static func resolvedBaseUrl() -> String {
#if DEBUG
        if let override = ProcessInfo.processInfo.environment["ORBITAL_API_BASE_URL"], !override.isEmpty {
            return override
        }
#endif
        return BASE_URL
    }

    /// Loads `resolved_schema.json` OFF THE MAIN THREAD (B6's embedded
    /// bundle resource — no compiler runs on device), mounts the kernel,
    /// seeds `states`/`theme` from its snapshot, opens the live-push
    /// subscriber, then `INIT`s every trait that declares one. Idempotent —
    /// a re-appeared root view calling this again is a no-op.
    func start() {
        guard !didStart else { return }
        didStart = true
        let clientId = self.clientId
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let languageError = OrbitalViewModel.loadBundledResource("language").map { OrbitalKernel.installLanguage($0) }
                ?? "language.json is missing from the app bundle"
            let json = OrbitalViewModel.loadBundledResource("resolved_schema")
            let kernel = json.flatMap { OrbitalKernel(resolvedSchemaJSON: $0, clientId: clientId) }
            let initError = kernel == nil ? OrbitalKernel.initError : ""
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let languageError = languageError {
                    OrbitalViewModel.eventLog.error("language install failed: \(languageError, privacy: .public)")
                }
                self.kernel = kernel
                guard let kernel = kernel else {
                    OrbitalViewModel.eventLog.error("failed to load/mount the kernel from resolved_schema.json: \(initError, privacy: .public)")
                    self.alertMessage = "Failed to load the app's resolved schema"
                    self.isReady = true
                    return
                }
                do {
                    let snap = try kernel.snapshot()
                    self.states.merge(snap.states) { _, new in new }
                    self.apply(resolvedTheme: snap.theme)
                    self.canvasTheme = snap.canvasTheme
                    self.motion = snap.motion
                } catch {
                    OrbitalViewModel.eventLog.error("kernel snapshot failed: \(String(describing: error), privacy: .public)")
                    self.alertMessage = String(describing: error)
                }
                self.restoreSession()
                self.postKept()
                self.post(.feedStart, "feed start")
                self.initAllTraits()
                self.applyForeground()
                self.isReady = true
#if DEBUG
                self.openInitialRouteIfRequested()
#endif
            }
        }
    }

    /// The stored session (Keychain) is adopted before the first INIT so the first requests are signed.
    /// A DEBUG launch carrying `ORBITAL_AUTH_TOKEN` is the persona and keeps it instead.
    private func restoreSession() {
        var hasLaunchToken = false
#if DEBUG
        hasLaunchToken = OrbitalViewModel.launchAuthToken() != nil
#endif
        if !hasLaunchToken {
            auth.loadStoredSession()
            applySession(auth.session, reinit: false)
        }
        auth.onChange = { [weak self] next in
            DispatchQueue.main.async { self?.applySession(next, reinit: true) }
        }
    }

    /// Binds the session's token; the server verifies it and binds the identity. A different identity
    /// re-enters the app under it, as the web does: the live-push channel reconnects signed and every
    /// trait INITs again. A token refresh of the same identity changes neither.
    private func applySession(_ next: OrbitalAuthSession?, reinit: Bool) {
        session = next
        let identityChanged = sessionBinding.apply(next)
        guard identityChanged, reinit, isReady else { return }
        post(.feedStop, "feed stop")
        post(.feedStart, "feed start")
        mountGeneration += 1
        didInitAllTraits = false
        initAllTraits()
    }

    /// `scenePhase == .active`: the tick clock runs only while the app is foregrounded.
    func setForeground(_ active: Bool) {
        isForeground = active
        applyForeground()
        if active { Task { try? await auth.refreshIfNeeded() } }
    }

    /// The view lifecycle's report that a trait's rendered output entered or left the screen (`[visible]` ticks, EXEC-TICK-4).
    func setTraitOnScreen(_ traitName: String, _ onScreen: Bool) {
        post(.onScreen(KernelClientInOnScreen(trait: traitName, onScreen: onScreen)), "\(traitName) on screen \(onScreen)")
    }

    /// The kernel's tick clock runs only while the app is foregrounded; the port then names the next wake, or none.
    private func applyForeground() {
        guard kernel != nil else { return }
        post(isForeground ? .resume : .pause, isForeground ? "resume" : "pause")
        post(.presence(KernelClientInPresence(away: !isForeground)), isForeground ? "present" : "away")
    }

    private static func loadBundledResource(_ name: String) -> String? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Seeds `states[trait]` from the kernel's own resolved state (never a
    /// local guess — `register_schema` already resolved every trait's
    /// initial state). A no-op once a trait is already present or before
    /// the kernel is ready.
    func initTrait(trait: String) {
        guard states[trait] == nil, let kernel = kernel else { return }
        states[trait] = kernel.state(of: trait, entityId: nil) ?? "idle"
    }

    /// The ONE navigation entry: the kernel `navigate` effect and a renderer's NAVIGATE event both
    /// land here. A path no page declares renders nothing (`default: EmptyView()`) and is logged.
    func navigate(to path: String) {
        if !OrbitalViewModel.knownRoutes.contains(path) && path != OrbitalViewModel.hostSignInRoute {
            OrbitalViewModel.eventLog.error("navigate to undeclared route \(path, privacy: .public)")
            if let notFound = OrbitalViewModel.notFoundRoute {
                pushRoute(notFound, opening: path)
                return
            }
        }
        pushRoute(path)
    }

    /// Shows `path`; the kernel is told the route that was asked for, never the page shown in its place.
    private func pushRoute(_ path: String, opening asked: String? = nil) {
        routeStack.append(path)
        navigationPath.append(GeneratedApp.Destination.route(path))
        opened(asked ?? path)
    }

    /// Every navigation tells the kernel the route it opens; the kernel decides what that posts (EXEC-SEED-2).
    private func opened(_ route: String) {
        post(.mount(KernelClientInMount(route: route, seeds: [])), "open \(route)")
    }

    /// Routes a renderer-dispatched NAVIGATE envelope (`actionPayload.url`) to `navigate(to:)`.
    func navigate(envelope payload: AnyCodable?) {
        guard let url = payload?.dictValue?["actionPayload"]?.dictValue?["url"]?.stringValue, !url.isEmpty else {
            OrbitalViewModel.eventLog.error("NAVIGATE dropped: no actionPayload.url")
            return
        }
        navigate(to: url)
    }

    private func syncRoute() {
        if navigationPath.count < routeStack.count {
            routeStack.removeLast(routeStack.count - navigationPath.count)
        }
    }

    /// Mirrors `ClientKernel`/`ClientCore::init_all_traits_blocking`: `INIT`
    /// every trait that declares one, once, in declaration order, so every
    /// `@trait.X` peer's content is indexed before any page reads it.
    /// Idempotent — a page's own `onAppear` only seeds its state
    /// (`initTrait`), never a second `INIT`.
    func initAllTraits() {
        guard !didInitAllTraits else { return }
        didInitAllTraits = true
        enteredTraits = OrbitalViewModel.traitsWithInit
        post(.enter(KernelClientInEnter(mountKey: mountKey, traits: enteredTraits)), "enter")
        for trait in OrbitalViewModel.traitsWithInit { initTrait(trait: trait) }
        post(.mount(KernelClientInMount(seeds: OrbitalViewModel.traitsWithInit.map { KernelMountSeed(trait: $0, event: .INIT) })), "mount")
        if let gated = pendingGatedMount {
            pendingGatedMount = nil
            mountGatedPage(path: gated.path, viewer: gated.viewer)
        }
    }

    /// Mount a gated page's circuit for an authenticated `viewer` — the twin of the web
    /// `PageAccessHost` mounting the page only once its viewer is authenticated. Its gated-only
    /// traits join the mount and INIT once per viewer.
    func mountGatedPage(path: String, viewer: String) {
        guard didInitAllTraits else {
            pendingGatedMount = (path, viewer)
            return
        }
        let pending = (OrbitalViewModel.gatedPageTraits[path] ?? []).filter { gatedInitViewer[$0] != viewer }
        if pending.isEmpty { return }
        enteredTraits += pending.filter { !enteredTraits.contains($0) }
        post(.enter(KernelClientInEnter(mountKey: mountKey, traits: enteredTraits)), "enter \(path)")
        for trait in pending {
            gatedInitViewer[trait] = viewer
            initTrait(trait: trait)
        }
        post(.mount(KernelClientInMount(seeds: pending.map { KernelMountSeed(trait: $0, event: .INIT) })), "mount \(path)")
    }

    /// The ONLY dispatch entry point — every control's event routes through here into the client port. A call before
    /// the kernel is ready is dropped and logged; nothing can fire before `start()` mounts it.
    func sendEvent(trait: String, event: String, payload: AnyCodable? = nil, entityId: String? = nil) {
        post(.dispatch(KernelClientInDispatch(trait: trait, entityId: entityId, event: event, payload: payload)), "\(trait)/\(event)")
    }

    /// Post `input` on the main thread (its order is the post order), run the port off it, then act on what it asks.
    /// The kernel owns the jobs, their order, the session revival and the rollbacks; this only moves bytes and paints.
    private func post(_ input: KernelClientIn, _ label: String) {
        guard let kernel = kernel else {
            OrbitalViewModel.eventLog.error("\(label, privacy: .public) dropped: kernel not ready")
            return
        }
        do {
            posted[try kernel.post(input)] = label
        } catch {
            OrbitalViewModel.eventLog.error("post refused: \(label, privacy: .public): \(String(describing: error), privacy: .public)")
            alertMessage = String(describing: error)
            return
        }
        runAndDrain(kernel)
    }

    private func runAndDrain(_ kernel: OrbitalKernel) {
        kernelRuns.async { [weak self] in
            kernel.run(nowMs: DispatchTime.now().uptimeNanoseconds / 1_000_000)
            let outs = Result { try kernel.take() }
            DispatchQueue.main.async {
                switch outs {
                case .success(let outs): outs.forEach { self?.act($0) }
                case .failure(let error):
                    OrbitalViewModel.eventLog.error("the port's outs were not read: \(String(describing: error), privacy: .public)")
                    self?.alertMessage = String(describing: error)
                }
            }
        }
    }

    /// One thing the port asks: raw HTTP for `register` and `post`, paint for `local` and `done`, one timer for `nextWake`.
    private static let kept = UserDefaults(suiteName: "orbital.kept") ?? .standard
    private static let keptIdentity = "identity"
    private static let keptLocale = "locale"

    /// Hand the kernel what it kept at the last start; it takes them only while no server frame set them.
    private func postKept() {
        var identity: KernelFrameIdentity? = nil
        if let data = Self.kept.data(forKey: Self.keptIdentity) {
            do {
                identity = try JSONDecoder().decode(KernelFrameIdentity.self, from: data)
            } catch {
                OrbitalViewModel.eventLog.error("the kept identity is not a KernelFrameIdentity: \(String(describing: error), privacy: .public)")
            }
        }
        let locale = Self.kept.string(forKey: Self.keptLocale)
        if identity != nil || locale != nil {
            post(.kept(KernelClientInKept(identity: identity, locale: locale)), "kept")
        }
    }

    private func act(_ out: KernelClientOut) {
        switch out {
        case .register:
            guard let programFile = Bundle.main.url(forResource: "resolved_schema", withExtension: "json") else {
                post(.registered(KernelClientInRegistered(answer: .unreachable(KernelLegAnswerUnreachable(message: "resolved_schema.json is missing from the app bundle")))), "register")
                return
            }
            api.register(programFile: programFile) { [weak self] answer in
                DispatchQueue.main.async { self?.post(.registered(KernelClientInRegistered(answer: answer)), "register") }
            }
        case .post(let post):
            api.postLeg(post.leg, orbital: post.orbital) { [weak self] answer in
                DispatchQueue.main.async { self?.post(.answer(KernelClientInAnswer(ask: post.ask, answer: answer)), "answer \(post.ask) (\(post.orbital)/\(post.leg.event))") }
            }
        case .local(let local):
            local.responses.forEach(foldResponse)
            raiseAwaiting(local.input, local.awaiting.flatMap(AwaitRenders.matching))
        case .mounted(let mounted):
            mounted.seeds.forEach { foldResponse($0.response) }
            raiseAwaiting(mounted.input, mounted.awaiting.flatMap(AwaitRenders.matching))
        case .awaiting(let more):
            raiseAwaiting(more.input, more.awaiting.flatMap(AwaitRenders.matching))
        case .entered(let entered):
            if !entered.left.isEmpty {
                OrbitalViewModel.eventLog.info("left the page: \(entered.left.joined(separator: ", "), privacy: .public)")
            }
            if !entered.seeds.isEmpty {
                post(.mount(KernelClientInMount(seeds: entered.seeds)), "mount entered")
            }
        case .folded(let folded):
            foldResponse(folded.response)
        case .done(let done):
            let label = posted.removeValue(forKey: done.input) ?? "input \(done.input)"
            done.responses.forEach(foldResponse)
            for rejection in done.rejections {
                OrbitalViewModel.eventLog.warning("\(label, privacy: .public): \(String(describing: rejection.code), privacy: .public) trait=\(rejection.trait ?? "-", privacy: .public) event=\(rejection.event ?? "-", privacy: .public) from=\(rejection.from ?? "-", privacy: .public)")
            }
            clearAwaiting(done.input)
        case .failed(let failed):
            let label = posted.removeValue(forKey: failed.input) ?? "input \(failed.input)"
            let place = failed.orbital.map { " on \($0)" } ?? ""
            clearAwaiting(failed.input)
            OrbitalViewModel.eventLog.error("failed \(label, privacy: .public)\(place, privacy: .public): \(failed.message, privacy: .public)")
            alertMessage = failed.message
        case .keepIdentity(let keep):
            if let identity = keep.identity, let data = try? JSONEncoder().encode(identity) {
                Self.kept.set(data, forKey: Self.keptIdentity)
            } else if keep.identity == nil {
                Self.kept.removeObject(forKey: Self.keptIdentity)
            } else {
                OrbitalViewModel.eventLog.error("the identity to keep did not encode")
            }
        case .keepLocale(let keep):
            if let locale = keep.locale { Self.kept.set(locale, forKey: Self.keptLocale) } else { Self.kept.removeObject(forKey: Self.keptLocale) }
        case .openFeed(let open):
            openFeed(since: open.since)
        case .closeFeed:
            feedStream?.cancel()
            feedStream = nil
        case .nextWake(let next):
            wake?.cancel()
            wake = next.inMs.map { delay in
                let item = DispatchWorkItem { [weak self] in self?.post(.wake, "wake") }
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(delay)), execute: item)
                return item
            }
        }
    }

    /// The one fold of a kernel `EventResponse` into view-model state: a
    /// dispatch and an applied server response both land through here, so a
    /// cascade run by either repaints from the same code.
    private func foldResponse(_ response: KernelEventResponse) {
        states.merge(response.states) { _, new in new }
        if let data = response.data {
            entityData.merge(data) { _, new in new }
        }
        if let delta = response.frames {
            if frameView.apply(delta) == .gap, let kernel = kernel {
                do {
                    _ = frameView.apply(try kernel.framesSince(frameView.version))
                } catch {
                    alertMessage = String(describing: error)
                }
            }
            fields = frameView.frames
        }
        for entry in response.clientEffectsByTrait ?? [] {
            effectHandlers.apply(effect: entry.effect, requestTrait: entry.traitName)
        }
        paintGeneration += 1
    }

    /// Open the stream the port asked for and post what it reports, raw; the port reads, dedupes and reopens it.
    private func openFeed(since: String?) {
        feedStream?.cancel()
        feedStream = api.openFeed(clientId: clientId, since: since) { [weak self] event in
            DispatchQueue.main.async {
                switch event {
                case .opened: self?.post(.feedOpened, "feed opened")
                case .frame(let id, let data): self?.post(.feedFrame(KernelClientInFeedFrame(id: id, data: data)), "feed frame \(id ?? "")")
                case .closed(let refused): self?.post(.feedClosed(KernelClientInFeedClosed(refused: refused)), "feed closed")
                }
            }
        }
    }

    /// Raise `predicted` once input `input`'s legs outlast the theme's busy delay (never when the theme turns the
    /// awaiting skeleton off); an input that later awaits more (`awaiting`) adds to what it raised.
    private func raiseAwaiting(_ input: UInt64, _ predicted: [AwaitRender]) {
        guard theme.motion.awaitingSkeleton, !predicted.isEmpty else { return }
        awaitingPending.insert(input)
        DispatchQueue.main.asyncAfter(deadline: .now() + theme.motion.busyDelay) { [weak self] in
            guard let self = self, self.awaitingPending.contains(input) else { return }
            self.awaitingRaised[input, default: []] += predicted
            for render in predicted {
                if Self.framesTrait(render) { self.awaitingMain[render.trait] = render } else { self.awaitingSlots[render.slot] = render }
            }
        }
    }

    /// Input `input` settled or failed: clear the skeletons it raised.
    private func clearAwaiting(_ input: UInt64) {
        awaitingPending.remove(input)
        for render in awaitingRaised.removeValue(forKey: input) ?? [] {
            if Self.framesTrait(render) { awaitingMain[render.trait] = nil } else { awaitingSlots[render.slot] = nil }
        }
    }

    /// A `main` render, or any render of an embedded trait (its host's frame), stands in as the
    /// trait's content; any other slot's stands in that slot.
    private static func framesTrait(_ render: AwaitRender) -> Bool {
        render.slot == "main" || embeddedTraits.contains(render.trait)
    }

    /// Dismiss every non-main slot `matches` selects, with any skeleton standing in it.
    func dismissSlots(where matches: (String) -> Bool) {
        uiSlots.keys.filter(matches).forEach { uiSlots.removeValue(forKey: $0) }
        awaitingSlots.keys.filter(matches).forEach { awaitingSlots.removeValue(forKey: $0) }
    }

#if DEBUG
    /// `ORBITAL_INITIAL_ROUTE` (a debug launch) replaces the stack root with that page once the
    /// kernel is ready, as a web `page.goto` replaces the page: no pushed destination, no back
    /// chevron. The start route itself needs no replacement.
    private func openInitialRouteIfRequested() {
        guard let route = ProcessInfo.processInfo.environment["ORBITAL_INITIAL_ROUTE"], !route.isEmpty else { return }
        if route != OrbitalViewModel.startRoute { replaceRoot(with: route) }
    }

    private func replaceRoot(with path: String) {
        if !OrbitalViewModel.knownRoutes.contains(path) && path != OrbitalViewModel.hostSignInRoute {
            OrbitalViewModel.eventLog.error("initial route is undeclared: \(path, privacy: .public)")
        }
        routeStack = []
        rootRoute = path
        navigationPath = NavigationPath()
        opened(path)
    }
#endif

    private static let BASE_URL = "__BASE_URL__"
}

extension OrbitalAPI: BearerSink {}
