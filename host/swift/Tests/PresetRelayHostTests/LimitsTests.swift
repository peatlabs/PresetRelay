// SPDX-License-Identifier: Apache-2.0
import XCTest

@testable import PresetRelayHost

final class LimitsTests: XCTestCase {
    private func load(retryAfterMs: Any) -> (RelayClient, MockTransport) {
        let t = MockTransport { r in
            op(r) == "hello" ? helloReply() : errorReply("rate_limited", ["retryAfterMs": retryAfterMs])
        }
        return (client(t), t)
    }

    func testRetryAfterIsClamped() async {
        for huge: Any in [Int.max, 9_007_199_254_740_991.0, 601_000] {
            let (c, t) = load(retryAfterMs: huge)
            do { _ = try await c.load(id: "a"); XCTFail() } catch {
                XCTAssertEqual(error as? RelayError, .plugin(code: "rate_limited", message: nil, retryAfterMs: 600_000))
            }
            do { _ = try await c.load(id: "b"); XCTFail() } catch {
                guard case .plugin("rate_limited", _, let ms?) = error as! RelayError else { return XCTFail() }
                XCTAssertLessThanOrEqual(ms, 600_000)
            }
            XCTAssertEqual(t.count("load"), 1)
        }
    }

    func testListingDeadlineSpansPages() async {
        // Every page is answered busy once first: each page alone is quick, the listing as a whole is not.
        let pages = Counter()
        let t = MockTransport { r in
            if op(r) == "hello" { return helloReply() }
            let off = Int((r["cursor"] as? String) ?? "0") ?? 0
            if pages.bump() % 2 == 1 { return errorReply("busy") }
            return ["ok": true, "presets": [rec(off)], "revision": "r1", "next": "\(off + 1)"]
        }
        var defaults = HostDefaults()
        defaults.listingDeadline = 10
        let clock = FakeClock()
        let c = RelayClient(transport: t, defaults: defaults, clock: clock.clock)
        do { _ = try await c.listAll(); XCTFail("expected timeout") } catch {
            XCTAssertEqual(error as? RelayError, .timeout)
        }
        XCTAssertLessThan(t.count("list"), 20)
    }

    func testBusyBudgetIsOneForTheWholeListing() async {
        let calls = Counter()
        let t = MockTransport { r in
            if op(r) == "hello" { return helloReply() }
            let off = Int((r["cursor"] as? String) ?? "0") ?? 0
            if calls.bump() % 2 == 1 { return errorReply("busy") }
            return ["ok": true, "presets": [rec(off)], "revision": "r1", "next": "\(off + 1)"]
        }
        await assertPluginError("busy") { _ = try await client(t).listAll() }
        XCTAssertEqual(t.count("list"), 81)  // 40 busy answers waited out, each followed by a page, then the 41st busy
    }

    func testRecordAndListingByteCaps() async throws {
        func record(_ i: Int, _ junk: Int) -> Dict {
            ["id": "p/\(i)", "name": "P\(i)", "junk": String(repeating: "j", count: junk)]
        }
        var caps = HostCaps()
        caps.recordBytes = 500
        let one = MockTransport { r in
            op(r) == "hello"
                ? helloReply()
                : ["ok": true, "presets": [record(1, 10), record(2, 1000), record(3, 10)], "revision": "r"]
        }
        let l = try await client(one, FakeClock(), caps: caps).listAll()
        XCTAssertEqual(l.presets.map(\.id), ["p/1", "p/3"])
        XCTAssertEqual(l.drops.overLimit, 1)

        caps = HostCaps()
        caps.listingBytes = 5_000
        let pages = Counter()
        let many = MockTransport { r in
            if op(r) == "hello" { return helloReply() }
            let n = pages.bump()
            return ["ok": true, "presets": (0..<5).map { record(n * 10 + $0, 400) }, "revision": "r", "next": "n\(n)"]
        }
        let m = try await client(many, FakeClock(), caps: caps).listAll()
        XCTAssertTrue(m.truncated)
        XCTAssertLessThan(m.presets.count, 15)
        XCTAssertLessThanOrEqual(pages.value, 3)
    }

    func testByteScanCountsValuesAndDepth() {
        func within(_ s: String, depth: Int = 64, nodes: Int = 3_000_000) -> Bool {
            JSON.bytesWithinLimits(Data(s.utf8), maxDepth: depth, maxNodes: nodes)
        }
        XCTAssertTrue(within(#"{"ok":true,"x":[0,1,2],"s":"a]}[,\"{"}"#))
        XCTAssertTrue(within("[" + String(repeating: "0,", count: 99) + "0]", nodes: 101))
        XCTAssertFalse(within("[" + String(repeating: "0,", count: 99) + "0]", nodes: 100))
        XCTAssertTrue(within(String(repeating: "[", count: 64) + String(repeating: "]", count: 64)))
        XCTAssertFalse(within(String(repeating: "[", count: 65) + String(repeating: "]", count: 65)))
        XCTAssertFalse(within(#"{"a":{"b":{"c":1}}}"#, depth: 2))
        XCTAssertTrue(within(#"{"a":{"b":{"c":1}}}"#, depth: 3))
        // Object keys are not values.
        XCTAssertTrue(within(#"{"a":1,"b":2}"#, nodes: 3))
        XCTAssertFalse(within(#"{"a":1,"b":2}"#, nodes: 2))
        // A 16 MiB line of tiny items is refused without a parse.
        let big = Data(("[" + String(repeating: "0,", count: 3_100_000) + "0]").utf8)
        XCTAssertFalse(JSON.bytesWithinLimits(big))
    }

    func testParsedValueLimitsStopEarly() {
        let flat: [Any] = Array(repeating: 0, count: 3_000_001)
        XCTAssertFalse(JSON.isWithinLimits(["ok": true, "x": flat]))
        XCTAssertTrue(JSON.isWithinLimits(["ok": true, "x": Array(repeating: 0, count: 1000)]))
        var deep: Any = 1
        for _ in 0..<65 { deep = [deep] }
        XCTAssertFalse(JSON.isWithinLimits(deep))
        XCTAssertEqual(JSON.encodedSize(["a": "xx"], limit: 100) != nil, true)
        XCTAssertNil(JSON.encodedSize(["a": String(repeating: "x", count: 200)], limit: 100))
    }

    func testWorkerReplyLineRefusesTinyItems() {
        var deep: Any = 1
        for _ in 0..<70 { deep = [deep] }
        let line = WorkerWire.replyLine(id: 1, ["ok": true, "x": deep])
        XCTAssertTrue(String(decoding: line, as: UTF8.self).contains("\"error\""))
        let fine = WorkerWire.replyLine(id: 1, ["ok": true, "x": [1, 2, 3]])
        XCTAssertTrue(String(decoding: fine, as: UTF8.self).contains("\"reply\""))
    }

    func testEntitledAsksEachItemOnce() async throws {
        let t = MockTransport { r in
            op(r) == "hello"
                ? helloReply() : ["ok": true, "entitled": ["a": "owned", "b": "owned", "c": "not_owned"]]
        }
        let answers = try await client(t).entitled(packs: ["a", "b"], ids: ["b", "c", "c"])
        XCTAssertEqual(answers, ["a": .owned, "b": .owned, "c": .notOwned])
        let sent = t.requests.last { op($0) == "entitled" }
        XCTAssertEqual(sent?["packs"] as? [String], ["a", "b"])
        XCTAssertEqual(sent?["ids"] as? [String], ["c"])
    }
}
