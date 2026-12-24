// SPDX-License-Identifier: Apache-2.0
// PresetRelay reference helpers in Swift (spec v0.2 draft). Foundation + AudioToolbox only.
//
// To take part, an Audio Unit v3 extension implements ONE function: a request dictionary in, a reply dictionary out.
// Replies must contain only property-list types (String, Int, Double, Bool, Array, Dictionary, Data, Date): the
// dictionary may cross a process boundary, and anything else (nil, custom classes, NSNull, NaN) makes the whole reply
// fail. The helpers below are optional: access levels, a load throttle that enforces the spec's limit, error replies, a
// paging helper and the message channel object that connects your function to the Audio Unit.
//
// Threading: set every PRCatalog property before the catalog is handed to a channel. Only `isEnabled` and `access` may
// change afterwards. Call `PRCatalog.shutdown()` from the plugin's destructor or teardown.
import AudioToolbox
import Foundation

public enum PresetRelay {
    /// The channel name an Audio Unit v3 answers on (spec 4.2). Answer this name only.
    public static let channelName = "presetrelay.v1"
    /// Default page ceiling; `PRCatalog.pageMax` overrides it.
    public static let maxPageSize = 500
    /// Longest id in UTF-8 bytes (record, collection, pack and request-side ids).
    public static let maxIdBytes = 512
    /// Largest request the catalog accepts (approximate encoded size).
    public static let maxRequestBytes = 64 * 1024
    /// Largest reply the catalog returns (approximate encoded size).
    public static let maxReplyBytes = 16 * 1024 * 1024
    /// Longest `referenceState.state`, in base64 characters.
    public static let maxStateChars = 8192
    /// Async loads that may wait in the queue before `busy`.
    public static let maxPendingLoads = 16
    /// Largest record `list` and `get` return (approximate encoded size); a larger one is dropped from the catalog.
    public static let maxRecordBytes = 1024 * 1024
    /// Most values (of any kind) in one record, and in one reply page; hosts cap a reply at 3,000,000.
    public static let maxRecordNodes = 100_000
    public static let maxPageNodes = 1_000_000
    /// A `list` page stops adding records at this approximate size, so the encoded page stays well under the reply cap.
    public static let pageByteBudget = 8 * 1024 * 1024
    /// Deepest nesting a record may have: the host's parser allows 64 levels from the reply root, and a record sits
    /// two levels down, so 62 levels with the record itself the first.
    public static let maxRecordDepth = 62
}

/// The host's id rule (spec 5.2): 1...512 UTF-8 bytes with no control character (C0, DEL, C1, so no NUL), no line or
/// paragraph separator, no bidirectional control and no invisible character. A host refuses such an id, so a record
/// that carries one would only ever be dropped there.
public func prIsValidID(_ id: String) -> Bool {
    guard !id.isEmpty, id.utf8.count <= PresetRelay.maxIdBytes else { return false }
    return !id.unicodeScalars.contains { prIsControlOrInvisible($0) }
}

/// Characters an id must not hold. Invisible: every format character (category Cf) except U+200C and U+200D, the
/// Hangul fillers, the braille blank, the combining grapheme joiner, the Mongolian variation selectors and the object
/// replacement character. The same set as the host's (host/guide/HOSTING.md).
private func prIsControlOrInvisible(_ u: Unicode.Scalar) -> Bool {
    switch u.properties.generalCategory {
    case .control, .lineSeparator, .paragraphSeparator: return true
    case .format: return u.value != 0x200C && u.value != 0x200D
    default:
        switch u.value {
        case 0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800, 0x034F, 0x180B...0x180F, 0xFFFC: return true
        default: return false
        }
    }
}

/// Display text for a preset's name: control characters become spaces, the ends are trimmed, and it is cut to
/// `maxBytes` UTF-8 bytes on a character boundary.
func prDisplayName(_ name: String, maxBytes: Int = 128) -> String {
    let cleaned = String(
        String.UnicodeScalarView(name.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : $0 }))
    var out = String.UnicodeScalarView()
    var size = 0
    for scalar in cleaned.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars {
        let width = String(scalar).utf8.count
        if size + width > maxBytes { break }
        out.append(scalar)
        size += width
    }
    return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// RFC 4648 section 4 base64: standard alphabet, `=` padding, no line breaks.
public func prIsValidBase64(_ s: String) -> Bool {
    let bytes = Array(s.utf8)
    guard bytes.count % 4 == 0 else { return false }
    var pad = 0
    for (i, b) in bytes.enumerated() {
        switch b {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"):
            if pad > 0 { return false }
        case UInt8(ascii: "="):
            if i < bytes.count - 2 { return false }
            pad += 1
        default:
            return false
        }
    }
    return pad <= 2
}

// MARK: - Plain-data checks

/// Approximate encoded size and value count of a value built only from property-list types, or nil if it holds
/// anything else (nil, NSNull, custom classes, non-finite numbers, non-String keys), nests more than `maxLevels`
/// containers, or holds more than `maxNodes` values. Stops at the first violation.
func prMeasureNodes(_ value: Any, maxLevels: Int = 64, maxNodes: Int = Int.max) -> (bytes: Int, nodes: Int)? {
    var nodes = 0
    func walk(_ value: Any, _ level: Int) -> Int? {
        nodes += 1
        if nodes > maxNodes { return nil }
        if let s = value as? String { return s.utf8.count + 2 }
        if let d = value as? Data { return d.count }
        if value is Date { return 8 }
        if let n = value as? NSNumber { return n.doubleValue.isFinite ? 8 : nil }
        if let a = value as? [Any] {
            if level >= maxLevels { return nil }
            var total = 2
            for item in a {
                guard let n = walk(item, level + 1) else { return nil }
                total += n + 1
            }
            return total
        }
        if let d = value as? [AnyHashable: Any] {
            if level >= maxLevels { return nil }
            var total = 2
            for (k, v) in d {
                guard let key = k as? String, let n = walk(v, level + 1) else { return nil }
                total += key.utf8.count + n + 4
            }
            return total
        }
        return nil
    }
    return walk(value, 0).map { ($0, nodes) }
}

func prMeasure(_ value: Any) -> Int? { prMeasureNodes(value)?.bytes }

/// The size of a record the catalog may serve: plain data, within the record byte, node and nesting caps.
func prMeasureRecord(_ record: [String: Any]) -> (bytes: Int, nodes: Int)? {
    guard let m = prMeasureNodes(record, maxLevels: PresetRelay.maxRecordDepth, maxNodes: PresetRelay.maxRecordNodes),
        m.bytes <= PresetRelay.maxRecordBytes
    else { return nil }
    return m
}

/// A strict integer: not a Bool, not a fractional number. nil for anything else.
func prStrictInt(_ value: Any?) -> Int? {
    guard let n = value as? NSNumber else { return nil }
    if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
    if CFNumberIsFloatType(n) {
        let d = n.doubleValue
        guard d.isFinite, d == d.rounded(), abs(d) < 9e15 else { return nil }
        return Int(d)
    }
    return n.intValue
}

/// A string with sorted keys, so equal contents give equal text. For revision hashing.
func prCanonical(_ value: Any) -> String {
    if let s = value as? String { return "s" + String(s.utf8.count) + ":" + s }
    if let d = value as? Data { return "d" + d.base64EncodedString() }
    if let d = value as? Date { return "t\(d.timeIntervalSince1970)" }
    if let n = value as? NSNumber { return CFGetTypeID(n) == CFBooleanGetTypeID() ? "b\(n.boolValue)" : "n\(n)" }
    if let a = value as? [Any] { return "[" + a.map(prCanonical).joined(separator: ",") + "]" }
    if let d = value as? [AnyHashable: Any] {
        return "{"
            + d.compactMap { k, v in (k as? String).map { ($0, v) } }.sorted { $0.0 < $1.0 }
            .map { "\($0.0.utf8.count):\($0.0)=\(prCanonical($0.1))" }.joined(separator: ",") + "}"
    }
    return "?"
}

// MARK: - Access levels (spec 3.1)

public enum PRAccess: Int, Comparable {
    case catalog = 1, audition, insight, open
    public static func < (a: PRAccess, b: PRAccess) -> Bool { a.rawValue < b.rawValue }
    public var name: String { ["", "catalog", "audition", "insight", "open"][rawValue] }
    public init?(name: String) {
        switch name {
        case "catalog": self = .catalog
        case "audition": self = .audition
        case "insight": self = .insight
        case "open": self = .open
        default: return nil
        }
    }
    /// The lowest level at which an operation is offered (spec 6). nil for unknown operations, including `vendor.*`.
    public static func level(ofOp op: String) -> PRAccess? {
        switch op {
        case "hello", "list", "get", "collections", "collection": return .catalog
        case "load", "current", "entitled", "events", "referenceState": return .audition
        case "params": return .insight
        case "exportState": return .open
        default: return nil
        }
    }
}

// MARK: - Throttle (spec 3.2)

/// At most `perMinute` uses in any sliding 60 s window. `perMinute <= 0` means no limit. Thread-safe.
public final class PRThrottle {
    private let lock = NSLock()
    private var uses: [Date] = []
    private var perMinute: Int
    public init(perMinute: Int = 0) { self.perMinute = perMinute }
    public var limit: Int {
        lock.lock()
        defer { lock.unlock() }
        return perMinute
    }
    /// Records a use and returns 0 if allowed; otherwise how many milliseconds the caller must wait (and records
    /// nothing).
    public func tryUse(now: Date = Date()) -> Int {
        lock.lock()
        defer { lock.unlock() }
        if perMinute <= 0 { return 0 }
        uses.removeAll { now.timeIntervalSince($0) >= 60 }
        if uses.count < perMinute {
            uses.append(now)
            return 0
        }
        let waitSeconds = uses[0].addingTimeInterval(60).timeIntervalSince(now)
        return max(1, Int((waitSeconds * 1000).rounded(.up)))
    }
    /// Gives back the most recent use: a request that turned out not to reach the load path (spec 3.2) does not spend
    /// allowance.
    public func refund() {
        lock.lock()
        defer { lock.unlock() }
        if !uses.isEmpty { uses.removeLast() }
    }
}

// MARK: - Replies

/// `{"ok":false,"error":{"code":...,"message":...,"retryAfterMs":N}}`. Codes: spec appendix B
/// (unsupported, not_found, busy, rate_limited, denied, bad_request, not_available, not_entitled, needs_authorization,
/// unsaved, failed). `rate_limited` always carries `retryAfterMs` (at least 1). `reason` is optional and only for
/// needs_authorization: expired | not_activated | offline | revoked | other.
public func prError(_ code: String, _ message: String, retryAfterMs: Int = 0, reason: String? = nil) -> [String: Any] {
    var e: [String: Any] = ["code": code, "message": message]
    if let reason { e["reason"] = reason }
    let wait = code == "rate_limited" ? max(1, retryAfterMs) : retryAfterMs
    if wait > 0 { e["retryAfterMs"] = wait }
    return ["ok": false, "error": e]
}

/// One page of an array, or an error reply.
public struct PRPage<T> {
    public var items: [T] = []
    public var next: String?
    public var error: [String: Any]?
}

/// Pages an array. The cursor is opaque to the host: `"<offset>:<revision>"`. A cursor that is malformed or was not
/// issued here is `bad_request`; one whose revision is no longer `revision` is `bad_request` with the message
/// `stale_cursor`. It never restarts silently. `limit`: absent -> `defaultLimit`; above `pageMax` -> `pageMax`; below 1
/// or not an integer -> `bad_request`. With `measures` (one size and value count per item) a page also stops before it
/// would pass `PresetRelay.pageByteBudget` bytes or `PresetRelay.maxPageNodes` values; it always holds at least one
/// item.
public func prPage<T>(
    _ items: [T], request: [AnyHashable: Any], revision: String, pageMax: Int = PresetRelay.maxPageSize,
    defaultLimit: Int = 100
) -> PRPage<T> {
    prPage(items, request: request, revision: revision, pageMax: pageMax, defaultLimit: defaultLimit, measures: nil)
}

func prPage<T>(
    _ items: [T], request: [AnyHashable: Any], revision: String, pageMax: Int, defaultLimit: Int,
    measures: [(bytes: Int, nodes: Int)]?
) -> PRPage<T> {
    var start = 0
    if let raw = request["cursor"] {
        guard let cursor = raw as? String, let colon = cursor.firstIndex(of: ":"),
            cursor[cursor.startIndex..<colon].allSatisfy({ $0.isASCII && $0.isNumber }),
            let offset = Int(cursor[cursor.startIndex..<colon]), offset < items.count
        else {
            return PRPage(error: prError("bad_request", "unknown cursor"))
        }
        guard cursor[cursor.index(after: colon)...] == revision else {
            return PRPage(error: prError("bad_request", "stale_cursor"))
        }
        start = offset
    }
    var n = min(defaultLimit, pageMax)
    if let raw = request["limit"] {
        guard let asked = prStrictInt(raw), asked >= 1 else {
            return PRPage(error: prError("bad_request", "limit must be an integer of at least 1"))
        }
        n = min(asked, pageMax)
    }
    n = max(1, n)
    guard start < items.count else { return PRPage() }
    var end = min(items.count, start + n)
    if let measures, end > start + 1 {
        var bytes = 0
        var nodes = 0
        for i in start..<end {
            bytes += measures[i].bytes
            nodes += measures[i].nodes
            if i > start && (bytes > PresetRelay.pageByteBudget || nodes > PresetRelay.maxPageNodes) {
                end = i
                break
            }
        }
    }
    return PRPage(items: Array(items[start..<end]), next: end < items.count ? "\(end):\(revision)" : nil)
}

/// Checks a reply before it leaves the plugin: plain data only, within the reply cap, and a `state` that is well-formed
/// base64. Anything else becomes a `failed` error reply.
public func prFinalize(_ reply: [String: Any]) -> [String: Any] {
    guard let size = prMeasure(reply) else {
        return prError("failed", "the reply held a value that cannot cross the channel")
    }
    if size > PresetRelay.maxReplyBytes {
        return prError("failed", "the reply is larger than \(PresetRelay.maxReplyBytes) bytes")
    }
    if let state = reply["state"] as? String, !prIsValidBase64(state) {
        return prError("failed", "the reply state is not valid base64")
    }
    return reply
}

// MARK: - The Audio Unit v3 doorway

/// Your plugin implements this. Called off the audio thread, possibly from several threads at once, possibly in another
/// process than your host app. Hop to the thread you use for preset changes.
public protocol PresetRelayHandler: AnyObject {
    /// The level you share (spec 3.1). The channel refuses operations above it with `unsupported`.
    var access: PRAccess { get }
    /// Reply to `request` (`request["op"]` is a String). Return `["ok": true, ...]` or `prError(...)`.
    func handle(_ request: [String: Any]) -> [String: Any]
}

/// The object a host talks to. Return it from `messageChannel(for:)` when the name is `PresetRelay.channelName`.
/// Every reply passes `prFinalize`; `vendor.*` operations go to the handler without a level check.
public final class PresetRelayChannel: NSObject, AUMessageChannel {
    public var callHostBlock: CallHostBlock?
    private let handler: PresetRelayHandler
    public init(handler: PresetRelayHandler) { self.handler = handler }

    public func callAudioUnit(_ message: [AnyHashable: Any]) -> [AnyHashable: Any] {
        guard let op = message["op"] as? String else { return prError("bad_request", "request needs a string \"op\"") }
        if !op.hasPrefix("vendor.") {
            guard let need = PRAccess.level(ofOp: op) else { return prError("unsupported", "unknown operation \(op)") }
            guard handler.access >= need else {
                return prError(
                    "unsupported", "\(op) needs level \(need.name); this plugin shares \(handler.access.name)")
            }
        }
        var request: [String: Any] = [:]
        for (key, value) in message {
            if let key = key as? String { request[key] = value }
        }
        return prFinalize(handler.handle(request))
    }
}

// MARK: - Running work on the main thread

private final class PRMainJob<T> {
    private let lock = NSLock()
    private var state = 0  // 0 pending, 1 started, 2 cancelled
    var value: T?
    /// True if the block may run; false once the caller gave up.
    func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if state == 2 { return false }
        state = 1
        return true
    }
    /// True if the job was still pending and is now cancelled.
    func cancel() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if state != 0 { return false }
        state = 2
        return true
    }
}

enum PRMainResult<T> {
    case done(T)
    /// The caller gave up before the block started; it never runs.
    case notStarted
    /// The block started and did not finish in time; it cannot be stopped.
    case running
}

/// Runs `body` on the main thread and waits up to `timeout` seconds for its result. A request that arrives on the main
/// thread runs `body` directly, since waiting for itself would deadlock. A block that has not started by the deadline
/// never runs.
func prRunOnMainResult<T>(timeout: TimeInterval, _ body: @escaping () -> T) -> PRMainResult<T> {
    if Thread.isMainThread { return .done(body()) }
    let done = DispatchSemaphore(value: 0)
    let job = PRMainJob<T>()
    DispatchQueue.main.async {
        guard job.start() else { return }
        job.value = body()
        done.signal()
    }
    if done.wait(timeout: .now() + timeout) == .success, let v = job.value { return .done(v) }
    if job.cancel() { return .notStarted }
    if done.wait(timeout: .now() + 0.05) == .success, let v = job.value { return .done(v) }
    return .running
}

/// For plugins whose preset changes must happen on the main thread: `prRunOnMainResult` as an optional. nil when the
/// main thread did not finish within `timeout` seconds; reply `busy` then. Never call this from the audio thread.
public func prRunOnMain<T>(timeout: TimeInterval = 5, _ body: @escaping () -> T) -> T? {
    if case .done(let v) = prRunOnMainResult(timeout: timeout, body) { return v }
    return nil
}

// MARK: - Events (pull model, spec 6 `events`)

/// A small thread-safe queue for the `events` operation. `post` from anywhere; answer an `events` request with
/// `reply(since:revision:)`. The cursor is `"<queue id>:<n>"`, opaque to the host. The first call (no cursor) only
/// establishes the cursor and returns no events. A cursor the queue did not issue, an unparseable one, or one older
/// than the oldest kept event gets a single `catalogChanged` event carrying the current revision and a current `next`,
/// so a host never misses a change silently.
public final class PREventQueue {
    private let lock = NSLock()
    private let token = String(UInt32.random(in: 1...UInt32.max), radix: 16)
    private var seq = 0
    private var dropped = 0
    private var items: [(seq: Int, event: [String: Any])] = []
    private let capacity: Int
    public init(capacity: Int = 256) { self.capacity = max(1, capacity) }

    /// Queues an event. Returns false (and queues nothing) if it lacks a field its type requires.
    @discardableResult
    public func post(_ event: [String: Any]) -> Bool {
        guard let type = event["type"] as? String else { return false }
        let needs: [String]
        switch type {
        case "presetChanged", "loaded": needs = ["id"]
        case "loadFailed": needs = ["id", "error"]
        case "catalogChanged": needs = ["revision"]
        case "authorizationChanged": needs = ["state"]
        default: needs = []
        }
        guard needs.allSatisfy({ event[$0] != nil }), prMeasure(event) != nil else { return false }
        lock.lock()
        defer { lock.unlock() }
        seq += 1
        items.append((seq, event))
        if items.count > capacity {
            let extra = items.count - capacity
            dropped = items[extra - 1].seq
            items.removeFirst(extra)
        }
        return true
    }

    public func reply(since cursor: Any?, revision: String) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let now = "\(token):\(seq)"
        guard let cursor else { return ["ok": true, "events": [[String: Any]](), "next": now] }
        let parts = (cursor as? String)?.split(separator: ":", omittingEmptySubsequences: false) ?? []
        guard parts.count == 2, parts[0] == token, let from = Int(parts[1]), from >= dropped, from <= seq else {
            return [
                "ok": true, "events": [["type": "catalogChanged", "revision": revision] as [String: Any]], "next": now,
            ]
        }
        let out = items.filter { $0.seq > from }.prefix(100)
        return ["ok": true, "events": out.map { $0.event }, "next": "\(token):\(out.last?.seq ?? from)"]
    }
}

// MARK: - Revision (spec 6 `hello.revision`)

/// A revision string from the things that change your catalog: pass each source as text, e.g. "name|size|modified" for
/// every file, plus a version string. Same input gives the same output; any change gives a different one (FNV-1a, 64
/// bit).
public func prRevision(_ parts: [String]) -> String {
    var h: UInt64 = 0xcbf29ce484222325
    for part in parts {
        for b in part.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        h = (h ^ 0x1f) &* 0x100000001b3
    }
    return String(h, radix: 16)
}
/// "name|size|modified" for a file, for `prRevision`. Returns the path alone if the file cannot be read.
public func prFileStamp(_ url: URL) -> String {
    let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
    return "\(url.lastPathComponent)|\(v?.fileSize ?? -1)|\(v?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
}

// MARK: - PRCatalog

// The one-file way in. Give it your presets and it answers hello, list, get, collections, collection, load, current,
// entitled, referenceState and events, including paging, limits, the throttle, unsaved-edit protection, async loads and
// the main-thread hop. You write closures that return your data and never touch the protocol. Everything is optional
// except `records`.
//
//     let catalog = PRCatalog(name: "My Synth", id: "com.me.mysynth", access: .audition)
//     catalog.records  = { myPresets.map { ["id": $0.id, "name": $0.name, "categories": [[$0.category]]] } }
//     catalog.load     = { id in mySynth.select(id) ? .ok : .notFound }       // runs on the main thread by default
//     catalog.current  = { (mySynth.currentID, mySynth.hasUnsavedEdits) }
//     // in your AUAudioUnit subclass:
//     override func messageChannel(for name: String) -> any AUMessageChannel {
//         name == PresetRelay.channelName ? PresetRelayChannel(handler: catalog) : super.messageChannel(for: name)
//     }
//
// Keep ONE PRCatalog for the whole process (a static/global), not one per audio-unit instance: it holds the throttle
// and the event queue. `records` is called on every request, so return a cached array; it may be called from any
// thread.
public enum PRLoadResult {
    case ok, notFound, notAvailable, notEntitled, busy
    /// The maker's policy refuses this request (spec 6.4: `denied`).
    case denied
    /// The user owns it but the plugin must be authorized or re-authorized in its own window (spec 6). `reason`:
    /// expired | not_activated | offline | revoked | other.
    case needsAuthorization(reason: String?)
    case failed(String)
}

/// What the host asked for besides the id.
public struct PRLoadOptions: Sendable {
    /// `reveal:true`: also show the preset in the plugin's own window; a plugin that cannot ignores it.
    public var reveal = false
}

/// A small state that points at a preset inside the plugin (spec 6, 5.2.3). Restored through your own state API it must
/// load that preset from your own library; never the program, samples or anything decrypted. At most 8192 base64
/// characters (6144 bytes).
public struct PRReference {
    public var state: Data
    public var stateKind: String
    public var requires: [[String: Any]]?
    public init(state: Data, stateKind: String, requires: [[String: Any]]? = nil) {
        self.state = state
        self.stateKind = stateKind
        self.requires = requires
    }
}
public enum PRReferenceResult { case ok(PRReference), failure(PRLoadResult) }

public final class PRCatalog: PresetRelayHandler, @unchecked Sendable {
    // Safe to share: every mutable field is behind a lock, and the closures are set before the catalog is handed out.
    public let events = PREventQueue()
    private let stateLock = NSLock()
    private var on = true
    private var stopped = false
    private var accessLevel: PRAccess
    private var pending = 0

    /// The level shared. Safe to change at any time.
    public var access: PRAccess {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return accessLevel
        }
        set {
            stateLock.lock()
            accessLevel = newValue
            stateLock.unlock()
        }
    }
    /// Kill switch: while false every request gets an `unsupported` error with no `relay` key, so a host concludes the
    /// plugin does not take part. Wire it to a build flag and/or a user setting; it can be flipped at any time from any
    /// thread.
    public var isEnabled: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return on
        }
        set {
            stateLock.lock()
            on = newValue
            stateLock.unlock()
        }
    }

    public var kind = "instrument"  // instrument | effect | midi-effect | other
    public var version: String?
    /// Also write the catalog revision into the state marker. Off by default: the revision changes on any catalog change,
    /// which would change the saved state bytes although the preset did not.
    public var markerRevision = false
    public var idStability = "permanent"  // permanent | per-install | session
    public var policy: [String: Any]?  // spec 3.4, advisory
    // spec 7: [{id, name, rights?, policy?}] for packs that carry rights or policy
    public var packs: [[String: Any]]? { didSet { invalidateCache() } }
    public var fieldDefs: [[String: Any]]?
    public var timeoutMs = 10_000  // what you promise to answer within, at most 60000
    public var pageMax = PresetRelay.maxPageSize  // largest page; `limit` above it is clamped
    // run `load`, `current` and `referenceState` on the main thread (waits; replies busy if main does not answer)
    public var loadsOnMainThread = true
    public var supportsAsyncLoad = false  // honour `async:true` on load: reply pending, post loaded/loadFailed events

    // required; each needs a string `id` (1...512 bytes, no NUL) and `name`
    public var records: () -> [[String: Any]] = { [] } { didSet { invalidateCache() } }
    /// Default: a hash of the contents of records, collections and packs. A custom closure must change whenever any
    /// value `list`, `get`, `collections`, `collection` or `hello.packs` returns changes.
    public var revision: (() -> String)? { didSet { invalidateCache() } }
    // false while you are still building your catalog: every op but hello/events answers busy
    public var isReady: () -> Bool = { true }
    // [{id, name, kind, presetIds?}]; none -> `collections` and `collection` are not offered
    public var collections: () -> [[String: Any]] = { [] } { didSet { invalidateCache() } }
    public var load: ((String) -> PRLoadResult)?  // apply the preset; return only after it has taken effect
    /// Like `load`, and used instead of it when set: also receives `reveal`.
    public var loadWithOptions: ((String, PRLoadOptions) -> PRLoadResult)?
    public var current: (() -> (id: String?, modified: Bool))?
    /// Rights of the preset loaded right now (spec 7.1), e.g. ["level": "restricted", "pack": "vintage-brass"]; nil
    /// when unspecified or free. Include presets the user picked in your own browser.
    public var currentRights: (() -> [String: Any]?)?
    /// Whether the plugin is authorized right now (spec 6): ["state": "ok"] or ["state": "needed", "reason":
    /// "expired"]. Plugin-wide, not per instance. Reported in `hello` and `current`; while "needed", `load` answers
    /// needs_authorization. nil = say nothing.
    public var authorization: (() -> [String: Any]?)?
    /// Optional (level 2): a small state that points at the preset inside the plugin, so a host's saved patch can
    /// reopen on it without containing it. Offered as `referenceState`.
    public var referenceState: ((String) -> PRReferenceResult)?
    // item (pack or preset id) -> owned | not_owned | unknown; local only
    public var entitled: (([String]) -> [String: String])?
    /// First look at every request after the size check, including `vendor.<name>.<op>` operations. Return nil to let
    /// the catalog answer.
    public var intercept: (([String: Any]) -> [String: Any]?)?

    private let throttle: PRThrottle
    private let pluginName: String
    private let pluginID: String
    private let loadLock = NSLock()
    private let workQueue = DispatchQueue(label: "presetrelay.loads")
    private let workGroup = DispatchGroup()

    public init(name: String, id: String, access: PRAccess = .catalog, loadsPerMinute: Int = 10) {
        pluginName = name
        pluginID = id
        accessLevel = access
        throttle = PRThrottle(perMinute: loadsPerMinute)
    }
    deinit { shutdown() }

    /// Stops accepting work (new requests answer `failed`), drops queued async loads and waits up to `timeout` seconds
    /// for a running one. Call it from the plugin's destructor.
    public func shutdown(timeout: TimeInterval = 5) {
        stateLock.lock()
        stopped = true
        stateLock.unlock()
        _ = workGroup.wait(timeout: .now() + timeout)
    }
    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    /// The Audio Unit state marker (spec Appendix E.4) for the preset `current` reports, or nil for none. Put it under
    /// the top-level key "PresetRelay" of the state dictionary your Audio Unit returns (`fullState`, and an overridden
    /// `fullStateForDocument`), and when you restore state drop that key and write it again from what you actually
    /// loaded. Nil when the catalog is off, stopped or not ready, `current` is not offered or the access level is below
    /// audition, `idStability` is "session", `current` reports no catalog id, a load is running, or the dictionary
    /// would reach 1 KiB. `modified` is what `current` reports. `revision` is written only when `markerRevision` is
    /// true (default false): it comes from `revision`, else from the records, and is left out when longer than 256
    /// bytes. `current` and `records` run on the calling thread, never hopped to the main thread: they must be safe to
    /// call from there, and cheap (state is saved often). Do not call this from inside your `load`, `current` or `referenceState` closures.
    public func stateMarker() -> [String: Any]? {
        guard access >= .audition, idStability != "session", let preset = loadedPreset() else { return nil }
        var marker: [String: Any] = ["relay": 1, "id": preset.id, "modified": preset.modified]
        if markerRevision {
            let rev = revision?() ?? snapshot().revision
            if (1...256).contains(rev.utf8.count) { marker["revision"] = rev }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: marker), data.count < 1024 else { return nil }
        return marker
    }

    /// The name of the preset `current` reports, for the ordinary current-preset name (spec Appendix E.5), or "" for
    /// none: the Audio Unit v3 `currentPreset` (number -1) and the `name` key of the state dictionary. The text comes
    /// from the catalog record; control characters become spaces, the ends are trimmed and it is cut to 128 bytes on a
    /// character boundary. Empty when the catalog is off, stopped or not ready, `current` is not offered, it reports no
    /// catalog id, or a load is running. Same threading rules as `stateMarker()`.
    public func currentPresetName() -> String {
        guard let preset = loadedPreset(),
            let name = preset.items.first(where: { ($0["id"] as? String) == preset.id })?["name"] as? String
        else { return "" }
        return prDisplayName(name)
    }

    // The preset `current` reports when it is a catalog preset. Without a main-thread hop a load that runs elsewhere
    // holds loadLock, so a busy lock gives nil at once instead of waiting.
    private func loadedPreset() -> (id: String, modified: Bool, items: [[String: Any]])? {
        guard isEnabled, !isStopped, let current, isReady() else { return nil }
        let locks = !loadsOnMainThread
        if locks && !loadLock.try() { return nil }
        let now = current()
        if locks { loadLock.unlock() }
        guard let id = now.id, prIsValidID(id) else { return nil }
        let snap = snapshot()
        guard snap.index[id] != nil else { return nil }
        return (id, now.modified, snap.items)
    }

    // What the replies are built from. Built once per `revision` value; without a `revision` closure a snapshot is
    // reused for two seconds, so a request does not re-run `records()` and re-hash the catalog, and the pages of one
    // listing agree.
    private struct Snapshot {
        let stamp: Date
        let key: String?
        let items: [[String: Any]]
        let measures: [(bytes: Int, nodes: Int)]
        let index: [String: Int]
        let collections: [[String: Any]]
        let packs: [[String: Any]]?
        let revision: String
    }
    private var cached: Snapshot?
    private let cacheLock = NSLock()

    /// Call when the catalog changed and no `revision` closure tells the catalog so (setting `records`, `collections`,
    /// `packs` or `revision` does it for you). Without it a change shows up within two seconds.
    public func invalidateCache() {
        cacheLock.lock()
        cached = nil
        cacheLock.unlock()
    }

    private func snapshot() -> Snapshot {
        let key = revision?()
        cacheLock.lock()
        let hit = cached
        cacheLock.unlock()
        if let s = hit, key != nil ? s.key == key : Date().timeIntervalSince(s.stamp) < 2 { return s }
        let (items, measures) = validRecords()
        let cols = validCollections()
        let packs = validPacks()
        let rev =
            key
            ?? prRevision(
                ["r"] + items.map(prCanonical) + ["c"] + cols.map(prCanonical) + ["p"] + (packs ?? []).map(prCanonical))
        var index: [String: Int] = [:]
        for (i, item) in items.enumerated() { index[item["id"] as? String ?? ""] = i }
        let s = Snapshot(
            stamp: Date(), key: key, items: items, measures: measures, index: index, collections: cols, packs: packs,
            revision: rev)
        cacheLock.lock()
        cached = s
        cacheLock.unlock()
        return s
    }

    // Records with a valid id and a name; duplicates, records that are not plain data and records over the record caps
    // (size, value count, nesting) are dropped, so one record can never make a page fail.
    private func validRecords() -> ([[String: Any]], [(bytes: Int, nodes: Int)]) {
        var seen = Set<String>()
        var items: [[String: Any]] = []
        var measures: [(bytes: Int, nodes: Int)] = []
        for record in records() {
            guard let id = record["id"] as? String, prIsValidID(id), record["name"] is String,
                let m = prMeasureRecord(record), seen.insert(id).inserted
            else { continue }
            items.append(record)
            measures.append(m)
        }
        return (items, measures)
    }
    private func validCollections() -> [[String: Any]] {
        var seen = Set<String>()
        return collections().filter {
            guard let id = $0["id"] as? String, prIsValidID(id), $0["name"] is String, prMeasure($0) != nil else {
                return false
            }
            return seen.insert(id).inserted
        }
    }
    private func validPacks() -> [[String: Any]]? {
        packs?.filter { (($0["id"] as? String).map(prIsValidID) ?? false) && prMeasure($0) != nil }
    }
    private func requestID(_ value: Any?) -> String? {
        guard let id = value as? String, prIsValidID(id) else { return nil }
        return id
    }

    private var hopTimeout: TimeInterval { max(1, Double(min(timeoutMs, 60_000)) / 1000 - 0.5) }

    private enum Hop<T> {
        case done(T)
        /// The work never started (the thread did not answer, or the catalog was shut down): nothing happened.
        case notStarted
        /// The work started and did not finish in time.
        case running
    }

    // Runs plugin code on the thread the plugin asked for. Work queued before `shutdown()` and not started yet is
    // skipped.
    private func hop<T>(_ timeout: TimeInterval, _ body: @escaping () -> T) -> Hop<T> {
        if loadsOnMainThread {
            switch prRunOnMainResult(timeout: timeout, { [self] () -> T? in isStopped ? nil : body() }) {
            case .done(let v): return v.map { .done($0) } ?? .notStarted
            case .notStarted: return .notStarted
            case .running: return .running
            }
        }
        guard loadLock.lock(before: Date(timeIntervalSinceNow: timeout)) else { return .notStarted }
        defer { loadLock.unlock() }
        return isStopped ? .notStarted : .done(body())
    }

    /// Answers one request. Every reply has passed `prFinalize`.
    public func handle(_ r: [String: Any]) -> [String: Any] {
        prFinalize(route(r))
    }

    private func route(_ r: [String: Any]) -> [String: Any] {
        if !isEnabled { return prError("unsupported", "the PresetRelay is switched off in this plugin") }
        if isStopped { return prError("unsupported", "the PresetRelay is switched off in this plugin") }
        guard let size = prMeasure(r) else {
            return prError("bad_request", "the request holds a value that is not plain data")
        }
        if size > PresetRelay.maxRequestBytes {
            return prError("bad_request", "the request is larger than \(PresetRelay.maxRequestBytes) bytes")
        }
        if let answer = intercept?(r) { return answer }
        guard let opName = r["op"] as? String, !opName.isEmpty else {
            return prError("bad_request", "request needs a string \"op\"")
        }
        guard let need = PRAccess.level(ofOp: opName) else {
            return prError("unsupported", "unknown operation \(opName)")
        }
        if access < need {
            return prError("unsupported", "\(opName) needs level \(need.name); this plugin shares \(access.name)")
        }
        let ready = isReady()
        if !ready && opName != "hello" && opName != "events" {
            return prError("busy", "the catalog is still being built")
        }

        switch opName {
        case "hello":
            let snap = ready ? snapshot() : nil
            let items = snap?.items ?? []
            let cols = snap?.collections ?? []
            var ops = ["hello", "list", "get"]
            if !cols.isEmpty { ops += ["collections", "collection"] }
            if access >= .audition {
                if load != nil { ops.append("load") }
                if current != nil { ops.append("current") }
                if entitled != nil { ops.append("entitled") }
                if referenceState != nil { ops.append("referenceState") }
                ops.append("events")
            }
            var limits: [String: Any] = [
                "pageMax": pageMax, "timeoutMs": min(timeoutMs, 60_000), "loadsPerMinute": throttle.limit,
            ]
            if supportsAsyncLoad { limits["loadMode"] = "async" }
            var plugin: [String: Any] = ["name": pluginName, "id": pluginID, "kind": kind]
            if let version { plugin["version"] = version }
            var reply: [String: Any] = [
                "ok": true, "relay": 1, "plugin": plugin, "access": access.name, "ops": ops,
                "revision": snap?.revision ?? "building", "idStability": idStability, "limits": limits,
            ]
            if ready { reply["counts"] = ["presets": items.count] } else { reply["building"] = true }
            if let policy { reply["policy"] = policy }
            if let auth = authorization?() { reply["authorization"] = auth }
            if let packs = snap?.packs { reply["packs"] = packs }
            if let fieldDefs { reply["fieldDefs"] = fieldDefs }
            return reply
        case "list":
            let snap = snapshot()
            let rev = snap.revision
            let page = prPage(
                snap.items, request: r, revision: rev, pageMax: pageMax, defaultLimit: 100, measures: snap.measures)
            if let error = page.error { return error }
            var presets = page.items
            if let keep = r["fields"] as? [String] {
                let allowed = Set(keep + ["id", "name"])
                presets = presets.map { $0.filter { allowed.contains($0.key) } }
            }
            var reply: [String: Any] = ["ok": true, "presets": presets, "revision": rev]
            if let next = page.next { reply["next"] = next }
            return reply
        case "get":
            guard let id = requestID(r["id"]) else { return prError("bad_request", "get needs a valid id") }
            let snap = snapshot()
            guard let at = snap.index[id] else { return prError("not_found", "no such id") }
            return ["ok": true, "preset": snap.items[at]]
        case "collections":
            let snap = snapshot()
            let cols = snap.collections
            if cols.isEmpty { return prError("unsupported", "this plugin has no collections") }
            let rev = snap.revision
            let page = prPage(
                cols.map { $0.filter { $0.key != "presetIds" } }, request: r, revision: rev, pageMax: pageMax)
            if let error = page.error { return error }
            var reply: [String: Any] = ["ok": true, "collections": page.items]
            if let next = page.next { reply["next"] = next }
            return reply
        case "collection":
            let snap = snapshot()
            let cols = snap.collections
            if cols.isEmpty { return prError("unsupported", "this plugin has no collections") }
            guard let id = requestID(r["id"]) else { return prError("bad_request", "collection needs a valid id") }
            guard let c = cols.first(where: { ($0["id"] as? String) == id }) else {
                return prError("not_found", "no such collection")
            }
            let ids = ((c["presetIds"] as? [Any]) ?? []).compactMap { $0 as? String }
            let page = prPage(ids, request: r, revision: snap.revision, pageMax: pageMax)
            if let error = page.error { return error }
            var out = c
            out["presetIds"] = page.items
            var reply: [String: Any] = ["ok": true, "collection": out]
            if let next = page.next { reply["next"] = next }
            return reply
        case "load":
            guard load != nil || loadWithOptions != nil else {
                return prError("unsupported", "this plugin does not load by id")
            }
            guard let id = requestID(r["id"]) else { return prError("bad_request", "load needs a valid id") }
            for key in ["discardEdits", "async", "reveal"] {
                if let v = r[key], !(v is Bool) { return prError("bad_request", "\(key) must be a boolean") }
            }
            let snap = snapshot()
            if let refusal = refusal(forID: id, in: snap) { return refusal }
            if current != nil, (r["discardEdits"] as? Bool) != true {
                guard
                    case .done(let cur) = hop(
                        hopTimeout, { [self] () -> (id: String?, modified: Bool) in current?() ?? (nil, false) })
                else {
                    return prError("busy", "try again shortly")
                }
                if cur.modified {
                    return prError("unsaved", "loading would discard unsaved edits; retry with discardEdits:true")
                }
            }
            let options = PRLoadOptions(reveal: (r["reveal"] as? Bool) == true)
            let async = supportsAsyncLoad && (r["async"] as? Bool) == true
            if async && !reserveSlot() { return prError("busy", "too many loads are waiting") }
            let wait = throttle.tryUse()
            if wait > 0 {
                if async { releaseSlot() }
                return prError("rate_limited", "too many loads", retryAfterMs: wait)
            }
            if async {
                workQueue.async { [self] in
                    defer { releaseSlot() }
                    if isStopped { return }
                    let result = runLoad(id, options, timeout: 60)
                    if case .ok = result {
                        events.post(["type": "loaded", "id": id])
                    } else {
                        events.post(["type": "loadFailed", "id": id, "error": loadReply(result)["error"] ?? [:]])
                    }
                }
                return ["ok": true, "pending": true]
            }
            return loadReply(runLoad(id, options, timeout: hopTimeout))
        case "current":
            guard let current else { return prError("unsupported", "not implemented") }
            guard case .done(let c) = hop(hopTimeout, { current() }) else {
                return prError("busy", "try again shortly")
            }
            var reply: [String: Any] = ["ok": true, "modified": c.modified]
            if let id = c.id, prIsValidID(id) { reply["id"] = id }
            if let rights = currentRights?() { reply["rights"] = rights }
            if let auth = authorization?() { reply["authorization"] = auth }
            return reply
        case "entitled":
            guard let entitled else { return prError("unsupported", "not implemented") }
            let packs = r["packs"], ids = r["ids"]
            if packs == nil && ids == nil { return prError("bad_request", "entitled needs packs or ids") }
            var asked: [String] = []
            var seen = Set<String>()
            for list in [packs, ids] {
                guard let list else { continue }
                guard let strings = list as? [String], strings.allSatisfy(prIsValidID) else {
                    return prError("bad_request", "packs and ids must be arrays of valid ids")
                }
                // One entry per distinct item (spec 6): a plugin builds its answer from this list and may key a map by
                // it.
                for item in strings where seen.insert(item).inserted { asked.append(item) }
            }
            if asked.count > 2000 { return prError("bad_request", "too many items") }
            let known = entitled(asked)
            var answer: [String: String] = [:]
            for item in asked {
                let status = known[item] ?? "unknown"
                answer[item] = ["owned", "not_owned", "unknown"].contains(status) ? status : "unknown"
            }
            return ["ok": true, "entitled": answer]
        case "referenceState":
            guard let referenceState else { return prError("unsupported", "not implemented") }
            guard let id = requestID(r["id"]) else { return prError("bad_request", "referenceState needs a valid id") }
            if let refusal = refusal(forID: id, in: snapshot()) { return refusal }
            let refWait = throttle.tryUse()
            if refWait > 0 {
                return prError("rate_limited", "too many loads and reference states", retryAfterMs: refWait)
            }
            let result: PRReferenceResult
            switch hop(hopTimeout, { referenceState(id) }) {
            case .done(let v): result = v
            case .notStarted:
                throttle.refund()
                return prError("busy", "try again shortly")
            case .running: return prError("busy", "try again shortly")
            }
            switch result {
            case .failure(let why):
                if refundsAllowance(why) { throttle.refund() }
                return loadReply(why)
            case .ok(let ref):
                guard !ref.state.isEmpty, !ref.stateKind.isEmpty else {
                    return prError("failed", "the plugin returned no usable reference state")
                }
                let encoded = ref.state.base64EncodedString()
                guard encoded.utf8.count <= PresetRelay.maxStateChars else {
                    return prError(
                        "failed", "the reference state is larger than \(PresetRelay.maxStateChars) base64 characters")
                }
                var reply: [String: Any] = [
                    "ok": true, "state": encoded, "stateKind": ref.stateKind, "portability": "reference",
                ]
                if let req = ref.requires, !req.isEmpty { reply["requires"] = req }
                return reply
            }
        case "events":
            let rev = ready ? snapshot().revision : "building"
            return events.reply(since: r["since"], revision: rev)
        default:
            return prError("unsupported", "not implemented")
        }
    }

    // Spec 6.4 rule 8, as far as the catalog can know it before it spends allowance: not_found, not_available (the
    // record says `available:false`), needs_authorization. Only the plugin's `load` knows not_entitled and denied (and
    // any other not_available); it answers them after unsaved and rate_limited, and the allowance is given back.
    private func refusal(forID id: String, in snap: Snapshot) -> [String: Any]? {
        guard let at = snap.index[id] else { return prError("not_found", "no such id") }
        if (snap.items[at]["available"] as? Bool) == false { return loadReply(.notAvailable) }
        if let auth = authorization?(), (auth["state"] as? String) == "needed" {
            return loadReply(.needsAuthorization(reason: auth["reason"] as? String))
        }
        return nil
    }

    // A request that never reached the plugin's load, or that the plugin refused before changing anything, uses no
    // allowance.
    private func refundsAllowance(_ result: PRLoadResult) -> Bool {
        switch result {
        case .notFound, .notAvailable, .notEntitled, .needsAuthorization, .denied, .busy: return true
        case .ok, .failed: return false
        }
    }

    // Calls the plugin's load on its thread. The allowance is already spent; `refundsAllowance` and a load that never
    // started give it back.
    private func runLoad(_ id: String, _ options: PRLoadOptions, timeout: TimeInterval) -> PRLoadResult {
        let work: () -> PRLoadResult = { [self] in
            if let loadWithOptions { return loadWithOptions(id, options) }
            return load?(id) ?? .notFound
        }
        let result: PRLoadResult
        switch hop(timeout, work) {
        case .done(let v): result = v
        case .notStarted:
            throttle.refund()
            return .busy
        case .running: return .busy
        }
        if refundsAllowance(result) { throttle.refund() }
        return result
    }

    private func reserveSlot() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if pending >= PresetRelay.maxPendingLoads { return false }
        pending += 1
        workGroup.enter()
        return true
    }
    private func releaseSlot() {
        stateLock.lock()
        pending -= 1
        stateLock.unlock()
        workGroup.leave()
    }

    private func loadReply(_ result: PRLoadResult) -> [String: Any] {
        switch result {
        case .ok: return ["ok": true]
        case .notFound: return prError("not_found", "no such id")
        case .notAvailable: return prError("not_available", "its content is not installed on this machine")
        case .notEntitled: return prError("not_entitled", "the user does not own this pack")
        case .needsAuthorization(let reason):
            let known = ["expired", "not_activated", "offline", "revoked"]
            return prError(
                "needs_authorization", "open the plugin to authorize it",
                reason: reason.map { known.contains($0) ? $0 : "other" })
        case .denied: return prError("denied", "the plugin's policy does not allow this")
        case .busy: return prError("busy", "try again shortly")
        case .failed(let why): return prError("failed", why)
        }
    }
}
