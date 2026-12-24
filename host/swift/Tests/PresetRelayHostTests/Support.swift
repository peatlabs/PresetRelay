// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest

@testable import PresetRelayHost

typealias Dict = [String: Any]

/// Answers each request with a closure; records every request.
final class MockTransport: RelayTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [Dict] = []
    private var timeouts: [TimeInterval] = []
    let handler: @Sendable (Dict) throws -> Dict

    init(_ handler: @escaping @Sendable (Dict) throws -> Dict) { self.handler = handler }

    func send(_ request: Dict, timeout: TimeInterval) async throws -> Dict {
        lock.withLock {
            log.append(request); timeouts.append(timeout)
        }
        return try handler(request)
    }

    /// A hello the transport hands over once, like a worker that sent it with its ready line.
    var early: Dict?

    func prefetchedHello() async -> Dict? {
        lock.withLock {
            defer { early = nil }
            return early
        }
    }

    var requests: [Dict] { lock.lock(); defer { lock.unlock() }; return log }
    var seenTimeouts: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return timeouts }
    func ops() -> [String] { requests.compactMap { $0["op"] as? String } }
    func count(_ op: String) -> Int { ops().filter { $0 == op }.count }
}

/// A clock whose sleeps only move a counter.
final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = Date(timeIntervalSince1970: 1_000_000)
    private var log: [TimeInterval] = []

    var slept: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return log }
    var total: TimeInterval { slept.reduce(0, +) }

    var clock: RelayClock {
        RelayClock(
            sleep: { [self] s in
                lock.withLock {
                    log.append(s); t = t.addingTimeInterval(max(0, s))
                }
            },
            now: { [self] in
                lock.lock(); defer { lock.unlock() }; return t
            })
    }
}

func helloReply(
    ops: [String] = [
        "hello", "list", "get", "collections", "collection", "load", "current", "entitled",
        "events", "referenceState", "exportState",
    ],
    revision: String = "r1", extra: Dict = [:]
) -> Dict {
    var d: Dict = [
        "ok": true, "relay": 1, "plugin": ["name": "P", "id": "com.p"], "access": "audition",
        "ops": ops, "revision": revision,
    ]
    for (k, v) in extra { d[k] = v }
    return d
}

func errorReply(_ code: String, _ extra: Dict = [:]) -> Dict {
    var e: Dict = ["code": code]
    for (k, v) in extra { e[k] = v }
    return ["ok": false, "error": e]
}

func rec(_ i: Int) -> Dict { ["id": "p/\(i)", "name": "Preset \(i)"] }

func op(_ r: Dict) -> String { r["op"] as? String ?? "" }

func client(_ t: MockTransport, _ clock: FakeClock = FakeClock(), caps: HostCaps = .reference) -> RelayClient {
    RelayClient(transport: t, caps: caps, clock: clock.clock)
}

/// Repository root, from this file's place at host/swift/Tests/PresetRelayHostTests.
let repoRoot: URL = {
    var u = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { u.deleteLastPathComponent() }
    return u
}()

func loadJSON(_ url: URL) throws -> Any {
    try JSONSerialization.jsonObject(with: Data(contentsOf: url), options: [.fragmentsAllowed])
}

extension XCTestCase {
    func assertPluginError(
        _ code: String, _ body: () async throws -> Void, file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await body()
            XCTFail("expected plugin error \(code)", file: file, line: line)
        } catch let e as RelayError {
            XCTAssertEqual(e.pluginCode, code, "\(e)", file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }
}
