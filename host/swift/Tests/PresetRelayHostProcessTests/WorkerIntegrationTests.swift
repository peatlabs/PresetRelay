// SPDX-License-Identifier: Apache-2.0
import Foundation
import PresetRelayHost
import PresetRelayHostProcess
import XCTest

/// Runs the real worker against installed plugins. Set `PRESETRELAY_IT=1`; `PRESETRELAY_IT_COMPONENTS` is a
/// colon-separated list of `.component` paths (default: Odin2.component in ~/Library/Audio/Plug-Ins/Components).
final class WorkerIntegrationTests: XCTestCase {
    private func worker() throws -> URL {
        let dir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let url = dir.appendingPathComponent("presetrelay-worker")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: url.path), "presetrelay-worker not built")
        return url
    }

    func testHelloAndListThroughWorker() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["PRESETRELAY_IT"] == "1", "set PRESETRELAY_IT=1")
        let home = NSHomeDirectory()
        let paths = (env["PRESETRELAY_IT_COMPONENTS"] ?? "\(home)/Library/Audio/Plug-Ins/Components/Odin2.component")
            .split(separator: ":").map(String.init)
        for path in paths {
            let t = try WorkerTransport(
                target: .component(path: path), workerExecutable: try worker(), readyTimeout: 90)
            defer { t.shutdown() }
            var hello = try await t.send(["op": "hello", "v": 1], timeout: 30)
            for _ in 0..<120 where hello["building"] as? Bool == true {  // a catalog may still be building
                try await Task.sleep(nanoseconds: 500_000_000)
                hello = try await t.send(["op": "hello", "v": 1], timeout: 30)
            }
            XCTAssertEqual(hello["relay"] as? Int, 1, path)
            let list = try await t.send(["op": "list", "v": 1, "limit": 50], timeout: 60)
            XCTAssertEqual(list["ok"] as? Bool, true, path)
            XCTAssertFalse((list["presets"] as? [Any] ?? []).isEmpty, path)
        }
    }
}
