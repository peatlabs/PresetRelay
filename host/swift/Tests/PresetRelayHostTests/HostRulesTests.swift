// SPDX-License-Identifier: Apache-2.0
import XCTest

@testable import PresetRelayHost

/// test-vectors/host-rules.json: the rules the Swift host, the C++ host and both helpers must classify identically.
final class HostRulesTests: XCTestCase {
    private func doc() throws -> Dict {
        try loadJSON(repoRoot.appendingPathComponent("test-vectors/host-rules.json")) as! Dict
    }

    func testIDs() throws {
        let san = Sanitizer()
        for v in try doc()["ids"] as! [Dict] {
            XCTAssertEqual(san.isValidID(v["id"] as! String), v["ok"] as! Bool, "id: \(v["why"] as! String)")
        }
    }

    func testNames() throws {
        let san = Sanitizer()
        for v in try doc()["names"] as! [Dict] {
            let why = v["why"] as! String
            let out = san.text(v["in"] as! String, limit: v["limit"] as! Int)
            XCTAssertTrue(Sanitizer.sameScalars(out, v["out"] as! String), "name text: \(why)")
            XCTAssertEqual(san.hasVisible(out), v["readable"] as! Bool, "name readable: \(why)")
        }
    }

    func testLinks() throws {
        let san = Sanitizer()
        for v in try doc()["links"] as! [Dict] {
            let link = v["in"] as! String
            XCTAssertEqual(
                san.httpsLink(link) != nil, v["ok"] as! Bool, "link \(link.prefix(60)): \(v["why"] as! String)")
        }
    }

    func testRepeatedKeysKeepTheLast() throws {
        for v in try doc()["repeatedKeys"] as! [Dict] {
            let why = v["why"] as! String
            var at: Any? = JSON.object(from: Data((v["text"] as! String).utf8))
            XCTAssertNotNil(at, why)
            for step in v["path"] as! [Any] {
                if let key = step as? String { at = (at as? Dict)?[key] } else if let n = step as? Int {
                    let a = at as? [Any]
                    at = a.flatMap { n < $0.count ? $0[n] : nil }
                }
            }
            if v["value"] is NSNull { XCTAssertNil(at, why) } else if let s = v["value"] as? String {
                XCTAssertEqual(at as? String, s, why)
            } else { XCTAssertEqual(at as? Int, v["value"] as? Int, why) }
        }
    }

    func testMalformedTextIsRefused() {
        for text in ["", "{", "{\"a\":1,}", "{\"a\" 1}", "[1,2", "{\"a\":1} x", "{\"a\":1,\"a\"}"] {
            XCTAssertNil(JSON.object(from: Data(text.utf8)), text)
        }
    }

    func testRawIsKeptOnlyOnRequest() {
        let record: Dict = ["id": "a", "name": "N"]
        guard case .preset(let lean) = Sanitizer().record(record) else { return XCTFail() }
        XCTAssertTrue(lean.raw.isEmpty)
        guard case .preset(let kept) = Sanitizer(keepRaw: true).record(record) else { return XCTFail() }
        XCTAssertEqual(kept.raw["id"] as? String, "a")
    }
}
