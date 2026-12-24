// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest

/// Runs the real worker binary on paths that need no plugin: every exit path must end with `_exit` and a status.
final class WorkerProcessTests: XCTestCase {
    private func run(_ args: [String]) throws -> (status: Int32, out: String, err: String) {
        let dir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let exe = dir.appendingPathComponent("presetrelay-worker")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: exe.path), "presetrelay-worker not built")
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = Pipe()
        try p.run()
        let deadline = Date().addingTimeInterval(20)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); XCTFail("worker did not exit") }
        p.waitUntilExit()
        let text = { (pipe: Pipe) in String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }
        return (p.terminationStatus, text(out), text(err))
    }

    func testBadArgumentsExitWithUsageStatus() throws {
        let r = try run(["--nonsense"])
        XCTAssertEqual(r.status, 64)
        XCTAssertTrue(r.err.contains("usage"), r.err)
    }

    func testReadyFailureWritesLineAndExits() throws {
        let r = try run(["--component", "/nonexistent/None.component"])
        XCTAssertEqual(r.status, 3)
        let line = r.out.split(separator: "\n").first.map(String.init) ?? ""
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(obj["ready"] as? Bool, false)
        XCTAssertNotNil(obj["error"] as? String)
    }

    func testBothExitModesEndWithTheSameStatuses() throws {
        for mode in ["fast", "clean"] {
            let bad = try run(["--exit-mode", mode, "--nonsense"])
            XCTAssertEqual(bad.status, 64, mode)
            let failed = try run(["--exit-mode", mode, "--component", "/nonexistent/None.component"])
            XCTAssertEqual(failed.status, 3, mode)
            XCTAssertTrue(failed.out.contains("\"ready\":false"), failed.out)
        }
    }

    func testUnknownExitModeIsAUsageError() throws {
        for args in [["--exit-mode", "quick", "--component", "/x"], ["--exit-mode"]] {
            let r = try run(args)
            XCTAssertEqual(r.status, 64, "\(args)")
            XCTAssertTrue(r.err.contains("--exit-mode"), r.err)
        }
    }
}
