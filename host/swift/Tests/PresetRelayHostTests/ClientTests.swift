// SPDX-License-Identifier: Apache-2.0
import XCTest

@testable import PresetRelayHost

final class HelloTests: XCTestCase {
    func testHelloStripsAuthorizationFromCache() async throws {
        let t = MockTransport { _ in helloReply(extra: ["authorization": ["state": "needed"]]) }
        let c = client(t)
        let h = try await c.hello()
        XCTAssertEqual(h.authorization?.state, .needed)
        XCTAssertNil(c.cachedHello?.authorization)
        XCTAssertEqual(t.requests[0]["v"] as? Int, 1)
        XCTAssertEqual(t.seenTimeouts[0], 30)
    }

    func testPrefetchedHelloSavesTheRoundTrip() async throws {
        let t = MockTransport { _ in helloReply(revision: "asked") }
        t.early = helloReply(revision: "early")
        let c = client(t)
        let h = try await c.hello()
        XCTAssertEqual(h.revision, "early")
        XCTAssertEqual(t.count("hello"), 0)
        XCTAssertEqual(c.cachedHello?.revision, "early")
        _ = try await c.hello()  // the early hello is used once; a second hello asks again
        XCTAssertEqual(t.count("hello"), 1)
    }

    func testBuildingPrefetchedHelloFallsBackToAsking() async throws {
        let t = MockTransport { _ in helloReply(revision: "final") }
        t.early = helloReply(revision: "b", extra: ["building": true])
        let h = try await client(t, FakeClock()).hello()
        XCTAssertEqual(h.revision, "final")
        XCTAssertEqual(t.count("hello"), 1)
    }

    func testNotParticipating() async {
        for reply in [
            ["ok": true, "relay": "1"], ["ok": true, "relay": 2], ["ok": true], ["ok": true, "relay": true],
        ] as [Dict] {
            let c = client(MockTransport { _ in reply })
            do { _ = try await c.hello(); XCTFail("\(reply)") } catch {
                XCTAssertEqual(error as? RelayError, .notParticipating, "\(reply)")
            }
        }
    }

    func testBuildingRetriesOnTheSameInstance() async throws {
        let n = Counter()
        let t2 = MockTransport { _ in
            n.bump() < 4 ? helloReply(revision: "b", extra: ["building": true]) : helloReply(revision: "final")
        }
        let clock = FakeClock()
        let h = try await client(t2, clock).hello()
        XCTAssertEqual(h.revision, "final")
        XCTAssertEqual(t2.count("hello"), 4)
        XCTAssertEqual(clock.slept, [1.5, 1.5, 1.5])
    }

    func testBuildingGivesUpAfterAboutAMinute() async {
        let t = MockTransport { _ in helloReply(extra: ["building": true]) }
        let clock = FakeClock()
        await assertPluginError("busy") { _ = try await client(t, clock).hello() }
        XCTAssertEqual(clock.total, 60, accuracy: 0.01)
    }

    func testTransportFailuresMap() async {
        struct Odd: Error {}
        let c = client(MockTransport { _ in throw Odd() })
        do { _ = try await c.hello(); XCTFail() } catch {
            guard case .transport = error as! RelayError else { return XCTFail() }
        }
        let d = client(MockTransport { _ in throw RelayError.timeout })
        do { _ = try await d.hello(); XCTFail() } catch { XCTAssertEqual(error as? RelayError, .timeout) }
    }

    func testOpsAreTheAuthority() async throws {
        let t = MockTransport { r in op(r) == "hello" ? helloReply(ops: ["hello", "get"]) : rec(1) }
        let c = client(t)
        await assertPluginError("unsupported") { _ = try await c.listAll() }
        await assertPluginError("unsupported") { _ = try await c.load(id: "a") }
        XCTAssertEqual(t.ops(), ["hello"])
    }

    func testUnsupportedReplyIsRemembered() async {
        let t = MockTransport { r in op(r) == "hello" ? helloReply() : errorReply("unsupported") }
        let c = client(t)
        await assertPluginError("unsupported") { _ = try await c.current() }
        await assertPluginError("unsupported") { _ = try await c.current() }
        XCTAssertEqual(t.count("current"), 1)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

final class ListingTests: XCTestCase {
    /// A plugin with `count` presets in pages of `page`, cursors "<offset>".
    func plugin(count: Int, page: Int, revision: @escaping @Sendable (Int) -> String = { _ in "r1" }) -> MockTransport {
        let lists = Counter()
        return MockTransport { r in
            switch op(r) {
            case "hello": return helloReply()
            case "list":
                let calls = lists.bump()
                let off = Int((r["cursor"] as? String) ?? "0") ?? 0
                let end = min(count, off + page)
                var out: Dict = ["ok": true, "presets": (off..<end).map(rec), "revision": revision(calls)]
                if end < count { out["next"] = "\(end)" }
                return out
            default: return errorReply("unsupported")
            }
        }
    }

    func testPagesAndCursors() async throws {
        let t = plugin(count: 25, page: 10)
        let l = try await client(t).listAll()
        XCTAssertEqual(l.presets.count, 25)
        XCTAssertEqual(l.pages, 3)
        XCTAssertEqual(l.revision, "r1")
        XCTAssertFalse(l.truncated)
        let lists = t.requests.filter { op($0) == "list" }
        XCTAssertNil(lists[0]["cursor"])
        XCTAssertEqual(lists.map { $0["cursor"] as? String }, [nil, "10", "20"])
        XCTAssertEqual(lists[0]["limit"] as? Int, 500)
    }

    func testLimitFollowsPageMax() async throws {
        let t = MockTransport { r in
            op(r) == "hello"
                ? helloReply(extra: ["limits": ["pageMax": 7]]) : ["ok": true, "presets": [rec(1)], "revision": "r1"]
        }
        _ = try await client(t).listAll()
        XCTAssertEqual(t.requests.last?["limit"] as? Int, 7)
    }

    func testRevisionChangeRestartsThenSucceeds() async throws {
        let t = plugin(count: 20, page: 10) { call in call == 2 ? "r2" : (call == 1 ? "r1" : "r2") }
        let l = try await client(t).listAll()
        XCTAssertEqual(l.restarts, 1)
        XCTAssertEqual(l.revision, "r2")
        XCTAssertEqual(l.presets.count, 20)
        XCTAssertEqual(t.count("list"), 4)
    }

    func testRevisionChangeGivesUpAfterThreeRestarts() async {
        // every second page differs from the first
        let t = plugin(count: 20, page: 10) { call in call % 2 == 1 ? "a" : "b" }
        do { _ = try await client(t).listAll(); XCTFail() } catch {
            guard case .protocolViolation(let m) = error as! RelayError else { return XCTFail() }
            XCTAssertTrue(m.contains("restarted"))
        }
        XCTAssertEqual(t.count("list"), 8)
    }

    func testRepeatedCursorIsAnError() async {
        let t = MockTransport { r in
            op(r) == "hello"
                ? helloReply()
                : ["ok": true, "presets": [rec(Int.random(in: 0..<1000))], "next": "same", "revision": "r1"]
        }
        do { _ = try await client(t).listAll(); XCTFail() } catch {
            XCTAssertEqual(error as? RelayError, .protocolViolation("repeated cursor"))
        }
        XCTAssertEqual(t.count("list"), 2)
    }

    func testCursorRepeatedLaterIsAnError() async {
        let cursors = ["a", "b", "a"]
        let n = Counter()
        let t = MockTransport { r in
            if op(r) == "hello" { return helloReply() }
            return ["ok": true, "presets": [rec(n.value)], "next": cursors[min(n.bump() - 1, 2)], "revision": "r1"]
        }
        do { _ = try await client(t).listAll(); XCTFail() } catch {
            XCTAssertEqual(error as? RelayError, .protocolViolation("repeated cursor"))
        }
    }

    func testMidListFailureKeepsNothing() async {
        let n = Counter()
        let t = MockTransport { r in
            if op(r) == "hello" { return helloReply() }
            return n.bump() < 3
                ? ["ok": true, "presets": [rec(n.value)], "next": "c\(n.value)", "revision": "r1"]
                : errorReply("failed")
        }
        let c = client(t)
        do { _ = try await c.listAll(); XCTFail() } catch {
            XCTAssertEqual((error as? RelayError)?.pluginCode, "failed")
        }
        XCTAssertEqual(t.count("list"), 3)
    }

    func testStaleCursorRestarts() async throws {
        let n = Counter()
        let t = MockTransport { r in
            if op(r) == "hello" { return helloReply() }
            switch n.bump() {
            case 1: return ["ok": true, "presets": [rec(1)], "next": "x", "revision": "r1"]
            case 2: return errorReply("bad_request", ["message": "stale_cursor"])
            default: return ["ok": true, "presets": [rec(1), rec(2)], "revision": "r2"]
            }
        }
        let l = try await client(t).listAll()
        XCTAssertEqual(l.presets.count, 2)
        XCTAssertEqual(l.restarts, 1)
    }

    func testBadRequestOnFirstPageThrows() async {
        let t = MockTransport { r in op(r) == "hello" ? helloReply() : errorReply("bad_request") }
        await assertPluginError("bad_request") { _ = try await client(t).listAll() }
        XCTAssertEqual(t.count("list"), 1)
    }

    func testBusyIsWaitedOut() async throws {
        let n = Counter()
        let t = MockTransport { r in
            if op(r) == "hello" { return helloReply() }
            return n.bump() <= 2 ? errorReply("busy") : ["ok": true, "presets": [rec(1)], "revision": "r1"]
        }
        let clock = FakeClock()
        let l = try await client(t, clock).listAll()
        XCTAssertEqual(l.presets.count, 1)
        XCTAssertEqual(clock.slept, [1.5, 1.5])
    }

    func testBusyForeverStops() async {
        let t = MockTransport { r in op(r) == "hello" ? helloReply() : errorReply("busy") }
        let clock = FakeClock()
        await assertPluginError("busy") { _ = try await client(t, clock).listAll() }
        XCTAssertEqual(clock.total, 60, accuracy: 0.01)
    }

    func testRateLimitedWithAndWithoutRetryAfter() async throws {
        let n = Counter()
        let t = MockTransport { r in
            if op(r) == "hello" { return helloReply() }
            switch n.bump() {
            case 1: return errorReply("rate_limited", ["retryAfterMs": 2500])
            case 2: return errorReply("rate_limited")
            case 3: return errorReply("rate_limited", ["retryAfterMs": 0])
            default: return ["ok": true, "presets": [rec(1)], "revision": "r1"]
            }
        }
        let clock = FakeClock()
        _ = try await client(t, clock).listAll()
        XCTAssertEqual(clock.slept, [2.5, 60, 60])
    }

    func testRepeatedRateLimitStops() async {
        let t = MockTransport { r in
            op(r) == "hello" ? helloReply() : errorReply("rate_limited", ["retryAfterMs": 1000])
        }
        let clock = FakeClock()
        await assertPluginError("rate_limited") { _ = try await client(t, clock).listAll() }
        XCTAssertEqual(t.count("list"), 4)
    }

    func testRecordsAreValidatedAndDropsCounted() async throws {
        let t = MockTransport { r in
            if op(r) == "hello" { return helloReply() }
            return [
                "ok": true, "revision": "r1",
                "presets": [
                    rec(1), rec(1), ["name": "no id"], ["id": "a\0b", "name": "nul"], ["id": "x"], "junk",
                    ["id": String(repeating: "a", count: 513), "name": "long"], rec(2),
                ],
            ]
        }
        let l = try await client(t).listAll()
        XCTAssertEqual(l.presets.map(\.id), ["p/1", "p/2"])
        XCTAssertEqual(l.drops.duplicate, 1)
        XCTAssertEqual(l.drops.invalidID, 3)
        XCTAssertEqual(l.drops.missingName, 1)
        XCTAssertEqual(l.drops.malformed, 1)
        XCTAssertEqual(l.drops.total, 6)
    }

    func testPageAndPresetCaps() async throws {
        var caps = HostCaps()
        caps.pages = 2
        let l = try await client(plugin(count: 100, page: 10), FakeClock(), caps: caps).listAll()
        XCTAssertEqual(l.presets.count, 20)
        XCTAssertTrue(l.truncated)
        caps = HostCaps()
        caps.presets = 15
        let m = try await client(plugin(count: 100, page: 10), FakeClock(), caps: caps).listAll()
        XCTAssertEqual(m.presets.count, 15)
        XCTAssertTrue(m.truncated)
        XCTAssertEqual(m.drops.overLimit, 5)
        let k = try await client(plugin(count: 100, page: 10)).listAll(maxPresets: 12)
        XCTAssertEqual(k.presets.count, 12)
        XCTAssertTrue(k.truncated)
    }

    func testReplyWithoutRevisionIsAViolation() async {
        let t = MockTransport { r in op(r) == "hello" ? helloReply() : ["ok": true, "presets": [rec(1)]] }
        do { _ = try await client(t).listAll(); XCTFail() } catch {
            XCTAssertEqual(error as? RelayError, .protocolViolation("list reply without revision"))
        }
    }

    func testEmptyNextIsAViolation() async {
        let t = MockTransport { r in
            op(r) == "hello" ? helloReply() : ["ok": true, "presets": [], "next": "", "revision": "r"]
        }
        do { _ = try await client(t).listAll(); XCTFail() } catch {
            XCTAssertEqual(error as? RelayError, .protocolViolation("invalid next cursor"))
        }
    }
}

final class OtherOpsTests: XCTestCase {
    func testGetAndInvalidIDs() async throws {
        let t = MockTransport { r in
            op(r) == "hello" ? helloReply() : ["ok": true, "preset": ["id": r["id"] as Any, "name": "Na\u{202E}me"]]
        }
        let c = client(t)
        let p = try await c.get(id: "x")
        XCTAssertEqual(p.name, "Name")
        for bad in ["", "a\0b", String(repeating: "é", count: 257)] {
            do { _ = try await c.get(id: bad); XCTFail() } catch {
                XCTAssertEqual(error as? RelayError, .protocolViolation("invalid id"))
            }
            do { _ = try await c.load(id: bad); XCTFail() } catch {
                XCTAssertEqual(error as? RelayError, .protocolViolation("invalid id"))
            }
        }
        XCTAssertEqual(t.count("get"), 1)
    }

    func testGetWithoutValidPresetIsAViolation() async {
        let t = MockTransport { r in op(r) == "hello" ? helloReply() : ["ok": true, "preset": ["name": "x"]] }
        do { _ = try await client(t).get(id: "a"); XCTFail() } catch {
            guard case .protocolViolation = error as! RelayError else { return XCTFail() }
        }
    }

    func testCollections() async throws {
        let n = Counter()
        let t = MockTransport { r in
            switch op(r) {
            case "hello": return helloReply()
            case "collections":
                return [
                    "ok": true, "collections": [["id": "c1", "name": "Fav", "presetIds": ["leak"]], ["id": "c2"]],
                ]
            default:
                let page = n.bump()
                var out: Dict = [
                    "ok": true,
                    "collection": ["id": "c1", "name": "Fav", "presetIds": page == 1 ? ["a", "b"] : ["c", "a\0"]],
                ]
                if page == 1 { out["next"] = "n1" }
                return out
            }
        }
        let c = client(t)
        let all = try await c.collections()
        XCTAssertEqual(all.map(\.id), ["c1"])
        XCTAssertEqual(all[0].presetIds, [])
        let one = try await c.collection(id: "c1")
        XCTAssertEqual(one.presetIds, ["a", "b", "c"])
        XCTAssertEqual(t.requests.last?["cursor"] as? String, "n1")
    }

    func testCurrentDefaults() async throws {
        let t = MockTransport { r in op(r) == "hello" ? helloReply() : ["ok": true, "modified": "no"] }
        let cur = try await client(t).current()
        XCTAssertNil(cur.id)
        XCTAssertTrue(cur.modified)
        XCTAssertNil(cur.rights)
    }

    func testEntitledWithoutTheOpIsUnknown() async throws {
        let t = MockTransport { r in
            op(r) == "hello" ? helloReply(ops: ["hello", "list", "get"]) : errorReply("failed")
        }
        let e = try await client(t).entitled(packs: ["p"], ids: ["a"])
        XCTAssertEqual(e, ["p": .unknown, "a": .unknown])
        XCTAssertEqual(t.ops(), ["hello"])
    }

    func testEntitledAnswers() async throws {
        let t = MockTransport { r in
            op(r) == "hello" ? helloReply() : ["ok": true, "entitled": ["a": "owned", "b": "weird", "zz": "owned"]]
        }
        let e = try await client(t).entitled(ids: ["a", "b", "c"])
        XCTAssertEqual(e, ["a": .owned, "b": .unknown, "c": .unknown])
    }

    func testEvents() async throws {
        let t = MockTransport { r in
            if op(r) == "hello" { return helloReply() }
            return [
                "ok": true, "next": "n2",
                "events": [
                    ["type": "loaded", "id": "a"], ["type": "mystery"], ["type": "loadFailed", "id": "a"],
                    ["type": "loadFailed", "id": "b", "error": ["code": "kaboom"]],
                    ["type": "catalogChanged", "revision": "r9"], ["type": "authorizationChanged", "state": "needed"],
                    ["type": "authorizationChanged", "state": "maybe"], "junk",
                ],
            ]
        }
        let b = try await client(t).events(since: "n1")
        XCTAssertEqual(t.requests.last?["since"] as? String, "n1")
        XCTAssertEqual(b.next, "n2")
        XCTAssertEqual(
            b.events,
            [
                .loaded(id: "a"),
                .loadFailed(id: "b", error: .plugin(code: "failed", message: nil, retryAfterMs: nil)),
                .catalogChanged(revision: "r9"), .authorizationChanged(.needed),
            ])
    }

    func testEventsWithoutNextIsAViolation() async {
        let t = MockTransport { r in op(r) == "hello" ? helloReply() : ["ok": true, "events": []] }
        do { _ = try await client(t).events(); XCTFail() } catch {
            XCTAssertEqual(error as? RelayError, .protocolViolation("events reply without next"))
        }
    }

    func testStates() async throws {
        let good: Dict = [
            "ok": true, "state": "UFJFRjE=", "stateKind": "vendor.x.ref", "portability": "reference",
            "requires": [["kind": "pack", "name": "Demo"]],
        ]
        let t = MockTransport { r in op(r) == "hello" ? helloReply() : good }
        let c = client(t)
        let s = try await c.referenceState(id: "a")
        XCTAssertEqual(String(data: s.state, encoding: .utf8), "PREF1")
        XCTAssertEqual(s.portability, .reference)
        XCTAssertEqual(s.requires, [Requirement(kind: "pack", name: "Demo", hash: nil)])
        _ = try await c.exportState(id: "a")
        for bad in ["notbase64!!", "AAA", "", "A===", "AA=A"] {
            var r0 = good
            r0["state"] = bad
            let r = r0
            let c2 = client(MockTransport { q in op(q) == "hello" ? helloReply() : r })
            do { _ = try await c2.referenceState(id: "a"); XCTFail(bad) } catch {
                guard case .protocolViolation = error as! RelayError else { return XCTFail() }
            }
        }
        var big0 = good
        big0["state"] = String(repeating: "AAAA", count: 2049)
        let big = big0
        let c3 = client(MockTransport { q in op(q) == "hello" ? helloReply() : big })
        do { _ = try await c3.referenceState(id: "a"); XCTFail() } catch {
            guard case .protocolViolation = error as! RelayError else { return XCTFail() }
        }
        _ = try await c3.exportState(id: "a")
    }
}

final class LoadTests: XCTestCase {
    func loadPlugin(helloExtra: Dict = [:], currents: @escaping @Sendable (Int, String) -> Dict) -> MockTransport {
        let n = Counter()
        let loaded = Box()
        return MockTransport { r in
            switch op(r) {
            case "hello": return helloReply(extra: helloExtra)
            case "load": loaded.set(r["id"] as? String ?? ""); return ["ok": true]
            case "current": return currents(n.bump(), loaded.value)
            default: return errorReply("unsupported")
            }
        }
    }

    func testVerifiedAfterPolling() async throws {
        let t = loadPlugin { n, id in ["ok": true, "id": n < 3 ? "other" : id, "modified": false] }
        let clock = FakeClock()
        let r = try await client(t, clock).load(id: "p/1")
        XCTAssertEqual(r.verification, .verified)
        XCTAssertEqual(t.count("current"), 3)
        XCTAssertEqual(clock.slept, [0.1, 0.1])
    }

    func testMismatchAfterTwoSeconds() async throws {
        let t = loadPlugin { _, _ in ["ok": true, "id": "other"] }
        let clock = FakeClock()
        let r = try await client(t, clock).load(id: "p/1")
        XCTAssertEqual(r.verification, .mismatch)
        XCTAssertEqual(t.count("current"), 21)
        XCTAssertEqual(clock.total, 2, accuracy: 0.001)
    }

    func testUnverifiedWithoutCurrent() async throws {
        let t = MockTransport { r in op(r) == "hello" ? helloReply(ops: ["hello", "list", "load"]) : ["ok": true] }
        let r = try await client(t).load(id: "a")
        XCTAssertEqual(r.verification, .unverified)
        XCTAssertEqual(t.count("current"), 0)
    }

    func testUnverifiedWhenCurrentHasNoId() async throws {
        let t = loadPlugin { _, _ in ["ok": true] }
        let r = try await client(t).load(id: "a")
        XCTAssertEqual(r.verification, .unverified)
    }

    func testCurrentFailureLeavesLoadUnverified() async throws {
        let t = loadPlugin { _, _ in errorReply("failed") }
        let r = try await client(t).load(id: "a")
        XCTAssertEqual(r.verification, .unverified)
        XCTAssertEqual(t.count("current"), 1)
    }

    func testThrottleKeepsToLoadsPerMinute() async throws {
        let t = loadPlugin(helloExtra: ["limits": ["loadsPerMinute": 3]]) { _, id in ["ok": true, "id": id] }
        let clock = FakeClock()
        let c = client(t, clock)
        for i in 0..<3 { _ = try await c.load(id: "p/\(i)") }
        XCTAssertTrue(clock.slept.filter { $0 > 1 }.isEmpty)
        _ = try await c.load(id: "p/3")
        XCTAssertEqual(clock.slept.filter { $0 > 1 }.count, 1)
        // The fourth load went out no earlier than 60 s after the first.
        XCTAssertGreaterThanOrEqual(clock.total, 59.9)
        XCTAssertEqual(t.count("load"), 4)
    }

    func testRateLimitedNormalizesAndHolds() async {
        let t = MockTransport { r in
            switch op(r) {
            case "hello": return helloReply()
            default: return errorReply("rate_limited")
            }
        }
        let c = client(t)
        do { _ = try await c.load(id: "a"); XCTFail() } catch {
            XCTAssertEqual(error as? RelayError, .plugin(code: "rate_limited", message: nil, retryAfterMs: 60_000))
        }
        // Inside the wait the client does not ask again.
        do { _ = try await c.load(id: "b"); XCTFail() } catch {
            XCTAssertEqual((error as? RelayError)?.pluginCode, "rate_limited")
        }
        XCTAssertEqual(t.count("load"), 1)
    }

    func testRateLimitedWaitPassesWithTime() async throws {
        let n = Counter()
        let t = MockTransport { r in
            switch op(r) {
            case "hello": return helloReply(ops: ["hello", "load"])
            default: return n.bump() == 1 ? errorReply("rate_limited", ["retryAfterMs": 5000]) : ["ok": true]
            }
        }
        let clock = FakeClock()
        let c = client(t, clock)
        do { _ = try await c.load(id: "a"); XCTFail() } catch {
            XCTAssertEqual(error as? RelayError, .plugin(code: "rate_limited", message: nil, retryAfterMs: 5000))
        }
        await clock.clock.sleep(5.1)
        _ = try await c.load(id: "a")
        XCTAssertEqual(t.count("load"), 2)
    }

    /// HOSTING.md section 3: every error reply reaches the caller with the code the table names.
    func testErrorMappingTable() async {
        let codes = [
            "busy", "rate_limited", "needs_authorization", "not_entitled", "not_available", "unsaved", "denied",
            "bad_request", "unsupported", "not_found", "failed",
        ]
        for code in codes {
            let t = MockTransport { r in op(r) == "hello" ? helloReply() : errorReply(code, ["message": "m\u{202E}sg"])
            }
            await assertPluginError(code) { _ = try await client(t).load(id: "a") }
        }
        let t = MockTransport { r in
            op(r) == "hello"
                ? helloReply()
                : errorReply("kaboom", ["message": "x", "reason": "licence-key-ABC123", "retryAfterMs": 5])
        }
        do { _ = try await client(t).load(id: "a"); XCTFail() } catch {
            XCTAssertEqual(error as? RelayError, .plugin(code: "failed", message: "x", retryAfterMs: 5))
        }
    }

    func testReplyWithoutOkIsAViolation() async {
        let t = MockTransport { r in op(r) == "hello" ? helloReply() : ["id": "a"] }
        do { _ = try await client(t).load(id: "a"); XCTFail() } catch {
            XCTAssertEqual(error as? RelayError, .protocolViolation("reply without ok"))
        }
    }

    func testUnsavedThenDiscard() async throws {
        let t = MockTransport { r in
            switch op(r) {
            case "hello": return helloReply(ops: ["hello", "load"])
            default: return r["discardEdits"] as? Bool == true ? ["ok": true] : errorReply("unsaved")
            }
        }
        let c = client(t)
        await assertPluginError("unsaved") { _ = try await c.load(id: "a") }
        _ = try await c.load(id: "a", discardEdits: true, reveal: true)
        XCTAssertEqual(t.requests.last?["discardEdits"] as? Bool, true)
        XCTAssertEqual(t.requests.last?["reveal"] as? Bool, true)
        XCTAssertNil(t.requests[1]["discardEdits"])
    }

    func testAsyncLoadWaitsForTheEvent() async throws {
        let n = Counter()
        let t = MockTransport { r in
            switch op(r) {
            case "hello": return helloReply(extra: ["limits": ["loadMode": "async"]])
            case "events":
                let k = n.bump()
                return ["ok": true, "next": "e\(k)", "events": k == 3 ? [["type": "loaded", "id": "a"]] : []]
            case "load": return ["ok": true, "pending": true]
            default: return ["ok": true, "id": "a"]
            }
        }
        let r = try await client(t).load(id: "a", async: true)
        XCTAssertEqual(r.verification, .verified)
        XCTAssertEqual(t.requests.first { op($0) == "load" }?["async"] as? Bool, true)
        XCTAssertEqual(t.requests.filter { op($0) == "events" }.map { $0["since"] as? String }, [nil, "e1", "e2"])
    }

    func testAsyncLoadFailureThrows() async {
        let n = Counter()
        let t = MockTransport { r in
            switch op(r) {
            case "hello": return helloReply(extra: ["limits": ["loadMode": "async"]])
            case "events":
                return [
                    "ok": true, "next": "e\(n.bump())",
                    "events": n.value < 2
                        ? [] : [["type": "loadFailed", "id": "a", "error": ["code": "not_available"]]],
                ]
            default: return ["ok": true, "pending": true]
            }
        }
        await assertPluginError("not_available") { _ = try await client(t).load(id: "a", async: true) }
    }

    func testAsyncFlagIsIgnoredWithoutAsyncMode() async throws {
        let t = loadPlugin { _, id in ["ok": true, "id": id] }
        _ = try await client(t).load(id: "a", async: true)
        XCTAssertNil(t.requests.first { op($0) == "load" }?["async"])
        XCTAssertEqual(t.count("events"), 0)
    }

    func testRequestSizeCap() async {
        let t = MockTransport { _ in helloReply() }
        let c = client(t)
        do {
            _ = try await c.entitled(ids: (0..<200).map { "\($0)" + String(repeating: "x", count: 500) }); XCTFail()
        } catch {
            guard case .protocolViolation = error as! RelayError else { return XCTFail() }
        }
    }
}

final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var v = ""
    func set(_ s: String) { lock.lock(); v = s; lock.unlock() }
    var value: String { lock.lock(); defer { lock.unlock() }; return v }
}
