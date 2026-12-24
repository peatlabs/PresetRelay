// SPDX-License-Identifier: Apache-2.0
import Foundation

@testable import PresetRelayHost

/// A plugin built from test-vectors/catalog.fixture.json that follows spec 6.4 for the requests the dialogue sends.
final class FixtureStub: @unchecked Sendable {
    private let lock = NSLock()
    private let fixture: Dict
    private let now: @Sendable () -> Date
    private var loads: [Date] = []
    private var loaded: String?
    let revision = "fixture-rev"

    init(now: @escaping @Sendable () -> Date = { Date() }) throws {
        fixture = try loadJSON(repoRoot.appendingPathComponent("test-vectors/catalog.fixture.json")) as! Dict
        self.now = now
    }

    private var presets: [Dict] { fixture["presets"] as! [Dict] }
    private func bad(_ code: String, _ extra: Dict = [:]) -> Dict { errorReply(code, extra) }

    private func validID(_ v: Any?) -> String? {
        guard let s = v as? String, !s.isEmpty, s.utf8.count <= 512, !s.utf8.contains(0) else { return nil }
        return s
    }

    /// An offset cursor "<n>:<revision>"; nil when the plugin did not issue it.
    private func offset(_ v: Any?) -> Int?? {
        guard let v else { return .some(nil) }
        guard let s = v as? String, s.hasSuffix(":" + revision), let n = Int(s.dropLast(revision.count + 1)) else {
            return nil
        }
        return .some(n)
    }

    func handle(_ r: Any) -> Dict {
        lock.lock(); defer { lock.unlock() }
        guard let r = r as? Dict, let op = r["op"] as? String else { return bad("bad_request") }
        switch op {
        case "hello":
            return [
                "ok": true, "relay": 1, "plugin": fixture["plugin"] as Any, "access": fixture["access"] as Any,
                "ops": ["hello", "list", "get", "collections", "collection", "load", "current", "entitled", "events"],
                "revision": revision, "counts": ["presets": presets.count], "limits": fixture["limits"] as Any,
            ]
        case "list", "collections":
            var size = presets.count
            if let l = r["limit"] {
                guard let n = JSON.int(l), n >= 1 else { return bad("bad_request") }
                size = n
            }
            if op == "collections" {
                let cols = (fixture["collections"] as! [Dict]).map { $0.filter { $0.key != "presetIds" } }
                return ["ok": true, "collections": cols]
            }
            guard let off = offset(r["cursor"]), let start = off ?? 0 as Int? else { return bad("bad_request") }
            let end = min(presets.count, start + size)
            var out: Dict = ["ok": true, "presets": Array(presets[min(start, end)..<end]), "revision": revision]
            if end < presets.count { out["next"] = "\(end):\(revision)" }
            return out
        case "get":
            guard let id = validID(r["id"]) else { return bad("bad_request") }
            guard let p = presets.first(where: { $0["id"] as? String == id }) else { return bad("not_found") }
            return ["ok": true, "preset": p]
        case "collection":
            guard let id = validID(r["id"]), r["cursor"] == nil else { return bad("bad_request") }
            guard let c = (fixture["collections"] as! [Dict]).first(where: { $0["id"] as? String == id }) else {
                return bad("not_found")
            }
            return ["ok": true, "collection": c]
        case "current":
            var out: Dict = ["ok": true]
            if let id = loaded {
                out["id"] = id
                out["modified"] = false
                if let rights = (fixture["currentRights"] as? Dict)?[id] { out["rights"] = rights }
            }
            return out
        case "events":
            if r["since"] == nil { return ["ok": true, "events": [], "next": "e:1"] }
            if let s = r["since"] as? String, s.hasPrefix("e:"), let n = Int(s.dropFirst(2)) {
                return ["ok": true, "events": [], "next": "e:\(n + 1)"]
            }
            return ["ok": true, "events": [["type": "catalogChanged", "revision": revision]], "next": "e:1"]
        case "entitled":
            let map = fixture["entitled"] as! [String: String]
            let ids = (r["ids"] as? [String]) ?? [], packs = (r["packs"] as? [String]) ?? []
            if ids.isEmpty && packs.isEmpty { return bad("bad_request") }
            var out: [String: String] = [:]
            for p in packs { out[p] = map[p] ?? "unknown" }
            for i in ids { out[i] = map[i] ?? (presets.contains { $0["id"] as? String == i } ? "owned" : "unknown") }
            return ["ok": true, "entitled": out]
        case "load":
            guard let id = validID(r["id"]) else { return bad("bad_request") }
            guard presets.contains(where: { $0["id"] as? String == id }) else { return bad("not_found") }
            let t = now()
            loads.removeAll { t.timeIntervalSince($0) >= 60 }
            if loads.count >= ((fixture["limits"] as? Dict)?["loadsPerMinute"] as? Int ?? .max) {
                return bad("rate_limited", ["retryAfterMs": 60_000])
            }
            loads.append(t)
            loaded = id
            return ["ok": true]
        default:
            return bad("unsupported")
        }
    }
}
