// SPDX-License-Identifier: Apache-2.0
import XCTest

@testable import PresetRelayHost

private func vectorFiles(_ kind: String) throws -> [(name: String, json: Any)] {
    let dir = repoRoot.appendingPathComponent("test-vectors/messages/\(kind)")
    let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    return try files.map { ($0.lastPathComponent, try loadJSON($0)) }
}

/// Feeds one reply to every client method; only `RelayError` may come out.
private func feedEverything(_ reply: Dict, asHello: Bool = false) async -> [String: Result<String, RelayError>] {
    var out: [String: Result<String, RelayError>] = [:]
    func run(_ name: String, _ body: (RelayClient) async throws -> String) async {
        let t = MockTransport { r in
            if op(r) == "hello" { return asHello ? reply : helloReply() }
            var last = reply
            last["next"] = nil
            return r["cursor"] != nil ? last : reply
        }
        do { out[name] = .success(try await body(client(t))) } catch let e as RelayError {
            out[name] = .failure(e)
        } catch {
            XCTFail("\(name): non-RelayError \(error)")
        }
    }
    await run("hello") { c in
        _ = try await c.hello(); return ""
    }
    await run("listAll") { c in "\(try await c.listAll().presets.count)" }
    await run("get") { c in try await c.get(id: "a").id }
    await run("collections") { c in "\(try await c.collections().count)" }
    await run("collection") { c in try await c.collection(id: "c1").id }
    await run("current") { c in "\(try await c.current().id ?? "-")" }
    await run("entitled") { c in "\(try await c.entitled(ids: ["a"], ).count)" }
    await run("events") { c in try await c.events().next }
    await run("load") { c in "\(try await c.load(id: "a").verification)" }
    await run("referenceState") { c in "\(try await c.referenceState(id: "a").state.count)" }
    await run("exportState") { c in "\(try await c.exportState(id: "a").state.count)" }
    return out
}

final class VectorTests: XCTestCase {
    func testEveryMessageSurvivesEveryDecoder() async throws {
        var n = 0
        for kind in ["valid", "invalid"] {
            for (name, json) in try vectorFiles(kind) {
                guard let reply = json as? Dict, !name.hasPrefix("request") else { continue }
                let r = await feedEverything(reply)
                XCTAssertEqual(r.count, 11, "\(kind)/\(name)")
                n += 1
            }
        }
        XCTAssertGreaterThan(n, 60)
    }

    /// The decoder accepts each valid reply (error replies map to their code; a building hello waits, then gives up).
    func testValidRepliesAreAccepted() async throws {
        let method: [String: String] = [
            "replyHello": "hello", "replyList": "listAll", "replyGet": "get",
            "replyCollections": "collections", "replyCollection": "collection",
            "replyCurrent": "current", "replyEntitled": "entitled", "replyEvents": "events",
            "replyLoad": "load", "replyReferenceState": "referenceState",
            "replyExportState": "exportState",
        ]
        var checked = 0
        for (name, json) in try vectorFiles("valid") {
            let reply = try XCTUnwrap(json as? Dict)
            let kind = String(name.split(separator: ".")[0])
            if kind == "errorReply" {
                let code = ((reply["error"] as? Dict)?["code"] as? String) ?? ""
                let r = await feedEverything(reply)
                guard case .failure(let e)? = r["get"] else { XCTFail(name); continue }
                XCTAssertEqual(e.pluginCode, code, name)
                if case .plugin("rate_limited", _, let ms) = e {
                    XCTAssertNotNil(ms, name); XCTAssertGreaterThan(ms ?? 0, 0)
                }
                checked += 1
                continue
            }
            guard let m = method[kind] else { continue }  // replyParams: no client call at level 3
            let r = await feedEverything(reply, asHello: kind == "replyHello")
            if name == "replyHello.2.json" {
                guard case .failure(let e)? = r["hello"] else { XCTFail(name); continue }
                XCTAssertEqual(e.pluginCode, "busy")
            } else if case .failure(let e)? = r[m] {
                XCTFail("\(name) rejected: \(e)")
            }
            checked += 1
        }
        XCTAssertGreaterThan(checked, 25)
    }

    func testInvalidRepliesAreHandledAsTheGuideSays() async throws {
        func result(_ file: String, _ m: String) async throws -> Result<String, RelayError> {
            let json = try loadJSON(repoRoot.appendingPathComponent("test-vectors/messages/invalid/\(file)")) as! Dict
            return await feedEverything(json, asHello: file.hasPrefix("replyHello"))[m]!
        }
        // ids that are too long or hold NUL: the record disappears
        for f in ["replyList.6.json", "replyList.7.json", "replyList.1.json"] {
            guard case .success(let n) = try await result(f, "listAll") else { return XCTFail(f) }
            XCTAssertEqual(n, "0", f)
        }
        guard case .failure = try await result("replyGet.2.json", "get") else { return XCTFail() }
        // http acquire is treated as absent, not an error
        guard case .success = try await result("replyList.8.json", "listAll") else { return XCTFail() }
        guard case .success = try await result("replyHello.5.json", "hello") else { return XCTFail() }
        // unknown rights level / program values: kept as unspecified
        guard case .success("1") = try await result("replyList.2.json", "listAll") else { return XCTFail() }
        // structural gaps are protocol violations
        for (f, m) in [
            ("replyList.5.json", "listAll"), ("replyEvents.2.json", "events"), ("replyEvents.6.json", "events"),
            ("replyList.10.json", "listAll"), ("replyGet.1.json", "get"), ("replyCollection.2.json", "collection"),
            ("replyExportState.1.json", "exportState"), ("replyExportState.2.json", "exportState"),
            ("replyReferenceState.2.json", "referenceState"), ("replyReferenceState.3.json", "referenceState"),
            ("replyReferenceState.4.json", "referenceState"),
        ] {
            guard case .failure(.protocolViolation) = try await result(f, m) else { XCTFail("\(f)"); continue }
        }
        // hello: relay "1" is not an integer; a missing revision is tolerated; a timeout over 60000 is clamped
        guard case .failure(.notParticipating) = try await result("replyHello.1.json", "hello") else {
            return XCTFail()
        }
        guard case .success = try await result("replyHello.6.json", "hello") else { return XCTFail() }
        guard case .success = try await result("replyHello.7.json", "hello") else { return XCTFail() }
        // error replies
        guard case .failure(let e1) = try await result("errorReply.1.json", "get") else { return XCTFail() }
        XCTAssertEqual(e1.pluginCode, "failed")
        guard case .failure(let e5) = try await result("errorReply.5.json", "get") else { return XCTFail() }
        XCTAssertEqual(e5, .plugin(code: "rate_limited", message: nil, retryAfterMs: 60_000))
        guard case .failure(let e4) = try await result("errorReply.4.json", "get") else { return XCTFail() }
        XCTAssertEqual(e4, .plugin(code: "rate_limited", message: "too many loads", retryAfterMs: 60_000))
        guard case .failure(let e3) = try await result("errorReply.3.json", "get") else { return XCTFail() }
        XCTAssertEqual(e3, .plugin(code: "needs_authorization", message: nil, retryAfterMs: nil))
        // unavailableReason: too long is cut to 200 characters, and it is ignored on an available record
        for (f, want) in [("replyGet.3.json", 200), ("replyGet.4.json", nil)] as [(String, Int?)] {
            let json = try loadJSON(repoRoot.appendingPathComponent("test-vectors/messages/invalid/\(f)")) as! Dict
            guard case .preset(let p) = Sanitizer().record(json["preset"] as Any) else { return XCTFail(f) }
            XCTAssertEqual(p.unavailableReason?.count, want, f)
            guard case .success = try await result(f, "get") else { return XCTFail(f) }
        }
        let ok = try loadJSON(repoRoot.appendingPathComponent("test-vectors/messages/valid/replyGet.3.json")) as! Dict
        guard case .preset(let kept) = Sanitizer().record(ok["preset"] as Any) else { return XCTFail() }
        XCTAssertEqual(kept.unavailableReason, "volume offline")
        // ok:true with an error key is a success reply
        guard case .success = try await result("errorReply.2.json", "current") else { return XCTFail() }
    }

    func testInvalidRequestsAreNeverSent() async throws {
        let t = MockTransport { _ in helloReply() }
        let c = client(t)
        for (name, json) in try vectorFiles("invalid") where name.hasPrefix("request") {
            let req = try XCTUnwrap(json as? Dict)
            guard let id = req["id"] as? String, let opName = req["op"] as? String, ["get", "load"].contains(opName)
            else { continue }
            XCTAssertFalse(Sanitizer().isValidID(id), name)
            do {
                if opName == "get" { _ = try await c.get(id: id) } else { _ = try await c.load(id: id) }
                XCTFail(name)
            } catch { XCTAssertEqual(error as? RelayError, .protocolViolation("invalid id"), name) }
        }
        XCTAssertEqual(t.requests.filter { op($0) != "hello" }.count, 0)
    }

    func testValidMessagesCleanWithoutLoss() throws {
        let s = Sanitizer()
        for (name, json) in try vectorFiles("valid") where name.hasPrefix("replyList") || name.hasPrefix("replyGet") {
            let reply = json as! Dict
            let items = (reply["presets"] as? [Any]) ?? [reply["preset"] as Any]
            for item in items {
                guard case .preset(let p) = s.record(item) else { XCTFail("\(name) dropped a valid record"); continue }
                XCTAssertEqual(p.id, (item as! Dict)["id"] as? String)
            }
        }
    }
}

// MARK: dialogue

/// The matcher of tools/vectors.py: subset matching with $any, $type, $regex, $contains, $absent, $capture, $ref.
func matchVector(_ expected: Any, _ actual: Any?, _ caps: inout [String: Any], path: String = "reply") -> [String] {
    if let e = expected as? Dict {
        if e["$any"] != nil { return [] }
        if let c = e["$capture"] as? String { caps[c] = actual; return [] }
        if let r = e["$ref"] as? String {
            guard let want = caps[r] else { return ["\(path): no captured \(r)"] }
            return NSDictionary(dictionary: ["v": want]).isEqual(to: ["v": actual as Any])
                ? [] : ["\(path): expected \(want), got \(String(describing: actual))"]
        }
        if let t = e["$type"] as? String {
            let ok: Bool
            switch t {
            case "string": ok = actual is String
            case "integer": ok = JSON.int(actual) != nil
            case "number": ok = actual is NSNumber && !(actual.map(JSON.isBool) ?? false)
            case "boolean": ok = actual.map(JSON.isBool) ?? false
            case "array": ok = actual is [Any]
            default: ok = actual is Dict
            }
            return ok ? [] : ["\(path): expected \(t)"]
        }
        if let re = e["$regex"] as? String {
            return (actual as? String).map { $0.range(of: re, options: .regularExpression) != nil } == true
                ? [] : ["\(path): regex"]
        }
        if let items = e["$contains"] as? [String] {
            let got = (actual as? [Any])?.compactMap { $0 as? String } ?? []
            return items.allSatisfy(got.contains) ? [] : ["\(path): contains \(items)"]
        }
        guard let a = actual as? Dict else { return ["\(path): expected an object"] }
        var out: [String] = []
        for (k, v) in e {
            if let d = v as? Dict, d["$absent"] != nil {
                if a[k] != nil { out.append("\(path).\(k): should be absent") }
            } else if let av = a[k] {
                out += matchVector(v, av, &caps, path: "\(path).\(k)")
            } else {
                out.append("\(path).\(k): missing")
            }
        }
        return out
    }
    if let e = expected as? [Any] {
        guard let a = actual as? [Any], a.count == e.count else { return ["\(path): expected \(e.count) items"] }
        return zip(e, a).enumerated().flatMap {
            matchVector($0.element.0, $0.element.1, &caps, path: "\(path)[\($0.offset)]")
        }
    }
    return NSDictionary(dictionary: ["v": expected]).isEqual(to: ["v": actual as Any])
        ? [] : ["\(path): expected \(expected), got \(String(describing: actual))"]
}

func expandRequest(_ x: Any, _ caps: [String: Any]) -> Any {
    if let d = x as? Dict {
        if let r = d["$ref"] as? String { return caps[r] as Any }
        if let rep = d["$repeat"] as? [Any], let s = rep[0] as? String, let n = rep[1] as? Int {
            return String(repeating: s, count: n) + (rep.count > 2 ? (rep[2] as? String ?? "") : "")
        }
        return d.mapValues { expandRequest($0, caps) }
    }
    if let a = x as? [Any] { return a.map { expandRequest($0, caps) } }
    return x
}

/// A concrete reply for a recorded one: captures become strings, absent keys are left out, other matchers get a sample.
func materialize(_ x: Any, _ caps: inout [String: Any]) -> Any? {
    if let d = x as? Dict {
        if d["$absent"] != nil { return nil }
        if let c = d["$capture"] as? String { let v = caps[c] ?? "v-\(c)"; caps[c] = v; return v }
        if let r = d["$ref"] as? String { return caps[r] ?? "v-\(r)" }
        if let items = d["$contains"] as? [Any] { return items }
        if let t = d["$type"] as? String {
            return ["string": "s", "integer": 1, "number": 1, "boolean": true, "array": [Any](), "object": Dict()][t]
                as Any
        }
        if d["$any"] != nil { return "any" }
        if let re = d["$regex"] as? String { return re }
        var out = Dict()
        for (k, v) in d { if let m = materialize(v, &caps) { out[k] = m } }
        return out
    }
    if let a = x as? [Any] { return a.compactMap { materialize($0, &caps) } }
    return x
}

final class DialogueTests: XCTestCase {
    func steps() throws -> [Dict] {
        let d = try loadJSON(repoRoot.appendingPathComponent("test-vectors/dialogue.json")) as! Dict
        return d["steps"] as! [Dict]
    }

    /// The fixture stub answers the whole recorded dialogue (so the stub is a faithful plugin for the tests below).
    func testStubFollowsTheDialogue() throws {
        let stub = try FixtureStub()
        var caps: [String: Any] = [:]
        for (i, step) in try steps().enumerated() {
            let req = expandRequest(step["request"]!, caps)
            let problems = matchVector(step["reply"]!, stub.handle(req), &caps)
            XCTAssertEqual(problems, [], "step \(i + 1): \(step["name"] ?? "")")
        }
    }

    /// Each recorded reply, made concrete, is accepted (or mapped to its error code) by the matching client call.
    func testRecordedRepliesThroughTheClient() async throws {
        var caps: [String: Any] = [:]
        var okSteps = 0, errorSteps = 0
        for (i, step) in try steps().enumerated() {
            let name = "step \(i + 1): \(step["name"] ?? "")"
            let request = expandRequest(step["request"]!, caps)
            var reply = materialize(step["reply"]!, &caps) as! Dict
            var scratch = caps
            XCTAssertEqual(matchVector(step["reply"]!, reply, &scratch), [], name)
            guard let kind = (request as? Dict)?["op"] as? String else { continue }
            if reply["ok"] as? Bool == false {
                let code = ((step["reply"] as! Dict)["error"] as! Dict)["code"] as! String
                let errorBody = reply
                let t = MockTransport { r in op(r) == "hello" ? helloReply() : errorBody }
                await assertPluginError(code) { _ = try await client(t).get(id: "x") }
                errorSteps += 1
                continue
            }
            // recorded replies are subsets; add what the schema requires of the whole reply
            if kind == "list" {
                reply["revision"] = reply["revision"] ?? "rev"
                reply["next"] = nil
                reply["presets"] = (reply["presets"] as! [Dict]).map {
                    var p = $0; p["name"] = p["name"] ?? "n"; return p
                }
            }
            if kind == "events" { reply["next"] = reply["next"] ?? "n" }
            if kind == "hello" { reply["ops"] = reply["ops"] ?? ["hello"] }
            let done = reply
            let t = MockTransport { r in
                switch op(r) {
                case "hello": return kind == "hello" ? done : helloReply()
                case "current": return kind == "load" ? ["ok": true, "id": (request as! Dict)["id"] as Any] : done
                default: return done
                }
            }
            let c = client(t)
            switch kind {
            case "hello":
                let h = try await c.hello()
                if i == 0 {
                    XCTAssertEqual(h.presetCount, 5)
                    XCTAssertEqual(h.limits.loadsPerMinute, 3)
                    XCTAssertEqual(h.access, .audition)
                    XCTAssertTrue(h.ops.isSuperset(of: ["list", "load", "events"]))
                }
            case "list":
                let l = try await c.listAll()
                XCTAssertEqual(l.drops.total, 0, name)
                XCTAssertEqual(l.presets.count, (done["presets"] as! [Any]).count, name)
            case "get": _ = try await c.get(id: "x")
            case "collections":
                let cols = try await c.collections()
                XCTAssertEqual(cols.first?.presetIds, [], name)
            case "collection":
                let col = try await c.collection(id: "c1")
                XCTAssertEqual(col.presetIds, ["factory/test/2", "factory/test/5"])
            case "current":
                let cur = try await c.current()
                if cur.id == "factory/test/5" {
                    XCTAssertEqual(cur.rights?.level, .restricted); XCTAssertEqual(cur.rights?.pack, "demo")
                }
            case "events": _ = try await c.events()
            case "entitled":
                let asked =
                    ((request as! Dict)["ids"] as? [String] ?? []) + ((request as! Dict)["packs"] as? [String] ?? [])
                let e = try await c.entitled(
                    packs: (request as! Dict)["packs"] as? [String] ?? [],
                    ids: (request as! Dict)["ids"] as? [String] ?? [])
                XCTAssertEqual(Set(e.keys), Set(asked))
            case "load":
                let r = try await c.load(id: (request as! Dict)["id"] as! String)
                XCTAssertEqual(r.verification, .verified, name)
            default: XCTFail("unhandled \(kind)")
            }
            okSteps += 1
        }
        XCTAssertGreaterThan(okSteps, 15)
        XCTAssertGreaterThan(errorSteps, 15)
    }

    /// The client against the stub, with a fake clock: whole catalog, lookups, and 5 loads at 3 per minute.
    func testClientAgainstTheFixtureStub() async throws {
        let clock = FakeClock()
        let stub = try FixtureStub(now: clock.clock.now)
        let t = MockTransport { stub.handle($0) }
        let c = client(t, clock)
        let h = try await c.hello()
        XCTAssertEqual(h.presetCount, 5)
        let l = try await c.listAll()
        XCTAssertEqual(l.presets.map(\.id), (1...5).map { "factory/test/\($0)" })
        XCTAssertEqual(l.revision, stub.revision)
        XCTAssertEqual(l.presets[4].rights?.level, .restricted)
        let two = try await c.get(id: "factory/test/2")
        XCTAssertEqual(two.categories, [["Test", "Even"]])
        let cols = try await c.collections()
        XCTAssertEqual(cols.map(\.name), ["Favorites"])
        let members = try await c.collection(id: "c1")
        XCTAssertEqual(members.presetIds, ["factory/test/2", "factory/test/5"])
        let owned = try await c.entitled(packs: ["demo"], ids: ["factory/test/1"])
        XCTAssertEqual(owned, ["demo": .notOwned, "factory/test/1": .owned])
        let first = try await c.events()
        XCTAssertTrue(first.events.isEmpty)
        let stale = try await c.events(since: "garbage")
        XCTAssertEqual(stale.events, [.catalogChanged(revision: stub.revision)])
        for i in 1...5 {
            let r = try await c.load(id: "factory/test/\(i)")
            XCTAssertEqual(r.verification, .verified)
        }
        XCTAssertEqual(t.count("load"), 5)
        XCTAssertGreaterThan(clock.total, 59)
        let cur = try await c.current()
        XCTAssertEqual(cur.rights?.level, .restricted)
        await assertPluginError("not_found") { _ = try await c.get(id: "no/such/id") }
    }
}
