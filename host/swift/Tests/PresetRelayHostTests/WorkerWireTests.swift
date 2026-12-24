// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest

@testable import PresetRelayHost

final class WorkerWireTests: XCTestCase {
    private func object(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    func testParseRequest() {
        let r = WorkerWire.parseRequest(Data(#"{"id":7,"request":{"op":"hello","v":1}}"#.utf8))
        XCTAssertEqual(r?.id, 7)
        XCTAssertEqual(r?.request["op"] as? String, "hello")
    }

    func testParseRequestRejectsMalformed() {
        for bad in [
            "", "not json", "[]", #"{"request":{}}"#, #"{"id":"1","request":{}}"#, #"{"id":1}"#,
            #"{"id":1,"request":[]}"#,
        ] {
            XCTAssertNil(WorkerWire.parseRequest(Data(bad.utf8)), bad)
        }
    }

    func testReplyLineFraming() {
        let line = WorkerWire.replyLine(id: 3, ["ok": true, "n": 2])
        XCTAssertEqual(line.last, 0x0A)
        XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1)
        let obj = object(line)
        XCTAssertEqual(obj["id"] as? Int, 3)
        XCTAssertEqual((obj["reply"] as? [String: Any])?["n"] as? Int, 2)
    }

    func testReplyWithNewlineStaysOneLine() {
        let line = WorkerWire.replyLine(id: 1, ["text": "a\nb"])
        XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1)
    }

    func testReplyOverLimitIsRefused() {
        let line = WorkerWire.replyLine(id: 9, ["text": String(repeating: "x", count: WorkerWire.maxReplyBytes)])
        let obj = object(line)
        XCTAssertEqual(obj["id"] as? Int, 9)
        XCTAssertNil(obj["reply"])
        XCTAssertEqual(obj["error"] as? String, "reply too large")
    }

    func testNonJSONValuesAreConverted() {
        let line = WorkerWire.replyLine(
            id: 1, ["d": Data([1, 2]), "nan": Double.nan, "date": Date(timeIntervalSince1970: 0)])
        let reply = object(line)["reply"] as? [String: Any]
        XCTAssertEqual(reply?["d"] as? String, "AQI=")
        XCTAssertTrue(reply?["nan"] is NSNull)
        XCTAssertEqual(reply?["date"] as? String, "1970-01-01T00:00:00Z")
    }

    func testStatusLines() {
        XCTAssertEqual(object(WorkerWire.readyLine(plugin: "X"))["ready"] as? Bool, true)
        XCTAssertEqual(object(WorkerWire.failedReadyLine("no"))["ready"] as? Bool, false)
        XCTAssertEqual(object(WorkerWire.byeLine())["bye"] as? String, "idle")
        XCTAssertNil(object(WorkerWire.errorLine(id: nil, "x"))["id"])
    }

    func testReadyLineCarriesDoorwayAndHello() {
        let obj = object(WorkerWire.readyLine(plugin: "X", doorway: "au3", hello: ["relay": 1, "x": Double.nan]))
        XCTAssertEqual(obj["doorway"] as? String, "au3")
        XCTAssertEqual((obj["hello"] as? [String: Any])?["relay"] as? Int, 1)
        XCTAssertTrue((obj["hello"] as? [String: Any])?["x"] is NSNull)
        let bare = object(WorkerWire.readyLine(plugin: "X"))
        XCTAssertNil(bare["doorway"])
        XCTAssertNil(bare["hello"])
    }

    func testOversizedHelloIsLeftOutOfReadyLine() {
        let big = ["text": String(repeating: "x", count: WorkerWire.maxReplyBytes)]
        let obj = object(WorkerWire.readyLine(plugin: "X", doorway: "au2", hello: big))
        XCTAssertEqual(obj["ready"] as? Bool, true)
        XCTAssertNil(obj["hello"])
    }

    func testLineBufferSplitsAcrossChunks() {
        var b = LineBuffer(limit: 100)
        XCTAssertEqual(b.append(Data("ab".utf8))?.count, 0)
        let lines = b.append(Data("c\nde\nf".utf8))
        XCTAssertEqual(lines?.map { String(decoding: $0, as: UTF8.self) }, ["abc", "de"])
        XCTAssertEqual(b.append(Data("\n".utf8))?.map { String(decoding: $0, as: UTF8.self) }, ["f"])
    }

    func testLineBufferLimit() {
        var b = LineBuffer(limit: 4)
        XCTAssertNil(b.append(Data("abcdef".utf8)))
        var ok = LineBuffer(limit: 4)
        XCTAssertNotNil(ok.append(Data("abcdefgh\n".utf8)))
    }

    func testExitModeDefaultsToFast() {
        let r = WorkerWire.extractExitMode(["--component", "/x"])
        XCTAssertEqual(r?.mode, .fast)
        XCTAssertEqual(r?.rest, ["--component", "/x"])
    }

    func testExitModeIsTakenOutOfTheArguments() {
        let r = WorkerWire.extractExitMode(["--exit-mode", "clean", "--au", "aumu", "abcd", "Manu"])
        XCTAssertEqual(r?.mode, .clean)
        XCTAssertEqual(r?.rest, ["--au", "aumu", "abcd", "Manu"])
        XCTAssertEqual(WorkerWire.extractExitMode(["--component", "/x", "--exit-mode", "fast"])?.mode, .fast)
    }

    func testExitModeRejectsMissingOrUnknownValue() {
        XCTAssertNil(WorkerWire.extractExitMode(["--exit-mode"]))
        XCTAssertNil(WorkerWire.extractExitMode(["--exit-mode", "quick", "--component", "/x"]))
        XCTAssertNil(WorkerWire.extractExitMode(["--exit-mode", "", "--component", "/x"]))
    }
}
