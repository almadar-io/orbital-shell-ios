// Swift↔Rust bridge for the in-app orbital_core::runtime::RuntimeKernel
// (B5/B7, ledger §159). @_silgen_name maps each symbol to the
// #[no_mangle] extern "C" fn exported by orbital-ffi/src/kernel_c_api.rs —
// the same static lib the game renderer bridge (OrbitalGameBridge.swift)
// links, via OrbitalCanvas.modulemap.
//
// These Codable models mirror orbital-core's canonical wire types
// (EventResponse/EventRequest/TraitSnapshot/DispatchMode — see
// crates/orbital-core/src/effects/response.rs and
// crates/orbital-core/src/runtime/{kernel,dispatch_mode}.rs) and are
// intentionally named `Kernel*` — DISTINCT from this project's generated
// `EventResponse`/`EmittedEvent` (ApiClient.swift, the OLD per-shell wire
// §156 is converging away from) so the two never collide in one module.

import Foundation
import QuartzCore

// MARK: - Rust c_api bindings

/// Opaque handle to an `OrbitalKernelHandle` allocated on the Rust heap.
typealias OrbitalKernelHandleRef = OpaquePointer

@_silgen_name("orbital_kernel_init")
func orbital_kernel_init(
    _ resolvedSchemaJson: UnsafePointer<CChar>?,
    _ clientId: UnsafePointer<CChar>?
) -> OrbitalKernelHandleRef?

@_silgen_name("orbital_kernel_init_error")
func orbital_kernel_init_error() -> UnsafeMutablePointer<CChar>?

@_silgen_name("orbital_language_install")
func orbital_language_install(_ bundle: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?

@_silgen_name("orbital_kernel_destroy")
func orbital_kernel_destroy(_ handle: OrbitalKernelHandleRef?)

@_silgen_name("orbital_kernel_post")
func orbital_kernel_post(_ handle: OrbitalKernelHandleRef?, _ messageJson: UnsafePointer<CChar>?) -> Int64

@_silgen_name("orbital_kernel_run")
func orbital_kernel_run(_ handle: OrbitalKernelHandleRef?, _ nowMs: UInt64)

@_silgen_name("orbital_kernel_take")
func orbital_kernel_take(_ handle: OrbitalKernelHandleRef?) -> UnsafeMutablePointer<CChar>?

@_silgen_name("orbital_kernel_host_ask_route")
func orbital_kernel_host_ask_route(_ handle: OrbitalKernelHandleRef?, _ completionJson: UnsafePointer<CChar>?, _ outcomeJson: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?

@_silgen_name("orbital_kernel_frames_since")
func orbital_kernel_frames_since(_ handle: OrbitalKernelHandleRef?, _ since: UInt64) -> UnsafeMutablePointer<CChar>?

@_silgen_name("orbital_kernel_get_state")
func orbital_kernel_get_state(
    _ handle: OrbitalKernelHandleRef?,
    _ traitName: UnsafePointer<CChar>?,
    _ entityId: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>?

@_silgen_name("orbital_kernel_snapshot")
func orbital_kernel_snapshot(_ handle: OrbitalKernelHandleRef?) -> UnsafeMutablePointer<CChar>?

@_silgen_name("orbital_kernel_resolve_rows")
func orbital_kernel_resolve_rows(
    _ handle: OrbitalKernelHandleRef?,
    _ refJson: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>?

@_silgen_name("orbital_kernel_set_theme_mode")
func orbital_kernel_set_theme_mode(
    _ handle: OrbitalKernelHandleRef?,
    _ mode: UnsafePointer<CChar>?
)

@_silgen_name("orbital_kernel_last_error")
func orbital_kernel_last_error(_ handle: OrbitalKernelHandleRef?) -> UnsafeMutablePointer<CChar>?

@_silgen_name("orbital_kernel_free_string")
func orbital_kernel_free_string(_ s: UnsafeMutablePointer<CChar>?)

// MARK: - Wire models
// The kernel's wire types are generated from orbital-core (`generated/KernelWire.swift`); this file
// names the ones the host uses and keeps the host-side view of the frames it holds.

typealias KernelEventSource = KernelBusEventSource
typealias KernelServerLeg = KernelEventRequest
typealias KernelSeed = KernelSeedWire
typealias KernelDispatchResult = KernelDispatchWire
typealias KernelFrameResult = KernelFrameWire
typealias KernelAppliedResult = KernelAppliedWire
typealias KernelTraitEventPair = KernelTupleStringString

extension KernelTupleStringString {
    var trait: String { first }
    var event: String { second }
}

extension KernelFrameDelta {
    /// A snapshot starts from nothing: `from` 0 and a leading `clear`.
    var isSnapshot: Bool {
        from == 0 && ops.first?.arrayValue?.first?.stringValue == "clear"
    }
}

/// The version of a kernel's frame record this view has painted, and the frames it holds. The kernel owns the
/// reconciliation; this only applies ops at the version they start from.
struct KernelFrameView {
    enum Outcome { case applied, stale, gap }

    var session: String?
    var version: UInt64 = 0
    var frames: [String: AnyCodable] = [:]

    mutating func apply(_ delta: KernelFrameDelta) -> Outcome {
        if let deltaSession = delta.session {
            if !delta.isSnapshot {
                let current = deltaSession == session && delta.from == version
                if deltaSession == session && delta.to <= version && !current { return .stale }
                if !current { return .gap }
            }
            session = deltaSession
            version = delta.to
        }
        for op in delta.ops {
            guard let parts = op.arrayValue, let name = parts.first?.stringValue else { continue }
            switch name {
            case "clear":
                frames.removeAll()
            case "del":
                if parts.count > 1, let frame = parts[1].stringValue { frames.removeValue(forKey: frame) }
            case "put":
                if parts.count > 2, let frame = parts[1].stringValue, let fields = parts[2].dictValue { frames[frame] = .dict(fields) }
            case "set":
                guard parts.count > 1, let sets = parts[1].dictValue else { continue }
                for (frame, written) in sets {
                    guard let writtenFields = written.dictValue else { continue }
                    var row = frames[frame]?.dictValue ?? [:]
                    row.merge(writtenFields) { _, new in new }
                    frames[frame] = .dict(row)
                }
            default:
                continue
            }
        }
        return .applied
    }
}

/// Mirror of `orbital_core::runtime::theme::ResolvedTheme` — the `@currentTheme`
/// snapshot value (`orbital_kernel_snapshot`'s `theme` field, C1c). `tokens`
/// decodes through the generated `ThemeTokensJSON` (`AlmadarTheme.swift`) so
/// the two never carry two competing field lists for the same wire shape.
struct KernelResolvedTheme: Decodable {
    let key: String
    let base: String
    let mode: String
    let tokens: ThemeTokensJSON
}

/// Why a call into the kernel gave no usable answer: the kernel said so, or its answer is not the wire shape.
enum KernelWireError: Error, CustomStringConvertible {
    case native(String)
    case decode(type: String, DecodingError)

    var description: String {
        switch self {
        case .native(let message): return message
        case .decode(let type, let error): return "the kernel's answer is not a \(type): \(error)"
        }
    }
}

private struct KernelErrorWire: Decodable {
    let error: String
}

/// The dispatch a host ask's outcome starts, as the kernel names it (`orbital_kernel_host_ask_route`).
struct KernelHostAskRoute: Decodable {
    let trait: String
    let entityId: String?
    let event: String
    let payload: AnyCodable
}

private func decodeWire<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    do {
        return try JSONDecoder().decode(T.self, from: data)
    } catch let failure as DecodingError {
        if let answer = try? JSONDecoder().decode(KernelErrorWire.self, from: data) { throw KernelWireError.native(answer.error) }
        throw KernelWireError.decode(type: String(describing: T.self), failure)
    }
}

/// `orbital_kernel_resolve_rows`'s answer: the rows a row-set reference resolves to now, in its order.
struct KernelRowPage: Decodable {
    let rows: [AnyCodable]
    let total: Int
}

// MARK: - Swift-facing kernel handle

/// Owns one `OrbitalKernelHandleRef` for the lifetime of the app's kernel —
/// `RuntimeKernel` in a `Client` environment, embedded via `orbital-ffi`.
/// Generated view models (B7) load this off the main thread and drive
/// `dispatch`/`applyServerResponse` from it; render-ui content still flows
/// through the existing splice/`CorePatternRegistry` path.
final class OrbitalKernel {
    private let handle: OrbitalKernelHandleRef

    /// `resolvedSchemaJSON` is the ALREADY-RESOLVED schema (`resolved_schema.json`,
    /// embedded into `Resources/` at compile time, B6) — no compiler runs on
    /// device. Returns `nil` when the native side fails to parse/register it.
    init?(resolvedSchemaJSON: String, clientId: String) {
        guard
            let h = resolvedSchemaJSON.withCString({ schemaPtr in
                clientId.withCString { clientPtr in
                    orbital_kernel_init(schemaPtr, clientPtr)
                }
            })
        else {
            return nil
        }
        handle = h
    }

    deinit {
        orbital_kernel_destroy(handle)
    }

    /// Why the last `init` returned nil, from the native side.
    static var initError: String {
        guard let ptr = orbital_kernel_init_error() else { return "" }
        defer { orbital_kernel_free_string(ptr) }
        return String(cString: ptr)
    }

    /// Installs the bundled language (`language.json`) before any kernel mounts; nil on success, else the error.
    static func installLanguage(_ bundleJSON: String) -> String? {
        guard let ptr = bundleJSON.withCString({ orbital_language_install($0) }) else { return nil }
        defer { orbital_kernel_free_string(ptr) }
        return String(cString: ptr)
    }

    /// The native side's own last error message, read right after a `nil`/
    /// decode-failure return from any call below.
    var lastError: String {
        guard let ptr = orbital_kernel_last_error(handle) else { return "" }
        defer { orbital_kernel_free_string(ptr) }
        return String(cString: ptr)
    }

    /// The answer the native call returned; a missing answer is the kernel's own last error.
    private func consume(_ ptr: UnsafeMutablePointer<CChar>?) throws -> Data {
        guard let ptr = ptr else { throw KernelWireError.native(lastError.isEmpty ? "the kernel gave no answer" : lastError) }
        defer { orbital_kernel_free_string(ptr) }
        return Data(String(cString: ptr).utf8)
    }

    /// Post one input into the client port; its number, which every out it causes carries.
    @discardableResult
    func post(_ input: KernelClientIn) throws -> UInt64 {
        let json = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
        let number = json.withCString { orbital_kernel_post(handle, $0) }
        guard number >= 0 else { throw KernelWireError.native(lastError.isEmpty ? "the port refused the input" : lastError) }
        return UInt64(number)
    }

    /// Run what was posted at the monotonic `nowMs` until every job waits on an answer.
    func run(nowMs: UInt64) { orbital_kernel_run(handle, nowMs) }

    /// Everything the port asks of the host now, oldest first.
    func take() throws -> [KernelClientOut] {
        try decodeWire([KernelClientOut].self, from: consume(orbital_kernel_take(handle)))
    }

    /// The dispatch `outcome` (`{ ok }` or `{ error, kind }`) of a host ask starts on its declared `completion`; nil when
    /// it declared no route for it.
    func hostAskRoute(completion: AnyCodable, outcome: AnyCodable) throws -> KernelHostAskRoute? {
        let completionJson = String(decoding: try JSONEncoder().encode(completion), as: UTF8.self)
        let outcomeJson = String(decoding: try JSONEncoder().encode(outcome), as: UTF8.self)
        let raw = completionJson.withCString { completionPtr in
            outcomeJson.withCString { outcomePtr in orbital_kernel_host_ask_route(handle, completionPtr, outcomePtr) }
        }
        return try decodeWire(KernelHostAskRoute?.self, from: consume(raw))
    }

    /// The frame delta a painter at version `since` of this kernel's frames needs: empty when current, else a snapshot.
    func framesSince(_ since: UInt64) throws -> KernelFrameDelta {
        try decodeWire(KernelFrameDelta.self, from: consume(orbital_kernel_frames_since(handle, since)))
    }

    func state(of trait: String, entityId: String?) -> String? {
        let raw: UnsafeMutablePointer<CChar>? = trait.withCString { traitPtr in
            withOptionalCString(entityId) { entityPtr in
                orbital_kernel_get_state(handle, traitPtr, entityPtr)
            }
        }
        guard let ptr = raw else { return nil }
        defer { orbital_kernel_free_string(ptr) }
        let s = String(cString: ptr)
        return s.isEmpty ? nil : s
    }

    /// `{"states": {"<trait>": "<state>", ...}, "theme": KernelResolvedTheme}`
    /// for every trait on the handle's bound orbital (C1c/B7).
    func snapshot() throws -> (states: [String: String], theme: KernelResolvedTheme?, canvasTheme: AnyCodable?, motion: AnyCodable?) {
        struct Wire: Decodable { let states: [String: String]; let theme: KernelResolvedTheme?; let canvasTheme: AnyCodable?; let motion: AnyCodable? }
        let wire = try decodeWire(Wire.self, from: consume(orbital_kernel_snapshot(handle)))
        return (wire.states, wire.theme, wire.canvasTheme, wire.motion)
    }

    /// The rows a row-set reference (the `ref` of a `$rowSet` marker) resolves to now for the current viewer, in the
    /// reference's order (`orbital_kernel_resolve_rows`).
    func resolveRows(reference: AnyCodable) throws -> [AnyCodable] {
        let referenceJSON = String(decoding: try JSONEncoder().encode(reference), as: UTF8.self)
        let raw: UnsafeMutablePointer<CChar>? = referenceJSON.withCString { orbital_kernel_resolve_rows(handle, $0) }
        return try decodeWire(KernelRowPage.self, from: consume(raw)).rows
    }

    /// `value` with every row-set marker replaced by the rows [resolveRows] answers; a reference that cannot be
    /// resolved throws its typed `KernelWireError` (never an empty list), so the caller fails that slot.
    func resolvingRowSets(_ value: AnyCodable) throws -> AnyCodable {
        switch value {
        case .dict(let fields):
            if fields["$rowSet"]?.boolValue == true, let reference = fields["ref"] {
                return .array(try resolveRows(reference: reference))
            }
            return .dict(try fields.mapValues { try resolvingRowSets($0) })
        case .array(let items):
            return .array(try items.map { try resolvingRowSets($0) })
        default:
            return value
        }
    }

    /// Overrides the kernel's tracked light/dark toggle for every subsequent
    /// `@currentTheme` resolution (`orbital_kernel_set_theme_mode`, C1c).
    func setThemeMode(_ mode: String) {
        mode.withCString { orbital_kernel_set_theme_mode(handle, $0) }
    }
}

/// `String?.withCString` has no stdlib overload — this fills the gap so
/// every optional-string FFI argument above reads the same way as a
/// required one.
private func withOptionalCString<R>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    guard let s = s else { return body(nil) }
    return s.withCString(body)
}
