// SPDX-License-Identifier: Apache-2.0
import XCTest

@testable import PresetRelayHost

private func vector(_ path: String) throws -> Dict {
    try loadJSON(repoRoot.appendingPathComponent("test-vectors/messages/\(path)")) as! Dict
}

/// `startupMs`, `requires` of kind hardware and authorization state limited (spec 3.3, 5.2.3, 6).
final class StartupTests: XCTestCase {
    let s = Sanitizer()

    func testDiscoveryStartupMsBounds() {
        func ms(_ v: Any?) -> Int? {
            var d: Dict = ["relay": 1]
            d["startupMs"] = v
            return Discovery.parse(d, source: .discoveryFile)?.startupMs
        }
        XCTAssertEqual(ms(12000), 12000)
        XCTAssertEqual(ms(0), 0)
        XCTAssertEqual(ms(600_000), 600_000)
        XCTAssertNil(ms(600_001))
        XCTAssertNil(ms(-1))
        XCTAssertNil(ms(1.5))
        XCTAssertNil(ms("12000"))
        XCTAssertNil(ms(true))
        XCTAssertNil(ms(nil))
    }

    func testHelloAndManifestCarryStartupMs() throws {
        XCTAssertEqual(try XCTUnwrap(s.hello(try vector("valid/replyHello.6.json"))).plugin.startupMs, 12000)
        XCTAssertNil(try XCTUnwrap(s.hello(try vector("invalid/replyHello.8.json"))).plugin.startupMs)
        XCTAssertNil(try XCTUnwrap(s.hello(try vector("invalid/replyHello.9.json"))).plugin.startupMs)
        XCTAssertNil(s.hello(helloReply())!.plugin.startupMs)
        let m = try Discovery.parseManifest([
            "relay": 1, "plugin": ["name": "P", "id": "com.p", "startupMs": 7000],
            "presets": [["id": "a", "name": "A"]],
        ])
        XCTAssertEqual(m.plugin.startupMs, 7000)
    }

    func testStartLimitMath() {
        let d = HostDefaults.reference
        XCTAssertEqual(Startup.startLimit(startupMs: nil), d.startLimit)
        XCTAssertEqual(Startup.startLimit(startupMs: 0), 60)
        XCTAssertEqual(Startup.startLimit(startupMs: 30_000), 60)
        XCTAssertEqual(Startup.startLimit(startupMs: 30_001), 60.002, accuracy: 0.0001)
        XCTAssertEqual(Startup.startLimit(startupMs: 12_000), 60)
        XCTAssertEqual(Startup.startLimit(startupMs: 100_000), 200)
        XCTAssertEqual(Startup.startLimit(startupMs: 600_000), 1200)
        var short = HostDefaults()
        short.startLimit = 10
        XCTAssertEqual(Startup.startLimit(startupMs: 3000, defaults: short), 10)
        XCTAssertEqual(Startup.startLimit(startupMs: 8000, defaults: short), 16)
    }

    func testHeavyFlag() {
        XCTAssertFalse(Startup.isHeavy(startupMs: nil))
        XCTAssertFalse(Startup.isHeavy(startupMs: 5000))
        XCTAssertTrue(Startup.isHeavy(startupMs: 5001))
        XCTAssertTrue(Startup.isHeavy(startupMs: 600_000))
    }

    func testRequiresHardware() throws {
        guard case .preset(let p) = s.record(try vector("valid/replyGet.4.json")["preset"] as Any) else {
            return XCTFail()
        }
        XCTAssertEqual(p.requires, [Requirement(kind: "hardware", name: "Controller keyboard", hash: nil)])
        XCTAssertTrue(p.available)
        // an unknown kind stays tolerated: the entry is kept without a kind
        guard case .preset(let q) = s.record(try vector("invalid/replyGet.5.json")["preset"] as Any) else {
            return XCTFail()
        }
        XCTAssertEqual(q.requires.count, 1)
        XCTAssertNil(q.requires[0].kind)
    }

    func testHardwareNameIsCleanedAndCapped() {
        let long = String(repeating: "k", count: 500)
        let rec: Dict = [
            "id": "a", "name": "A",
            "state": ["requires": [["kind": "hardware", "name": "Key\u{0007}board\u{202E}" + long]]],
        ]
        guard case .preset(let p) = s.record(rec) else { return XCTFail() }
        let name = p.requires[0].name
        XCTAssertEqual(name.count, 200)
        XCTAssertTrue(name.hasPrefix("Keyboard"))
        XCTAssertFalse(name.unicodeScalars.contains { $0.value == 7 || $0.value == 0x202E })
    }

    func testAuthorizationLimited() throws {
        let h = s.hello(try vector("valid/replyHello.6.json"))!
        XCTAssertEqual(h.authorization, Authorization(state: .limited, reason: .trial))
        let a = s.authorization(["state": "limited", "reason": "demo"])
        XCTAssertEqual(a, Authorization(state: .limited, reason: .demo))
        XCTAssertEqual(s.authorization(["state": "limited"]), Authorization(state: .limited, reason: nil))
        // an unknown reason is tolerated as `other`; an unknown state is not an authorization
        XCTAssertEqual(s.authorization(["state": "limited", "reason": "x"])?.reason, .other)
        XCTAssertNil(s.authorization(["state": "partial"]))
    }

    func testAuthorizationLimitedThroughTheClient() async throws {
        let cur = try vector("valid/replyCurrent.4.json")
        let t = MockTransport { r in op(r) == "hello" ? helloReply() : cur }
        let c = try await client(t).current()
        XCTAssertEqual(c.authorization, Authorization(state: .limited, reason: .demo))
        let bad = try vector("invalid/replyCurrent.3.json")
        let t2 = MockTransport { r in op(r) == "hello" ? helloReply() : bad }
        let c2 = try await client(t2).current()
        XCTAssertEqual(c2.authorization?.state, .limited)
        XCTAssertEqual(c2.authorization?.reason, .other)
    }

    func testAuthorizationChangedLimited() async throws {
        let ev = try vector("valid/replyEvents.7.json")
        let t = MockTransport { r in op(r) == "hello" ? helloReply() : ev }
        let batch = try await client(t).events()
        XCTAssertEqual(batch.events, [.authorizationChanged(.limited)])
        XCTAssertNil(s.event(["type": "authorizationChanged", "state": "partial"] as Dict) { _ in .transport("x") })
    }
}
