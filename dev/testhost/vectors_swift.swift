// SPDX-License-Identifier: Apache-2.0
// The same dialogue answered by the Swift helper (PRCatalog). Build and run from the repository root:
//   swiftc -O -parse-as-library plugin/sdk/swift/PresetRelay.swift dev/testhost/vectors_swift.swift -o dev/testhost/vectors_swift
//   tools/vectors.py replay dev/testhost/vectors_swift test-vectors/catalog.fixture.json
import Foundation

@main struct Vectors {
    static func main() {
        guard CommandLine.arguments.count > 1, let data = FileManager.default.contents(atPath: CommandLine.arguments[1]),
              let fx = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { FileHandle.standardError.write(Data("usage: vectors_swift catalog.fixture.json\n".utf8)); exit(2) }
        let plugin = fx["plugin"] as? [String: Any] ?? [:]
        let limits = fx["limits"] as? [String: Any] ?? [:]
        let c = PRCatalog(name: plugin["name"] as? String ?? "", id: plugin["id"] as? String ?? "", access: PRAccess(name: fx["access"] as? String ?? "catalog") ?? .catalog,
                          loadsPerMinute: limits["loadsPerMinute"] as? Int ?? 0)
        let presets = fx["presets"] as? [[String: Any]] ?? []
        let collections = fx["collections"] as? [[String: Any]] ?? []
        let entitled = fx["entitled"] as? [String: String] ?? [:]
        let rights = fx["currentRights"] as? [String: [String: Any]] ?? [:]
        var loaded: String?
        c.records = { presets }
        c.collections = { collections }
        c.load = { id in loaded = id; return .ok }
        c.current = { (loaded, false) }
        c.currentRights = { loaded.flatMap { rights[$0] } }
        c.entitled = { items in Dictionary(items.map { ($0, entitled[$0] ?? "owned") }, uniquingKeysWith: { a, _ in a }) }
        while let line = readLine() {
            let request = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
            let reply = c.handle(request)
            let out = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data("{}".utf8)
            print(String(decoding: out, as: UTF8.self)); fflush(stdout)
        }
    }
}
