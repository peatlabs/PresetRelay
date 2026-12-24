// SPDX-License-Identifier: Apache-2.0
import AVFoundation
import AudioToolbox
import Foundation
import PresetRelayHost
import PresetRelayHostAudioUnit
import XCTest

@testable import PresetRelayHostAudioUnit

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    func bump() { lock.lock(); n += 1; lock.unlock() }
}

final class AttachedTransportTests: XCTestCase {
    private func fake(
        _ counter: Counter, timeout: TimeInterval = 2, reply: @escaping ([String: Any]) throws -> [String: Any] = { $0 }
    ) -> AttachedAudioUnitTransport {
        AttachedAudioUnitTransport(name: "fake", timeout: timeout) {
            { request in
                counter.bump(); return try reply(request)
            }
        }
    }

    func testAllowListIsReadOnly() {
        XCTAssertEqual(AttachedAudioUnitTransport.allowedOps, ["hello", "current", "events"])
    }

    func testAllowedOpsReachThePlugin() async throws {
        let counter = Counter()
        let t = fake(counter) { ["relay": 1, "echo": $0["op"] as Any] }
        for op in AttachedAudioUnitTransport.allowedOps.sorted() {
            let reply = try await t.send(["op": op, "v": 1], timeout: 5)
            XCTAssertEqual(reply["echo"] as? String, op)
        }
        XCTAssertEqual(counter.value, 3)
    }

    func testDeniedOpsNeverReachThePlugin() async throws {
        let counter = Counter()
        let t = fake(counter)
        let denied: [[String: Any]] = [["op": "load", "id": "x"], ["op": "list"], ["op": "get"], ["op": ""], ["v": 1]]
        for request in denied {
            do {
                _ = try await t.send(request, timeout: 5)
                XCTFail("sent \(request)")
            } catch let error as RelayError {
                let op = request["op"] as? String ?? "(none)"
                XCTAssertEqual(error, .transport("op not allowed on an attached instance: \(op)"))
            }
        }
        XCTAssertEqual(counter.value, 0)
    }

    func testDeadInstance() async {
        let t = AttachedAudioUnitTransport(name: nil, timeout: 2) { nil }
        do {
            _ = try await t.send(["op": "hello"], timeout: 5)
            XCTFail("expected an error")
        } catch { XCTAssertEqual(error as? RelayError, .transport("instance is gone")) }
    }

    func testReleasedAVAudioUnitReportsGone() async throws {
        // A real unit that is released by its owner must not be kept alive by the transport.
        let desc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_Delay,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var unit: AVAudioUnit? = try await withCheckedThrowingContinuation { cont in
            AVAudioUnit.instantiate(with: desc, options: .loadInProcess) { u, e in
                if let u { cont.resume(returning: u) } else { cont.resume(throwing: e ?? RelayError.timeout) }
            }
        }
        let t = AttachedAudioUnitTransport(unit!, timeout: 2)
        unit = nil
        do {
            _ = try await t.send(["op": "hello"], timeout: 5)
            XCTFail("expected an error")
        } catch { XCTAssertEqual(error as? RelayError, .transport("instance is gone")) }
    }

    func testTimeoutDoesNotBlockTheCaller() async {
        let t = fake(Counter(), timeout: 0.2) { _ in
            Thread.sleep(forTimeInterval: 1); return [:]
        }
        let start = Date()
        do {
            _ = try await t.send(["op": "hello"], timeout: 30)
            XCTFail("expected a timeout")
        } catch { XCTAssertEqual(error as? RelayError, .timeout) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.9)
    }

    func testIntegrationOdin2HelloAndCurrent() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["PRESETRELAY_IT"] == "1", "set PRESETRELAY_IT=1")
        let path =
            env["PRESETRELAY_IT_COMPONENT"]
            ?? "\(NSHomeDirectory())/Library/Audio/Plug-Ins/Components/Odin2.component"
        try XCTSkipUnless(FileManager.default.fileExists(atPath: path), "Odin2.component not installed")
        // The test, not the transport, loads the plugin.
        let desc = try AudioUnitTarget.component(path: path).resolve()
        let unit: AVAudioUnit = try await withCheckedThrowingContinuation { cont in
            AVAudioUnit.instantiate(with: desc, options: .loadInProcess) { u, e in
                if let u { cont.resume(returning: u) } else { cont.resume(throwing: e ?? RelayError.timeout) }
            }
        }
        let t = AttachedAudioUnitTransport(unit, timeout: 10)
        let hello = try await t.send(["op": "hello", "v": 1], timeout: 10)
        XCTAssertEqual(hello["relay"] as? Int, 1)
        let current = try await t.send(["op": "current", "v": 1], timeout: 10)
        XCTAssertNotNil(current["ok"])
        do {
            _ = try await t.send(["op": "list", "v": 1], timeout: 10)
            XCTFail("list must be denied")
        } catch { XCTAssertEqual(error as? RelayError, .transport("op not allowed on an attached instance: list")) }
        withExtendedLifetime(unit) {}
    }

    func testRouteByLoadMode() {
        typealias T = AttachedAudioUnitTransport
        XCTAssertEqual(T.route(isV3: true, loadedInProcess: false), .channel)
        XCTAssertEqual(T.route(isV3: true, loadedInProcess: true), .channel)
        XCTAssertEqual(T.route(isV3: false, loadedInProcess: true), .property)
        XCTAssertEqual(T.route(isV3: false, loadedInProcess: false), .refused)
    }
}
