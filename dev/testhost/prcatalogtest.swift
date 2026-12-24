// SPDX-License-Identifier: Apache-2.0
// Unit test for the Swift PRCatalog helper (no plugin needed).
// Build: swiftc -O -parse-as-library plugin/sdk/swift/PresetRelay.swift dev/testhost/prcatalogtest.swift -o <out> && <out>
import Foundation

var failures = 0
func check(_ name: String, _ ok: Bool) { print(ok ? "  PASS" : "  FAIL", name); if !ok { failures += 1 } }
func errCode(_ r: [String: Any]) -> String? { (r["error"] as? [String: Any])?["code"] as? String }
func errMsg(_ r: [String: Any]) -> String? { (r["error"] as? [String: Any])?["message"] as? String }
func opsOf(_ r: [String: Any]) -> [String] { (r["ops"] as? [String]) ?? [] }
func idsOf(_ r: [String: Any]) -> [String] { ((r["presets"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String } }

func makeCatalog(count: Int = 5, loads: Int = 100) -> PRCatalog {
    let c = PRCatalog(name: "T", id: "com.t", access: .audition, loadsPerMinute: loads)
    c.records = { (1...count).map { ["id": "a/\($0)", "name": "S\($0)", "tags": ["x"]] } }
    return c
}

@main struct PRCatalogTest {
    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        basics()
        paging()
        collections()
        building()
        referenceState()
        throttleOrder()
        vendorOps()
        events()
        caps()
        idLimits()
        concurrency()
        marker()
        loadChecks()
        recordCaps()
        ruleVectors()
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
    }

    // test-vectors/host-rules.json: the helper's id rule must match the host's.
    static func ruleVectors() {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("test-vectors/host-rules.json")
        guard let data = try? Data(contentsOf: url),
            let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let ids = doc["ids"] as? [[String: Any]]
        else { return check("host-rules.json is readable", false) }
        for v in ids {
            let id = v["id"] as! String
            check("id rule: \(v["why"] as! String)", prIsValidID(id) == (v["ok"] as! Bool))
        }
    }

    static func loadChecks() {
        // entitled gets each distinct item once, even when an id is in both lists.
        let e = makeCatalog()
        var asked: [String] = []
        e.entitled = { items in
            asked = items
            return Dictionary(uniqueKeysWithValues: items.map { ($0, "owned") })
        }
        let both = e.handle(["op": "entitled", "packs": ["a/1", "p1"], "ids": ["a/1", "a/2", "a/2"]])
        check("entitled with a repeated item reaches the plugin once", asked == ["a/1", "p1", "a/2"] && (both["entitled"] as? [String: String])?.count == 3)

        // Spec 6.4 rule 8 order, for what the catalog can know: not_available, needs_authorization, unsaved, rate_limited.
        let c = PRCatalog(name: "T", id: "com.t", access: .audition, loadsPerMinute: 2)
        c.loadsOnMainThread = false
        c.records = {
            [["id": "a/1", "name": "One"], ["id": "a/2", "name": "Two", "available": false], ["id": "a/3", "name": "Three"],
             ["id": "a/4", "name": "Four"]]
        }
        var loads = 0
        var reveals: [Bool] = []
        var modified = true
        var currentCalls = 0
        c.loadWithOptions = { id, o in
            loads += 1
            reveals.append(o.reveal)
            return id == "a/4" ? .denied : .ok
        }
        c.current = { currentCalls += 1; return (nil, modified) }
        check("load: not_available comes before unsaved", errCode(c.handle(["op": "load", "id": "a/2"])) == "not_available")
        check("load: unsaved edits are refused before the plugin loads", errCode(c.handle(["op": "load", "id": "a/1"])) == "unsaved" && loads == 0)
        let before = currentCalls
        check("load: reveal reaches the plugin", (c.handle(["op": "load", "id": "a/1", "discardEdits": true, "reveal": true])["ok"] as? Bool) == true && reveals == [true])
        check("load: discardEdits does not ask current", currentCalls == before)
        check("load: reveal must be a boolean", errCode(c.handle(["op": "load", "id": "a/1", "reveal": "yes"])) == "bad_request")
        check("load: the plugin can answer denied", errCode(c.handle(["op": "load", "id": "a/4", "discardEdits": true])) == "denied")
        check("load: denied gives the allowance back", (c.handle(["op": "load", "id": "a/1", "discardEdits": true])["ok"] as? Bool) == true
              && errCode(c.handle(["op": "load", "id": "a/1", "discardEdits": true])) == "rate_limited")
        modified = false

        // referenceState follows the same order and spends nothing when refused.
        let r = PRCatalog(name: "R", id: "com.r", access: .audition, loadsPerMinute: 1)
        r.loadsOnMainThread = false
        r.records = { [["id": "a/1", "name": "One"]] }
        var needed = true
        var refCalls = 0
        r.authorization = { ["state": needed ? "needed" : "ok"] }
        r.referenceState = { _ in refCalls += 1; return .ok(PRReference(state: Data("x".utf8), stateKind: "k")) }
        check("referenceState: needs_authorization first, plugin not called", errCode(r.handle(["op": "referenceState", "id": "a/1"])) == "needs_authorization" && refCalls == 0)
        needed = false
        check("referenceState: the refusal spent no allowance", (r.handle(["op": "referenceState", "id": "a/1"])["ok"] as? Bool) == true)

        // A request that answers busy because the thread was occupied spends no allowance and never runs later.
        let b = PRCatalog(name: "B", id: "com.b", access: .audition, loadsPerMinute: 2)
        b.loadsOnMainThread = false
        b.records = { [["id": "a/1", "name": "One"]] }
        var ran = 0
        let gate = DispatchSemaphore(value: 0)
        let first = DispatchSemaphore(value: 0)
        b.load = { _ in
            ran += 1
            if ran == 1 { first.signal(); gate.wait() }
            return .ok
        }
        DispatchQueue.global().async { _ = b.handle(["op": "load", "id": "a/1"]) }
        first.wait()
        check("busy: a load behind a running one answers busy", errCode(b.handle(["op": "load", "id": "a/1"])) == "busy")
        gate.signal()
        Thread.sleep(forTimeInterval: 0.2)
        check("busy: the late request never ran", ran == 1)
        check("busy: it spent no allowance", (b.handle(["op": "load", "id": "a/1"])["ok"] as? Bool) == true
              && errCode(b.handle(["op": "load", "id": "a/1"])) == "rate_limited")

        // current never reports an id the catalog would refuse.
        let k = makeCatalog()
        k.loadsOnMainThread = false
        k.current = { (String(repeating: "x", count: 600), false) }
        check("current leaves out an invalid id", k.handle(["op": "current"])["id"] == nil)
    }

    static func recordCaps() {
        func nested(_ n: Int) -> Any { n == 0 ? "x" : [nested(n - 1)] }
        let c = PRCatalog(name: "C", id: "com.c", access: .catalog)
        c.records = {
            var out: [[String: Any]] = [["id": "ok", "name": "Ok"]]
            out.append(["id": "deep61", "name": "D", "d": nested(61)])
            out.append(["id": "deep62", "name": "D", "d": nested(62)])
            out.append(["id": "big", "name": "B", "x": String(repeating: "a", count: PresetRelay.maxRecordBytes)])
            out.append(["id": "wide", "name": "W", "x": [Int](repeating: 0, count: PresetRelay.maxRecordNodes + 1)])
            return out
        }
        let ids = idsOf(c.handle(["op": "list"]))
        check("record caps: 61 nested arrays pass, 62, an over-size and an over-wide record are dropped", ids == ["ok", "deep61"])
        check("record caps: hello counts what list returns", ((c.handle(["op": "hello"])["counts"] as? [String: Any])?["presets"] as? Int) == 2)

        let many = PRCatalog(name: "M", id: "com.m", access: .catalog)
        let blob = String(repeating: "a", count: 700_000)
        many.records = { (1...30).map { ["id": "r/\($0)", "name": "R\($0)", "x": blob] } }
        var got: [String] = []
        var cursor: String?
        var pages = 0
        repeat {
            var req: [String: Any] = ["op": "list", "limit": 30]
            if let cursor { req["cursor"] = cursor }
            let reply = many.handle(req)
            if errCode(reply) != nil { break }
            got += idsOf(reply)
            cursor = reply["next"] as? String
            pages += 1
        } while cursor != nil
        check("record caps: 30 records of 700 KB come back over several pages, none lost", got.count == 30 && pages > 1)
    }

    static func marker() {
        let c = makeCatalog()
        var now: String?
        var edited = false
        c.load = { id in now = id; return .ok }
        c.current = { (now, edited) }
        check("E.4 no marker before a catalog preset is loaded", c.stateMarker() == nil && c.currentPresetName() == "")
        _ = c.handle(["op": "load", "id": "a/2"])
        let m = c.stateMarker()
        check("E.4 marker names the loaded preset", (m?["id"] as? String) == "a/2" && (m?["relay"] as? Int) == 1)
        check("E.4 marker has no revision by default", (m?["modified"] as? Bool) == false && m?["revision"] == nil)
        c.markerRevision = true
        let mr = c.stateMarker()
        check("E.4 marker carries modified and, when asked, a revision", (mr?["modified"] as? Bool) == false && ((mr?["revision"] as? String)?.isEmpty == false))
        check("E.4 marker revision equals hello's", (mr?["revision"] as? String) == (c.handle(["op": "hello"])["revision"] as? String))
        edited = true
        check("E.4 marker reports edits", (c.stateMarker()?["modified"] as? Bool) == true)
        check("E.5 name is the record's name", c.currentPresetName() == "S2")
        now = "not/in/catalog"
        check("E.4 and E.5 give nothing for an id outside the catalog", c.stateMarker() == nil && c.currentPresetName() == "")
        now = "a/2"
        c.idStability = "session"
        check("E.4 no marker for session ids, the name still works", c.stateMarker() == nil && c.currentPresetName() == "S2")
        c.idStability = "permanent"
        c.access = .catalog
        check("E.4 no marker below audition", c.stateMarker() == nil)
        c.access = .audition
        c.revision = { String(repeating: "r", count: 257) }
        check("E.4 an over-long revision is left out", c.stateMarker() != nil && c.stateMarker()?["revision"] == nil)
        c.revision = nil
        c.markerRevision = false
        c.isReady = { false }
        check("E.4 and E.5 give nothing while building", c.stateMarker() == nil && c.currentPresetName() == "")
        c.isReady = { true }
        c.isEnabled = false
        check("E.4 and E.5 give nothing while disabled", c.stateMarker() == nil && c.currentPresetName() == "")
        c.isEnabled = true
        c.shutdown()
        check("E.4 and E.5 give nothing after shutdown", c.stateMarker() == nil && c.currentPresetName() == "")
        let long = PRCatalog(name: "N", id: "com.n", access: .audition)
        let hostile = "  \u{7}Lead\nPad " + String(repeating: "\u{1F3B9}", count: 60)
        long.records = { [["id": "n/1", "name": hostile]] }
        long.current = { ("n/1", false) }
        let name = long.currentPresetName()
        check("E.5 name is clean, trimmed and at most 128 bytes", name.hasPrefix("Lead Pad") && name.utf8.count <= 128 && !name.unicodeScalars.contains { $0.properties.generalCategory == .control })
        let lock = PRCatalog(name: "K", id: "com.k", access: .audition)
        lock.loadsOnMainThread = false
        lock.records = { [["id": "k/1", "name": "K"]] }
        lock.current = { ("k/1", false) }
        check("E.4 works without a main-thread hop", lock.stateMarker()?["id"] as? String == "k/1")
    }

    static func basics() {
        let c = makeCatalog()
        var current: String?
        var needAuth: String? = nil
        c.load = { id in if let n = needAuth { return .needsAuthorization(reason: n) }; current = id; return .ok }
        c.current = { (current, false) }
        let hello = c.handle(["op": "hello"])
        check("hello answers an integer relay", (hello["relay"] as? Int) == 1)
        check("D22 hello counts every record", ((hello["counts"] as? [String: Any])?["presets"] as? Int) == 5)
        check("hello reports pageMax", ((hello["limits"] as? [String: Any])?["pageMax"] as? Int) == 500)
        needAuth = "not_activated"
        let na = c.handle(["op": "load", "id": "a/3"])["error"] as? [String: Any]
        check("needs_authorization with its reason", (na?["code"] as? String) == "needs_authorization" && (na?["reason"] as? String) == "not_activated")
        needAuth = "nonsense"
        check("a reason outside the list becomes other", ((c.handle(["op": "load", "id": "a/3"])["error"] as? [String: Any])?["reason"] as? String) == "other")
        c.authorization = { ["state": "needed", "reason": "expired"] }
        check("hello and current report authorization", ((c.handle(["op": "hello"])["authorization"] as? [String: Any])?["state"] as? String) == "needed" && ((c.handle(["op": "current"])["authorization"] as? [String: Any])?["state"] as? String) == "needed")
        needAuth = nil
        check("load while authorization is needed answers needs_authorization", errCode(c.handle(["op": "load", "id": "a/3"])) == "needs_authorization")
        c.authorization = nil
        let low = PRCatalog(name: "L", id: "com.l", access: .catalog)
        low.records = { [["id": "a/1", "name": "S"]] }
        low.load = { _ in .ok }
        check("handle itself refuses an op above the access level", errCode(low.handle(["op": "load", "id": "a/1"])) == "unsupported")
        check("load then current agree", (c.handle(["op": "load", "id": "a/3"])["ok"] as? Bool) == true && (c.handle(["op": "current"])["id"] as? String) == "a/3")
        c.currentRights = { current == "a/3" ? ["level": "restricted", "pack": "demo"] : nil }
        check("current reports the rights of a restricted preset", ((c.handle(["op": "current"])["rights"] as? [String: Any])?["level"] as? String) == "restricted")
        _ = c.handle(["op": "load", "id": "a/1"])
        check("and none for a free one", c.handle(["op": "current"])["rights"] == nil)
        c.isEnabled = false
        let off = c.handle(["op": "hello"])
        check("kill switch: unsupported and no relay key", off["relay"] == nil && errCode(off) == "unsupported")
        c.isEnabled = true
        check("and comes back on", (c.handle(["op": "hello"])["relay"] as? Int) == 1)
        check("D20 search is not an operation", errCode(c.handle(["op": "search"])) == "unsupported" && PRAccess.level(ofOp: "search") == nil)
        check("an unknown op is unsupported", errCode(c.handle(["op": "nope"])) == "unsupported")
        check("a request without an op is bad_request", errCode(c.handle([:])) == "bad_request")

        // D4: the revision follows the contents, not only the ids
        var name = "S1"
        let r = PRCatalog(name: "R", id: "com.r")
        r.records = { [["id": "a/1", "name": name]] }
        let rev1 = r.handle(["op": "hello"])["revision"] as? String
        check("D4 list revision equals hello revision", (r.handle(["op": "list"])["revision"] as? String) == rev1)
        name = "Renamed"
        r.invalidateCache()
        check("D4 default revision changes when a name changes", (r.handle(["op": "hello"])["revision"] as? String) != rev1)
        r.packs = [["id": "p1", "name": "P"]]
        let rev2 = r.handle(["op": "hello"])["revision"] as? String
        r.packs = [["id": "p1", "name": "Q"]]
        check("D4 default revision changes when a pack changes", (r.handle(["op": "hello"])["revision"] as? String) != rev2)
        let d = PRCatalog(name: "D", id: "com.d")
        d.records = { [["id": "a/1", "name": "S"], ["id": "a/1", "name": "dup"], ["id": "a/2"], ["id": "", "name": "e"], ["id": "a/3", "name": "T", "bad": NSNull()]] }
        check("S7 duplicates, nameless, empty-id and non-plain-data records are dropped and not counted", ((d.handle(["op": "hello"])["counts"] as? [String: Any])?["presets"] as? Int) == 1)
        check("get and list agree for a retained record", idsOf(d.handle(["op": "list"])) == ["a/1"] && (d.handle(["op": "get", "id": "a/1"])["ok"] as? Bool) == true)
    }

    static func paging() {
        let c = makeCatalog()
        let first = c.handle(["op": "list", "limit": 2])
        let rev = first["revision"] as? String ?? ""
        check("D1 next is <offset>:<revision>", (first["next"] as? String) == "2:\(rev)")
        let second = c.handle(["op": "list", "limit": 2, "cursor": first["next"] as Any])
        check("D1 a cursor from the plugin continues the listing", idsOf(second) == ["a/3", "a/4"])
        let last = c.handle(["op": "list", "limit": 2, "cursor": second["next"] as Any])
        check("D1 the last page has no next", idsOf(last) == ["a/5"] && last["next"] == nil)
        for bad in ["garbage", "", "2", ":x", "-1:x", "x:y", "99:\(rev)", "2:\(rev)x"] {
            check("D1 cursor \"\(bad)\" is bad_request", errCode(c.handle(["op": "list", "cursor": bad])) == "bad_request")
        }
        check("D1 a non-string cursor is bad_request", errCode(c.handle(["op": "list", "cursor": 5])) == "bad_request")
        let stale = c.handle(["op": "list", "cursor": "2:old"])
        check("D1 a revision that is not current is bad_request stale_cursor", errCode(stale) == "bad_request" && errMsg(stale) == "stale_cursor")
        var n = 5
        let moving = PRCatalog(name: "M", id: "com.m")
        moving.records = { (1...n).map { ["id": "a/\($0)", "name": "S\($0)"] } }
        let cur = moving.handle(["op": "list", "limit": 2])["next"] as Any
        n = 6
        moving.invalidateCache()
        check("D1 a cursor from before a catalog change is stale_cursor", errMsg(moving.handle(["op": "list", "cursor": cur])) == "stale_cursor")

        for bad: Any in [0, -1, "3", 2.5, true, NSNull()] {
            check("D21 limit \(bad) is bad_request", errCode(c.handle(["op": "list", "limit": bad])) == "bad_request")
        }
        let small = makeCatalog(count: 5)
        small.pageMax = 3
        check("D21 limit above pageMax is clamped", idsOf(small.handle(["op": "list", "limit": 100])).count == 3)
        check("D21 absent limit stays within pageMax", idsOf(small.handle(["op": "list"])).count == 3)
        check("D21 hello states pageMax from the member", ((small.handle(["op": "hello"])["limits"] as? [String: Any])?["pageMax"] as? Int) == 3)

        let fields = c.handle(["op": "list", "fields": ["tags"]])
        let rec = (fields["presets"] as? [[String: Any]])?.first ?? [:]
        check("D2 fields keeps id and name and the named keys", Set(rec.keys) == ["id", "name", "tags"])
        let none = (c.handle(["op": "list", "fields": [String]()])["presets"] as? [[String: Any]])?.first ?? [:]
        check("D2 an empty fields list still keeps id and name", Set(none.keys) == ["id", "name"])
    }

    static func collections() {
        let c = makeCatalog()
        check("D3 no collections: not offered in ops", !opsOf(c.handle(["op": "hello"])).contains("collections") && !opsOf(c.handle(["op": "hello"])).contains("collection"))
        check("D3 no collections: collections is unsupported", errCode(c.handle(["op": "collections"])) == "unsupported")
        check("D3 no collections: collection is unsupported", errCode(c.handle(["op": "collection", "id": "x"])) == "unsupported")
        c.collections = { [["id": "c1", "name": "One", "kind": "set", "presetIds": ["a/1", "a/2", "a/3"]]] }
        check("D3 collections are offered once there are some", opsOf(c.handle(["op": "hello"])).contains("collections") && opsOf(c.handle(["op": "hello"])).contains("collection"))
        let list = (c.handle(["op": "collections"])["collections"] as? [[String: Any]]) ?? []
        check("D3 collections strips presetIds", list.count == 1 && list[0]["presetIds"] == nil && (list[0]["id"] as? String) == "c1")
        let p1 = c.handle(["op": "collection", "id": "c1", "limit": 2])
        let col = p1["collection"] as? [String: Any]
        check("D3 collection pages presetIds with next at top level", (col?["presetIds"] as? [String]) == ["a/1", "a/2"] && p1["next"] is String && col?["next"] == nil)
        let p2 = c.handle(["op": "collection", "id": "c1", "limit": 2, "cursor": p1["next"] as Any])
        check("D3 the second collection page ends the listing", ((p2["collection"] as? [String: Any])?["presetIds"] as? [String]) == ["a/3"] && p2["next"] == nil)
        check("D3 collection cursor garbage is bad_request", errCode(c.handle(["op": "collection", "id": "c1", "cursor": "zz"])) == "bad_request")
        check("D3 an unknown collection is not_found", errCode(c.handle(["op": "collection", "id": "nope"])) == "not_found")
        check("D3 collection without an id is bad_request", errCode(c.handle(["op": "collection"])) == "bad_request")
    }

    static func building() {
        let c = makeCatalog()
        var ready = false
        c.isReady = { ready }
        c.load = { _ in .ok }
        c.current = { (nil, false) }
        c.entitled = { $0.reduce(into: [:]) { $0[$1] = "owned" } }
        c.collections = { [["id": "c1", "name": "One"]] }
        let hello = c.handle(["op": "hello"])
        let buildingRevision = hello["revision"] as? String
        check("D5 hello while building says building:true", (hello["building"] as? Bool) == true)
        ready = true
        check("D5 the building revision differs from the final one", buildingRevision != (c.handle(["op": "hello"])["revision"] as? String))
        ready = false
        let probes: [[String: Any]] = [["op": "list"], ["op": "get", "id": "a/1"], ["op": "collections"], ["op": "collection", "id": "c1"],
                                       ["op": "current"], ["op": "entitled", "ids": ["a/1"]], ["op": "load", "id": "a/1"]]
        for p in probes { check("D5 \(p["op"]!) is busy while building", errCode(c.handle(p)) == "busy") }
        check("D5 events still answers while building", (c.handle(["op": "events"])["ok"] as? Bool) == true)
        check("D5 hello still answers while building", (c.handle(["op": "hello"])["relay"] as? Int) == 1)
    }

    static func referenceState() {
        let c = makeCatalog()
        check("referenceState is not offered until implemented", !opsOf(c.handle(["op": "hello"])).contains("referenceState") && errCode(c.handle(["op": "referenceState", "id": "a/1"])) == "unsupported")
        c.referenceState = { id in
            switch id {
            case "a/3": return .failure(.notEntitled)
            case "a/4": return .ok(PRReference(state: Data(), stateKind: "k"))
            case "a/5": return .ok(PRReference(state: Data(count: 6145), stateKind: "vendor.t.ref"))
            case "a/2": return .ok(PRReference(state: Data(count: 6144), stateKind: "vendor.t.ref"))
            default: return .ok(PRReference(state: Data("PRREF1".utf8), stateKind: "vendor.t.ref", requires: [["kind": "pack", "name": "P"]]))
            }
        }
        let ref = c.handle(["op": "referenceState", "id": "a/1"])
        check("hello lists referenceState once it is implemented", opsOf(c.handle(["op": "hello"])).contains("referenceState"))
        check("referenceState returns a reference state with requires", (ref["state"] as? String) == "UFJSRUYx" && (ref["portability"] as? String) == "reference" && (ref["requires"] as? [[String: Any]])?.count == 1)
        check("referenceState passes outcomes through (not_entitled)", errCode(c.handle(["op": "referenceState", "id": "a/3"])) == "not_entitled")
        check("referenceState refuses an empty state", errCode(c.handle(["op": "referenceState", "id": "a/4"])) == "failed")
        check("D7 6144 bytes (8192 characters) is accepted", ((c.handle(["op": "referenceState", "id": "a/2"])["state"] as? String)?.count) == 8192)
        check("D7 6145 bytes is failed", errCode(c.handle(["op": "referenceState", "id": "a/5"])) == "failed")
        check("referenceState on an unknown id is not_found", errCode(c.handle(["op": "referenceState", "id": "nope"])) == "not_found")
        check("D23 base64 shape: accepted", ["", "AAAA", "AA==", "AAA=", "UFJSRUYx"].allSatisfy(prIsValidBase64))
        check("D23 base64 shape: refused", ["A", "AAA", "AA=A", "A===", "AA\nAA", "AA-_", "=AAA", "AAAA=", " AAA"].allSatisfy { !prIsValidBase64($0) })
        c.intercept = { r in (r["op"] as? String) == "vendor.t.badstate" ? ["ok": true, "state": "not base64!"] : nil }
        check("S11 a reply whose state is not base64 becomes failed", errCode(c.handle(["op": "vendor.t.badstate"])) == "failed")
    }

    static func throttleOrder() {
        var current: String?
        var modified = false
        var auth = "ok"
        var loaded = 0
        let c = makeCatalog(loads: 2)
        c.loadsOnMainThread = false
        c.load = { id in loaded += 1; current = id; return .ok }
        c.current = { (current, modified) }
        c.authorization = { ["state": auth] }
        for _ in 0..<5 {
            _ = c.handle(["op": "load"])                       // bad_request
            _ = c.handle(["op": "load", "id": "nope"])         // not_found
        }
        modified = true
        for _ in 0..<5 { _ = c.handle(["op": "load", "id": "a/1"]) }   // unsaved
        auth = "needed"
        for _ in 0..<5 { _ = c.handle(["op": "load", "id": "a/1", "discardEdits": true]) }   // needs_authorization
        auth = "ok"
        check("D9 refused requests do not consume the allowance", loaded == 0)
        check("D9 first load passes", (c.handle(["op": "load", "id": "a/1", "discardEdits": true])["ok"] as? Bool) == true)
        check("D9 second load passes", (c.handle(["op": "load", "id": "a/2", "discardEdits": true])["ok"] as? Bool) == true)
        let limited = c.handle(["op": "load", "id": "a/3", "discardEdits": true])
        let retry = (limited["error"] as? [String: Any])?["retryAfterMs"] as? Int ?? 0
        check("D9/D11 the third is rate_limited with retryAfterMs", errCode(limited) == "rate_limited" && retry >= 1 && retry <= 60_000)
        check("D9 the load closure ran only twice", loaded == 2)
        check("D9 order: unsaved is checked before rate_limited", errCode(c.handle(["op": "load", "id": "a/3"])) == "unsaved")
        auth = "needed"
        check("D9 order: needs_authorization is checked before unsaved", errCode(c.handle(["op": "load", "id": "a/3"])) == "needs_authorization")
        check("D9 order: not_found is checked before needs_authorization", errCode(c.handle(["op": "load", "id": "zzz"])) == "not_found")
        check("D9 order: bad_request is checked first", errCode(c.handle(["op": "load", "id": 5])) == "bad_request")
        check("D11 prError always adds retryAfterMs to rate_limited", ((prError("rate_limited", "x")["error"] as? [String: Any])?["retryAfterMs"] as? Int) == 1)
    }

    static func vendorOps() {
        let c = makeCatalog()
        let ch = PresetRelayChannel(handler: c)
        func code(_ r: [AnyHashable: Any]) -> String? { (r["error"] as? [String: Any])?["code"] as? String }
        check("D10 an unknown op is unsupported through the channel", code(ch.callAudioUnit(["op": "frobnicate"])) == "unsupported")
        check("D10 a vendor op without intercept is unsupported", code(ch.callAudioUnit(["op": "vendor.t.ping"])) == "unsupported")
        c.intercept = { r in (r["op"] as? String) == "vendor.t.ping" ? ["ok": true, "pong": 1] : nil }
        check("D10 the channel passes vendor ops to intercept", (ch.callAudioUnit(["op": "vendor.t.ping"])["pong"] as? Int) == 1)
        check("D10 catalog.handle passes them as well", (c.handle(["op": "vendor.t.ping"])["pong"] as? Int) == 1)
        check("the channel still refuses an op above the level", code(PresetRelayChannel(handler: PRCatalog(name: "L", id: "l", access: .catalog)).callAudioUnit(["op": "load", "id": "x"])) == "unsupported")
    }

    static func events() {
        let c = makeCatalog()
        let first = c.handle(["op": "events"])
        let next = first["next"] as? String
        check("D12 the first call returns no events and a next", ((first["events"] as? [Any]) ?? [1]).isEmpty && next != nil)
        check("D12 a valid event is accepted", c.events.post(["type": "presetChanged", "id": "a/1"]))
        let got = c.handle(["op": "events", "since": next as Any])
        check("D12 it arrives after the cursor with a new next", ((got["events"] as? [[String: Any]])?.count == 1) && (got["next"] as? String) != next)
        check("D12 an event missing a required field is refused", !c.events.post(["type": "loadFailed", "id": "a/1"]) && !c.events.post(["type": "catalogChanged"]) && !c.events.post(["type": "authorizationChanged"]) && !c.events.post(["type": "loaded"]))
        let revision = c.handle(["op": "hello"])["revision"] as? String
        for bad: Any in ["99999", "garbage", "", "x:y:z", 5] {
            let r = c.handle(["op": "events", "since": bad])
            let ev = (r["events"] as? [[String: Any]]) ?? []
            check("D12 cursor \(bad) gives a catalogChanged gap event", ev.count == 1 && (ev[0]["type"] as? String) == "catalogChanged" && (ev[0]["revision"] as? String) == revision && r["next"] is String)
        }
        let small = PREventQueue(capacity: 3)
        let start = small.reply(since: nil, revision: "r")["next"] as? String
        for i in 0..<5 { small.post(["type": "loaded", "id": "a/\(i)"]) }
        let gap = small.reply(since: start, revision: "r")
        check("D12 a queue that dropped events answers with the gap signal", ((gap["events"] as? [[String: Any]])?.first?["type"] as? String) == "catalogChanged")
        let fresh = gap["next"] as? String
        small.post(["type": "loaded", "id": "x"])
        check("D12 the gap reply's next works as a cursor", ((small.reply(since: fresh, revision: "r")["events"] as? [[String: Any]])?.count) == 1)
        let other = PREventQueue()
        check("D12 a cursor from a different queue is a gap", ((other.reply(since: start, revision: "r")["events"] as? [[String: Any]])?.first?["type"] as? String) == "catalogChanged")
    }

    static func caps() {
        let c = makeCatalog()
        check("D14 a request over 64 KiB is bad_request", errCode(c.handle(["op": "hello", "pad": Data(count: 70 * 1024)])) == "bad_request")
        check("D14 a request just under the cap is answered", (c.handle(["op": "hello", "pad": Data(count: 60 * 1024)])["relay"] as? Int) == 1)
        c.intercept = { r in
            switch r["op"] as? String {
            case "vendor.t.big": return ["ok": true, "blob": Data(count: (r["bytes"] as? Int) ?? 0)]
            case "vendor.t.null": return ["ok": true, "x": NSNull()]
            case "vendor.t.nan": return ["ok": true, "x": Double.nan]
            default: return nil
            }
        }
        check("D14 a reply under 16 MiB passes", (c.handle(["op": "vendor.t.big", "bytes": 15 * 1024 * 1024])["blob"] as? Data)?.count == 15 * 1024 * 1024)
        check("D14 a reply over 16 MiB is failed", errCode(c.handle(["op": "vendor.t.big", "bytes": 17 * 1024 * 1024])) == "failed")
        check("S11 a reply holding NSNull becomes failed", errCode(c.handle(["op": "vendor.t.null"])) == "failed")
        check("S11 a reply holding NaN becomes failed", errCode(c.handle(["op": "vendor.t.nan"])) == "failed")
        let ch = PresetRelayChannel(handler: c)
        check("S11 the channel validates too", ((ch.callAudioUnit(["op": "vendor.t.null"])["error"] as? [String: Any])?["code"] as? String) == "failed")
    }

    static func idLimits() {
        let c = makeCatalog()
        let long = String(repeating: "x", count: 513)
        let max = String(repeating: "x", count: 512)
        check("D24 a 513-byte id on get is bad_request", errCode(c.handle(["op": "get", "id": long])) == "bad_request")
        check("D24 a 512-byte id is a normal not_found", errCode(c.handle(["op": "get", "id": max])) == "not_found")
        check("D24 a NUL in an id is bad_request", errCode(c.handle(["op": "get", "id": "a\u{0}1"])) == "bad_request")
        check("D24 a multibyte id is counted in bytes", errCode(c.handle(["op": "get", "id": String(repeating: "\u{20AC}", count: 171)])) == "bad_request")
        let d = PRCatalog(name: "D", id: "com.d")
        d.records = { [["id": long, "name": "a"], ["id": "a\u{0}b", "name": "b"], ["id": max, "name": "c"]] }
        d.packs = [["id": long, "name": "p"], ["id": "ok", "name": "p"]]
        d.collections = { [["id": long, "name": "c"], ["id": "c1", "name": "c"]] }
        check("D24 records, packs and collections with bad ids are dropped", idsOf(d.handle(["op": "list"])) == [max] && ((d.handle(["op": "hello"])["packs"] as? [[String: Any]])?.count == 1) && ((d.handle(["op": "collections"])["collections"] as? [[String: Any]])?.count == 1))
        let e = makeCatalog()
        e.entitled = { items in Dictionary(items.map { ($0, "owned") }, uniquingKeysWith: { a, _ in a }) }
        check("D25 entitled with neither packs nor ids is bad_request", errCode(e.handle(["op": "entitled"])) == "bad_request")
        check("D25 entitled with an invalid id is bad_request", errCode(e.handle(["op": "entitled", "ids": [long]])) == "bad_request")
        let r = e.handle(["op": "entitled", "packs": ["p1", "p2"], "ids": ["a/1"]])
        check("D25 one entry per item asked", (r["entitled"] as? [String: String])?.count == 3)
        e.entitled = { _ in ["p1": "owned", "extra": "owned", "p2": "weird"] }
        let r2 = (e.handle(["op": "entitled", "packs": ["p1", "p2", "p3"]])["entitled"] as? [String: String]) ?? [:]
        check("D25 unanswered items are unknown, extras dropped, odd values unknown", r2 == ["p1": "owned", "p2": "unknown", "p3": "unknown"])
    }

    static func concurrency() {
        // S8: async loads queue behind one worker and are capped at 16
        let gate = DispatchSemaphore(value: 0)
        let c = makeCatalog(loads: 0)
        c.loadsOnMainThread = false
        c.supportsAsyncLoad = true
        c.load = { _ in gate.wait(); return .ok }
        var accepted = 0, busy = 0
        for _ in 0..<20 {
            let r = c.handle(["op": "load", "id": "a/1", "async": true])
            if (r["pending"] as? Bool) == true { accepted += 1 } else if errCode(r) == "busy" { busy += 1 }
        }
        check("S8 sixteen async loads are accepted and the rest are busy", accepted == 16 && busy == 4)
        for _ in 0..<16 { gate.signal() }
        var drained = false
        for _ in 0..<50 {
            Thread.sleep(forTimeInterval: 0.1)
            if (c.handle(["op": "load", "id": "a/1", "async": true])["pending"] as? Bool) == true { gate.signal(); drained = true; break }
        }
        check("S8 the queue drains and accepts work again", drained)

        // S8: a block that timed out never runs later
        var ran = false
        var result: Int? = 1
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { result = prRunOnMain(timeout: 0.2) { ran = true; return 7 }; done.signal() }
        done.wait()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        check("S8 prRunOnMain returns nil on timeout and the block never runs", result == nil && !ran)
        var ran2 = false
        var result2: Int?
        let done2 = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { result2 = prRunOnMain(timeout: 5) { ran2 = true; return 7 }; done2.signal() }
        while done2.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        check("S8 prRunOnMain runs the block when main answers", result2 == 7 && ran2)

        // S5: shutdown
        let s = makeCatalog()
        s.shutdown(timeout: 1)
        check("S5 after shutdown requests answer unsupported", errCode(s.handle(["op": "hello"])) == "unsupported")
        let t = makeCatalog()
        t.loadsOnMainThread = false
        t.supportsAsyncLoad = true
        t.load = { _ in Thread.sleep(forTimeInterval: 0.6); return .ok }
        _ = t.handle(["op": "load", "id": "a/1", "async": true])
        Thread.sleep(forTimeInterval: 0.1)
        let start = Date()
        t.shutdown(timeout: 5)
        check("S5 shutdown waits for the running load", Date().timeIntervalSince(start) >= 0.2)
    }
}
