// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Talks to one plugin instance over a `RelayTransport` and returns cleaned data (HOSTING.md sections 2 to 4).
/// One call at a time: the client keeps unsynchronised state (cached hello, load history).
public final class RelayClient {
    private let transport: RelayTransport
    private let sanitizer: Sanitizer
    private let defaults: HostDefaults
    private let clock: RelayClock
    private let hostName: String
    private let hostVersion: String
    private var cached: Hello?
    private var unsupported: Set<String> = []
    private var loadTimes: [Date] = []
    private var rateLimitedUntil: Date?

    private struct Restart: Error { let why: String }

    /// What one listing may spend waiting: shared by all its pages and restarts, so a plugin that answers slowly or
    /// says `busy` or `rate_limited` on every page still ends it.
    private final class Patience {
        let deadline: Date
        var busy = 0
        var limited = 0
        init(deadline: Date) { self.deadline = deadline }
    }

    private func newPatience() -> Patience {
        Patience(deadline: clock.now().addingTimeInterval(defaults.listingDeadline))
    }
    private static let knownCodes: Set<String> = [
        "unsupported", "not_found", "busy", "rate_limited", "denied", "bad_request", "not_available",
        "not_entitled", "needs_authorization", "unsaved", "failed",
    ]

    public init(
        transport: RelayTransport, caps: HostCaps = .reference, defaults: HostDefaults = .reference,
        clock: RelayClock = .system, hostName: String = "PresetRelayHost", hostVersion: String = "1",
        keepRaw: Bool = false
    ) {
        self.transport = transport
        self.sanitizer = Sanitizer(caps: caps, keepRaw: keepRaw)
        self.defaults = defaults
        self.clock = clock
        self.hostName = hostName
        self.hostVersion = hostVersion
    }

    /// The last accepted `hello`, with `authorization` removed.
    public var cachedHello: Hello? { cached }

    // MARK: hello

    /// Asks `hello`. While the plugin reports `building` it asks again on the same instance, every
    /// `helloRetryInterval`, for up to `helloRetryBudget`; then it throws `busy`.
    @discardableResult
    public func hello() async throws -> Hello {
        let tries = Int((defaults.helloRetryBudget / defaults.helloRetryInterval).rounded())
        var n = 0
        // Why: a helper that already asked `hello` while loading saves one round trip; used once, then ask again.
        var early = cached == nil ? await transport.prefetchedHello() : nil
        while true {
            let reply: [String: Any]
            if let e = early {
                reply = e
                early = nil
            } else {
                reply = try await send("hello", ["host": ["name": hostName, "version": hostVersion]])
            }
            if JSON.bool(reply["ok"]) == false { throw errorValue(JSON.dict(reply["error"])) }
            guard JSON.int(reply["relay"]) == 1, let h = sanitizer.hello(reply) else {
                throw RelayError.notParticipating
            }
            if h.building {
                if n >= tries { throw RelayError.plugin(code: "busy", message: "still building", retryAfterMs: nil) }
                n += 1
                await clock.sleep(defaults.helloRetryInterval)
                continue
            }
            var stored = h
            stored.authorization = nil
            cached = stored
            unsupported = []
            return h
        }
    }

    private func known() async throws -> Hello {
        if let h = cached { return h }
        return try await hello()
    }

    private func ready(_ op: String) async throws -> Hello {
        let h = try await known()
        if unsupported.contains(op) || !h.ops.contains(op) {
            throw RelayError.plugin(code: "unsupported", message: "op not offered", retryAfterMs: nil)
        }
        return h
    }

    // MARK: catalog

    /// The whole catalog. A revision change between pages or a stale cursor restarts it, at most
    /// `listingRestarts` times; any other failure throws and keeps nothing.
    public func listAll(maxPresets: Int? = nil) async throws -> Listing {
        let h = try await ready("list")
        var restarts = 0
        let patience = Patience(deadline: clock.now().addingTimeInterval(defaults.listingDeadline))
        while true {
            do {
                return try await listOnce(h, maxPresets: maxPresets, restarts: restarts, patience)
            } catch let r as Restart {
                restarts += 1
                if restarts > defaults.listingRestarts {
                    throw RelayError.protocolViolation("listing restarted \(restarts) times: \(r.why)")
                }
            }
        }
    }

    private func listOnce(_ h: Hello, maxPresets: Int?, restarts: Int, _ patience: Patience) async throws -> Listing {
        let caps = sanitizer.caps
        var presets: [Preset] = []
        var ids = Set<String>()
        var drops = DropCounts()
        var revision: String?
        var pages = 0
        var truncated = false
        var bytes = 0
        let limit = max(1, min(defaults.pageLimit, h.limits.pageMax ?? defaults.pageLimit))
        let hitCap = try await paged("list", ["limit": limit], restartOnBadCursor: true, patience) { r in
            pages += 1
            guard let rev = JSON.string(r["revision"]), !rev.isEmpty else {
                throw RelayError.protocolViolation("list reply without revision")
            }
            if let first = revision, first != rev { throw Restart(why: "revision changed") }
            revision = rev
            guard let items = JSON.array(r["presets"]) else {
                throw RelayError.protocolViolation("list reply without presets")
            }
            for item in items {
                guard let size = JSON.encodedSize(item, limit: caps.recordBytes) else { drops.overLimit += 1; continue }
                bytes += size
                if bytes > caps.listingBytes { drops.overLimit += 1; truncated = true; continue }
                if presets.count >= caps.presets { drops.overLimit += 1; truncated = true; continue }
                switch sanitizer.record(item) {
                case .dropped(let reason): drops[keyPath: reason] += 1
                case .preset(let p):
                    if ids.insert(p.id).inserted { presets.append(p) } else { drops.duplicate += 1 }
                }
            }
            if let m = maxPresets, presets.count >= m {
                truncated = truncated || presets.count > m || r["next"] != nil
                presets = Array(presets.prefix(m))
                return false
            }
            return !truncated
        }
        guard let rev = revision else { throw RelayError.protocolViolation("empty listing") }
        return Listing(
            presets: presets, revision: rev, drops: drops, truncated: truncated || hitCap,
            pages: pages, restarts: restarts)
    }

    public func get(id: String) async throws -> Preset {
        _ = try await ready("get")
        try checkID(id)
        let r = try await call("get", ["id": id])
        guard case .preset(let p) = sanitizer.record(r["preset"] as Any) else {
            throw RelayError.protocolViolation("get reply without a valid preset")
        }
        return p
    }

    public func collections() async throws -> [PresetCollection] {
        _ = try await ready("collections")
        var out: [PresetCollection] = []
        var seen = Set<String>()
        try await paged("collections", [:], restartOnBadCursor: false, newPatience()) { r in
            guard let items = JSON.array(r["collections"]) else {
                throw RelayError.protocolViolation("collections reply without collections")
            }
            for item in items where out.count < sanitizer.caps.collections {
                if let c = sanitizer.collection(item), seen.insert(c.id).inserted { out.append(c) }
            }
            return out.count < sanitizer.caps.collections
        }
        return out
    }

    /// One collection with all its member ids (paged under the listing rules).
    public func collection(id: String) async throws -> PresetCollection {
        _ = try await ready("collection")
        try checkID(id)
        var result: PresetCollection?
        var members: [String] = []
        try await paged("collection", ["id": id], restartOnBadCursor: false, newPatience()) { r in
            guard var c = sanitizer.collection(r["collection"]),
                let list = JSON.array(JSON.dict(r["collection"])?["presetIds"])
            else {
                throw RelayError.protocolViolation("collection reply without a collection")
            }
            members += list.compactMap { JSON.string($0) }.filter { sanitizer.isValidID($0) }
            c.presetIds = []
            result = result ?? c
            return members.count < sanitizer.caps.presets
        }
        guard var c = result else { throw RelayError.protocolViolation("collection reply without a collection") }
        c.presetIds = Array(members.prefix(sanitizer.caps.presets))
        return c
    }

    // MARK: audition

    public func current() async throws -> Current {
        _ = try await ready("current")
        return sanitizer.current(try await call("current"))
    }

    /// Ownership per asked item. Without the op every item is `unknown` and nothing is sent (spec 8).
    public func entitled(packs: [String] = [], ids: [String] = []) async throws -> [String: Entitlement] {
        let asked = Array(Set(packs + ids))
        if asked.isEmpty { return [:] }
        // Why: a plugin answers one entry per distinct item, so a string named in both lists is asked once, as a pack.
        let packSet = Set(packs)
        let idSet = Set(ids).subtracting(packSet)
        let h = try await known()
        if unsupported.contains("entitled") || !h.ops.contains("entitled") {
            return Dictionary(uniqueKeysWithValues: asked.map { ($0, Entitlement.unknown) })
        }
        for s in asked { try checkID(s) }
        var args: [String: Any] = [:]
        if !packSet.isEmpty { args["packs"] = packSet.sorted() }
        if !idSet.isEmpty { args["ids"] = idSet.sorted() }
        let r = try await call("entitled", args)
        let map = JSON.dict(r["entitled"]) ?? [:]
        return Dictionary(
            uniqueKeysWithValues: asked.map { key in
                (key, JSON.string(map[key]).flatMap { Entitlement(rawValue: $0) } ?? .unknown)
            })
    }

    /// Pull events. Start without `since`, then pass back each batch's `next`.
    public func events(since: String? = nil) async throws -> EventBatch {
        _ = try await ready("events")
        var args: [String: Any] = [:]
        if let since { args["since"] = since }
        let r = try await call("events", args)
        guard let next = JSON.string(r["next"]), !next.isEmpty else {
            throw RelayError.protocolViolation("events reply without next")
        }
        let events = (JSON.array(r["events"]) ?? []).prefix(sanitizer.caps.events).compactMap {
            sanitizer.event($0) { self.errorValue($0) }
        }
        return EventBatch(events: Array(events), next: next)
    }

    /// Loads a preset into the plugin's instance and checks it took effect: polls `current` every
    /// `loadPollInterval` for up to `loadPollBudget`. Keeps to `limits.loadsPerMinute` and to a `rate_limited` wait.
    public func load(
        id: String, discardEdits: Bool = false, reveal: Bool = false, async wantsAsync: Bool = false
    )
        async throws -> LoadResult
    {
        let h = try await ready("load")
        try checkID(id)
        if let until = rateLimitedUntil, clock.now() < until {
            let ms = max(1, Int((until.timeIntervalSince(clock.now()) * 1000).rounded(.up)))
            throw RelayError.plugin(code: "rate_limited", message: "waiting", retryAfterMs: ms)
        }
        let useAsync =
            wantsAsync && h.limits.loadMode == .async && h.ops.contains("events") && !unsupported.contains("events")
        var cursor: String?
        if useAsync { cursor = try await events().next }
        if let perMinute = h.limits.loadsPerMinute { await throttle(perMinute) }
        var args: [String: Any] = ["id": id]
        if discardEdits { args["discardEdits"] = true }
        if reveal { args["reveal"] = true }
        if useAsync { args["async"] = true }
        let r: [String: Any]
        do {
            r = try await call("load", args)
        } catch let e as RelayError {
            if case .plugin("rate_limited", _, let ms?) = e {
                rateLimitedUntil = clock.now().addingTimeInterval(Double(ms) / 1000)
            }
            throw e
        }
        if useAsync, JSON.bool(r["pending"]) == true, let cursor {
            return try await awaitLoaded(id: id, since: cursor, h)
        }
        return await verify(id: id, h)
    }

    private func throttle(_ perMinute: Int) async {
        var now = clock.now()
        loadTimes.removeAll { now.timeIntervalSince($0) >= defaults.loadWindow }
        if loadTimes.count >= perMinute {
            let oldest = loadTimes[loadTimes.count - perMinute]
            await clock.sleep(defaults.loadWindow - now.timeIntervalSince(oldest))
            now = clock.now()
            loadTimes.removeAll { now.timeIntervalSince($0) >= defaults.loadWindow }
        }
        loadTimes.append(clock.now())
    }

    private func verify(id: String, _ h: Hello) async -> LoadResult {
        guard h.ops.contains("current"), !unsupported.contains("current") else {
            return LoadResult(verification: .unverified, current: nil)
        }
        let polls = Int((defaults.loadPollBudget / defaults.loadPollInterval).rounded())
        var last: Current?
        for n in 0...polls {
            guard let reply = try? await call("current"), JSON.bool(reply["ok"]) != false else {
                return LoadResult(verification: .unverified, current: last)
            }
            let cur = sanitizer.current(reply)
            if cur.id == id { return LoadResult(verification: .verified, current: cur) }
            last = cur
            if n < polls { await clock.sleep(defaults.loadPollInterval) }
        }
        return LoadResult(verification: last?.id == nil ? .unverified : .mismatch, current: last)
    }

    private func awaitLoaded(id: String, since: String, _ h: Hello) async throws -> LoadResult {
        let polls = Int((Double(h.limits.timeoutMs) / 1000 / defaults.loadPollInterval).rounded())
        var cursor = since
        let deadline = clock.now().addingTimeInterval(defaults.loadDeadline)
        for _ in 0...polls {
            if clock.now() >= deadline { break }
            let batch = try await events(since: cursor)
            cursor = batch.next
            for e in batch.events {
                switch e {
                case .loaded(let got) where got == id: return await verify(id: id, h)
                case .loadFailed(let got, let error) where got == id: throw error
                default: break
                }
            }
            await clock.sleep(defaults.loadPollInterval)
        }
        return LoadResult(verification: .pending, current: nil)
    }

    // MARK: state

    /// A small pointer state (at most `stateChars` of base64) that makes the plugin load that preset itself.
    public func referenceState(id: String) async throws -> StateBlob {
        _ = try await ready("referenceState")
        try checkID(id)
        return try stateBlob(try await call("referenceState", ["id": id]), maxChars: sanitizer.caps.stateChars)
    }

    /// The preset's saved state without loading it (level 4). Do not use it for a preset `current` reports as
    /// restricted or private, or for `capture: deny` (spec 7.1).
    public func exportState(id: String) async throws -> StateBlob {
        _ = try await ready("exportState")
        try checkID(id)
        return try stateBlob(try await call("exportState", ["id": id]), maxChars: sanitizer.caps.replyBytes)
    }

    private func stateBlob(_ r: [String: Any], maxChars: Int) throws -> StateBlob {
        guard let data = sanitizer.base64(r["state"], maxChars: maxChars),
            let kind = JSON.string(r["stateKind"]), !kind.isEmpty
        else {
            throw RelayError.protocolViolation("state reply without valid state and stateKind")
        }
        let parts = (JSON.array(r["parts"]) ?? []).prefix(sanitizer.caps.listItems).compactMap { item -> StatePart? in
            guard let d = JSON.dict(item), let pid = JSON.string(d["id"]), sanitizer.isValidID(pid),
                let bytes = sanitizer.base64(d["state"], maxChars: maxChars), let k = JSON.string(d["stateKind"])
            else { return nil }
            return StatePart(id: pid, state: bytes, stateKind: sanitizer.text(k, limit: 128))
        }
        let (portability, requires) = sanitizer.stateInfo(r)
        return StateBlob(
            state: data, stateKind: sanitizer.text(kind, limit: 128), portability: portability,
            requires: requires, parts: Array(parts))
    }

    // MARK: plumbing

    private func checkID(_ id: String) throws {
        if !sanitizer.isValidID(id) { throw RelayError.protocolViolation("invalid id") }
    }

    /// Sends one request; returns the reply as is.
    private func send(_ op: String, _ args: [String: Any]) async throws -> [String: Any] {
        var request = args
        request["op"] = op
        request["v"] = 1
        guard JSONSerialization.isValidJSONObject(request),
            let size = try? JSONSerialization.data(withJSONObject: request).count,
            size <= sanitizer.caps.requestBytes
        else {
            throw RelayError.protocolViolation("request is not JSON or over \(sanitizer.caps.requestBytes) bytes")
        }
        let timeout = Double(cached?.limits.timeoutMs ?? defaults.timeoutMs) / 1000
        do {
            let reply = try await transport.send(request, timeout: timeout)
            guard JSON.isWithinLimits(reply) else {
                throw RelayError.protocolViolation("reply nests too deeply or holds too many values")
            }
            return reply
        } catch let e as RelayError {
            throw e
        } catch {
            throw RelayError.transport(String(describing: error))
        }
    }

    /// Sends a request and returns the `ok:true` reply; an `ok:false` reply throws the mapped error.
    private func call(_ op: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let r = try await send(op, args)
        switch JSON.bool(r["ok"]) {
        case true?: return r
        case false?:
            let e = errorValue(JSON.dict(r["error"]))
            if e.pluginCode == "unsupported" { unsupported.insert(op) }
            throw e
        case nil: throw RelayError.protocolViolation("reply without ok")
        }
    }

    /// An error object as `RelayError.plugin`: unknown codes become `failed`, `rate_limited` always carries a
    /// positive wait, and text is cleaned. `reason` and other keys are not passed on.
    func errorValue(_ e: [String: Any]?) -> RelayError {
        var code = JSON.string(e?["code"]) ?? "failed"
        if !RelayClient.knownCodes.contains(code) { code = "failed" }
        let msg = JSON.string(e?["message"]).map { sanitizer.text($0, limit: sanitizer.caps.messageChars) }
        var retry = JSON.int(e?["retryAfterMs"]).flatMap { $0 > 0 ? min($0, defaults.retryAfterCeilingMs) : nil }
        if code == "rate_limited" { retry = retry ?? defaults.retryAfterMs }
        return .plugin(code: code, message: (msg?.isEmpty ?? true) ? nil : msg, retryAfterMs: retry)
    }

    /// Pages through `list`, `collections` or `collection`. `handle` returns false to stop. `busy` is waited
    /// out, up to `helloRetryBudget` in all; `rate_limited` is waited out a few times, then the call stops; the whole
    /// call ends with `timeout` after `listingDeadline`. Returns true when the page cap ended it. A repeated cursor throws.
    @discardableResult
    private func paged(
        _ op: String, _ args: [String: Any], restartOnBadCursor: Bool, _ patience: Patience,
        handle: ([String: Any]) throws -> Bool
    ) async throws -> Bool {
        var cursor: String?
        var seen = Set<String>()
        var pages = 0
        while true {
            if pages >= sanitizer.caps.pages { return true }
            var request = args
            if let cursor { request["cursor"] = cursor }
            let r: [String: Any]
            do {
                r = try await waiting(op, request, patience)
            } catch RelayError.plugin("bad_request", _, _) where cursor != nil && restartOnBadCursor {
                throw Restart(why: "cursor refused")
            }
            pages += 1
            if try !handle(r) { return false }
            guard r["next"] != nil else { return false }
            guard let next = JSON.string(r["next"]), !next.isEmpty else {
                throw RelayError.protocolViolation("invalid next cursor")
            }
            if !seen.insert(next).inserted || next == cursor { throw RelayError.protocolViolation("repeated cursor") }
            cursor = next
        }
    }

    private func waiting(_ op: String, _ args: [String: Any], _ patience: Patience) async throws -> [String: Any] {
        let busyTries = Int((defaults.helloRetryBudget / defaults.helloRetryInterval).rounded())
        while true {
            if clock.now() >= patience.deadline { throw RelayError.timeout }
            do {
                return try await call(op, args)
            } catch let e as RelayError {
                switch e {
                case .plugin("busy", _, _) where patience.busy < busyTries:
                    patience.busy += 1
                    await clock.sleep(defaults.helloRetryInterval)
                case .plugin("rate_limited", _, let ms?)
                where patience.limited < defaults.listingRateLimits && ms <= defaults.maxRetryWaitMs
                    && clock.now().addingTimeInterval(Double(ms) / 1000) < patience.deadline:
                    patience.limited += 1
                    await clock.sleep(Double(ms) / 1000)
                default:
                    throw e
                }
            }
        }
    }
}
