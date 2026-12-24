// SPDX-License-Identifier: Apache-2.0
import Foundation
import PresetRelayHost
import PresetRelayHostProcess
import XCTest

@testable import PresetRelayHostProcess

/// Workers here are `/bin/sh` scripts that speak the line protocol; no plugin is loaded.
final class WorkerTransportTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("prworker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func script(_ body: String) throws -> URL {
        let url = dir.appendingPathComponent("w\(UUID().uuidString.prefix(6)).sh")
        try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private let ready = #"echo '{"ready":true,"plugin":"stub"}'"#
    private let echoLoop = """
        while IFS= read -r line; do
          id=${line#\\{\\"id\\":}; id=${id%%,*}
          echo "{\\"id\\":$id,\\"reply\\":{\\"ok\\":true,\\"id\\":$id}}"
        done
        """

    private func transport(
        _ body: String, ready readyTimeout: TimeInterval = 5, idle: TimeInterval = 45
    ) throws -> WorkerTransport {
        WorkerTransport(
            executable: try script(body), arguments: [], readyTimeout: readyTimeout, killGrace: 0.3, idleShutdown: idle)
    }

    private func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    private func waitDead(_ pid: Int32) async -> Bool {
        for _ in 0..<50 {
            if !alive(pid) { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    func testRequestsAreAnsweredInOrder() async throws {
        let t = try transport(ready + "\n" + echoLoop)
        defer { t.shutdown() }
        for _ in 0..<3 {
            let r = try await t.send(["op": "hello"], timeout: 5)
            XCTAssertEqual(r["ok"] as? Bool, true)
        }
        let r = try await t.send(["op": "hello"], timeout: 5)
        XCTAssertEqual(r["id"] as? Int, 4)
    }

    func testReadyLineHelloIsPrefetchedOnce() async throws {
        let line = #"echo '{"ready":true,"plugin":"stub","doorway":"au2","hello":{"relay":1,"revision":"r"}}'"#
        let t = try transport(line + "\n" + echoLoop)
        defer { t.shutdown() }
        XCTAssertNil(t.readyHello)
        let hello = await t.prefetchedHello()
        XCTAssertEqual(hello?["relay"] as? Int, 1)
        XCTAssertEqual(t.doorway, "au2")
        let again = await t.prefetchedHello()
        XCTAssertNil(again)
        XCTAssertNil(t.readyHello)
        let r = try await t.send(["op": "hello"], timeout: 5)  // the worker still answers requests
        XCTAssertEqual(r["ok"] as? Bool, true)
    }

    func testReadyLineWithoutHelloStillWorks() async throws {
        let t = try transport(ready + "\n" + echoLoop)
        defer { t.shutdown() }
        let hello = await t.prefetchedHello()
        XCTAssertNil(hello)
        XCTAssertNil(t.doorway)
        let r = try await t.send(["op": "hello"], timeout: 5)
        XCTAssertEqual(r["ok"] as? Bool, true)
    }

    func testPrefetchedHelloOfFailedStartIsNil() async throws {
        let t = try transport(#"echo '{"ready":false,"error":"cannot load"}'"# + "\n")
        let hello = await t.prefetchedHello()
        XCTAssertNil(hello)
        do {
            _ = try await t.send(["op": "hello"], timeout: 5)
            XCTFail("expected failure")
        } catch { XCTAssertNotNil(error as? RelayError) }
    }

    func testConcurrentSendsAreSerialized() async throws {
        let t = try transport(ready + "\n" + echoLoop)
        defer { t.shutdown() }
        let ids = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<5 { group.addTask { try await t.send(["op": "x"], timeout: 5)["id"] as? Int ?? 0 } }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
        XCTAssertEqual(Set(ids), Set(1...5))
    }

    func testRequestTimeoutReturnsPromptly() async throws {
        let t = try transport(ready + "\nread line\nexec sleep 30\n")
        let started = Date()
        do {
            _ = try await t.send(["op": "hello"], timeout: 0.5)
            XCTFail("expected timeout")
        } catch { XCTAssertEqual(error as? RelayError, .timeout) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testTimedOutWorkerProcessIsGone() async throws {
        let t = try transport(ready + "\nread line\nexec sleep 30\n")
        async let r: [String: Any] = t.send(["op": "hello"], timeout: 0.6)
        try await Task.sleep(nanoseconds: 300_000_000)
        let pid = try XCTUnwrap(t.processIdentifier)
        _ = try? await r
        let gone = await waitDead(pid)
        XCTAssertTrue(gone)
        do {
            _ = try await t.send(["op": "hello"], timeout: 1)
            XCTFail("expected failure")
        } catch {
            guard case .transport(let m)? = error as? RelayError else { return XCTFail("\(error)") }
            XCTAssertTrue(m.contains("worker failed"), m)
        }
    }

    func testSigtermIgnoredEscalatesToSigkill() async throws {
        let t = try transport("trap '' TERM\n" + ready + "\nread line\nwhile :; do sleep 1; done\n")
        async let r: [String: Any] = t.send(["op": "hello"], timeout: 0.5)
        try await Task.sleep(nanoseconds: 300_000_000)
        let pid = try XCTUnwrap(t.processIdentifier)
        _ = try? await r
        let gone = await waitDead(pid)
        XCTAssertTrue(gone)
    }

    func testReadyTimeout() async throws {
        let t = try transport("exec sleep 30\n", ready: 0.5)
        do {
            _ = try await t.send(["op": "hello"], timeout: 5)
            XCTFail("expected timeout")
        } catch { XCTAssertEqual(error as? RelayError, .timeout) }
    }

    func testPluginLoadFailureIsReported() async throws {
        let t = try transport(#"echo '{"ready":false,"error":"cannot load"}'"# + "\n")
        do {
            _ = try await t.send(["op": "hello"], timeout: 5)
            XCTFail("expected failure")
        } catch { XCTAssertEqual(error as? RelayError, .transport("cannot load")) }
    }

    func testPipeCloseMarksFailedWithStderrNote() async throws {
        let t = try transport(ready + "\necho 'the plugin crashed' >&2\nread line\nexit 70\n")
        do {
            _ = try await t.send(["op": "hello"], timeout: 5)
            XCTFail("expected failure")
        } catch {
            guard case .transport(let m)? = error as? RelayError else { return XCTFail("\(error)") }
            XCTAssertTrue(m.contains("exited"), m)
            XCTAssertTrue(m.contains("plugin crashed"), m)
        }
        do {
            _ = try await t.send(["op": "hello"], timeout: 5)
            XCTFail("expected failure")
        } catch { XCTAssertNotNil(error as? RelayError) }
    }

    func testNoRetryAfterFailureStartsNoNewProcess() async throws {
        let marker = dir.appendingPathComponent("starts")
        let t = try transport("echo x >> '\(marker.path)'\n" + ready + "\nread line\nexit 1\n")
        _ = try? await t.send(["op": "hello"], timeout: 5)
        _ = try? await t.send(["op": "hello"], timeout: 5)
        let starts = (try? String(contentsOf: marker))?.split(separator: "\n").count
        XCTAssertEqual(starts, 1)
    }

    func testWorkerStderrIsCleanedBeforeItReachesAnError() async throws {
        // What a plugin prints to stdout lands on the worker's stderr: here a title change, a screen clear and a bidi mark.
        let body = #"printf '\033]0;PWNED\007\033[2J\342\200\256tail\n' >&2; exit 3"#
        let t = try transport(body)
        defer { t.shutdown() }
        do {
            _ = try await t.send(["op": "hello"], timeout: 5)
            XCTFail("expected error")
        } catch let RelayError.transport(message) {
            XCTAssertTrue(message.contains("tail"), message)
            XCTAssertFalse(
                message.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || $0.value == 0x202E }, message)
        }
    }

    func testWorkerErrorLineIsNotFatal() async throws {
        let body =
            ready + """

                while IFS= read -r line; do
                  id=${line#\\{\\"id\\":}; id=${id%%,*}
                  echo "{\\"id\\":$id,\\"error\\":\\"notParticipating\\"}"
                done
                """
        let t = try transport(body)
        defer { t.shutdown() }
        for _ in 0..<2 {
            do {
                _ = try await t.send(["op": "hello"], timeout: 5)
                XCTFail("expected error")
            } catch { XCTAssertEqual(error as? RelayError, .notParticipating) }
        }
    }

    func testIdleExitIsRestartedOnNextRequest() async throws {
        let body =
            ready + """

                read line
                id=${line#\\{\\"id\\":}; id=${id%%,*}
                echo "{\\"id\\":$id,\\"reply\\":{\\"ok\\":true,\\"pid\\":$$}}"
                echo '{"bye":"idle"}'
                exit 0
                """
        let t = try transport(body)
        defer { t.shutdown() }
        let first = try await t.send(["op": "hello"], timeout: 5)
        try await Task.sleep(nanoseconds: 700_000_000)
        let second = try await t.send(["op": "hello"], timeout: 5)
        XCTAssertNotEqual(first["pid"] as? Int, second["pid"] as? Int)
    }

    func testHostIdleShutdownClosesWorker() async throws {
        let t = try transport(ready + "\n" + echoLoop, idle: 0.3)
        _ = try await t.send(["op": "hello"], timeout: 5)
        let pid = try XCTUnwrap(t.processIdentifier)
        let gone = await waitDead(pid)
        XCTAssertTrue(gone)
        let again = try await t.send(["op": "hello"], timeout: 5)
        XCTAssertEqual(again["ok"] as? Bool, true)
        t.shutdown()
    }

    func testOversizedReplyLineFailsWorker() async throws {
        let t = try transport(ready + "\nread line\nhead -c 17000000 /dev/zero | tr '\\0' a\n")
        do {
            _ = try await t.send(["op": "hello"], timeout: 10)
            XCTFail("expected failure")
        } catch {
            guard case .protocolViolation? = error as? RelayError else { return XCTFail("\(error)") }
        }
    }

    func testWorkerArgumentsCarryTheExitModeOnlyWhenClean() {
        let au = WorkerTransport.Target.audioUnit(type: "aumu", sub: "abcd", mfr: "Manu")
        XCTAssertEqual(WorkerTransport.workerArguments(target: au, exitMode: .fast), ["--au", "aumu", "abcd", "Manu"])
        XCTAssertEqual(
            WorkerTransport.workerArguments(target: au, exitMode: .clean),
            ["--exit-mode", "clean", "--au", "aumu", "abcd", "Manu"])
        XCTAssertEqual(
            WorkerTransport.workerArguments(target: .component(path: "/p"), exitMode: .clean),
            ["--exit-mode", "clean", "--component", "/p"])
    }

    func testTransportStartsTheWorkerWithTheExitMode() async throws {
        let log = dir.appendingPathComponent("args.txt")
        let stub = try script("echo \"$@\" > '\(log.path)'\n" + ready + "\n" + echoLoop)
        let t = try WorkerTransport(
            target: .component(path: "/p"), workerExecutable: stub, readyTimeout: 5, exitMode: .clean)
        defer { t.shutdown() }
        _ = try await t.send(["op": "hello"], timeout: 5)
        let text = try String(contentsOf: log, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(text, "--exit-mode clean --component /p")
    }
}
