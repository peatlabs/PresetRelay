// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest

/// Runs the real presetrelay-scan binary with options that load no plugin.
final class ScanOptionsTests: XCTestCase {
    private func run(_ args: [String]) throws -> (status: Int32, out: String, err: String) {
        let dir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let exe = dir.appendingPathComponent("presetrelay-scan")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: exe.path), "presetrelay-scan not built")
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let text = { (pipe: Pipe) in String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }
        let o = text(out), e = text(err)
        p.waitUntilExit()
        return (p.terminationStatus, o, e)
    }

    func testCleanExitNeedsAValue() throws {
        let r = try run(["--clean-exit"])
        XCTAssertEqual(r.status, 2)
        XCTAssertTrue(r.err.contains("--clean-exit needs a value"), r.err)
    }

    func testUnreadableCleanExitFileIsAUsageError() throws {
        let r = try run(["--clean-exit", "/nonexistent/clean.txt", "--list-plugins"])
        XCTAssertEqual(r.status, 2)
        XCTAssertTrue(r.err.contains("clean-exit file"), r.err)
    }

    func testCleanExitFileIsAccepted() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("clean-\(UUID().uuidString).txt")
        try "# plugins whose destructors must run\nSome Plugin\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let r = try run(["--clean-exit", file.path, "--list-plugins"])
        XCTAssertEqual(r.status, 0, r.err)
    }

    func testHelpDescribesCleanExit() throws {
        let r = try run(["--help"])
        XCTAssertEqual(r.status, 0)
        XCTAssertTrue(r.out.contains("--clean-exit <file>"), r.out)
    }
}
