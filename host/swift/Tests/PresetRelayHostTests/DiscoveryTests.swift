// SPDX-License-Identifier: Apache-2.0
import XCTest

@testable import PresetRelayHost

final class DiscoveryTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "prhost-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func write(_ path: String, _ text: String) throws {
        let u = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: u, atomically: true, encoding: .utf8)
    }

    func bundle(_ name: String, discovery: String? = nil, plist: [String: Any]? = nil) throws -> URL {
        let b = "\(name).component"
        if let discovery { try write("\(b)/Contents/Resources/PresetRelay/discovery.json", discovery) }
        if let plist {
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent("\(b)/Contents"), withIntermediateDirectories: true)
            try data.write(to: dir.appendingPathComponent("\(b)/Contents/Info.plist"))
        }
        return dir.appendingPathComponent(b)
    }

    func testDiscoveryFile() throws {
        let b = try bundle(
            "A", discovery: #"{"relay":1,"access":"audition","kind":"effect","manifest":"manifest.json"}"#)
        let i = try XCTUnwrap(Discovery.info(inBundle: b))
        XCTAssertEqual(
            i,
            DiscoveryInfo(relay: 1, access: .audition, kind: .effect, manifest: "manifest.json", source: .discoveryFile)
        )
        XCTAssertTrue(i.takesPart)
    }

    func testInfoPlistKey() throws {
        let b = try bundle(
            "B", plist: ["CFBundleIdentifier": "com.b", "PresetRelay": ["relay": 1, "access": "weird"]])
        let i = try XCTUnwrap(Discovery.info(inBundle: b))
        XCTAssertEqual(i.source, .infoPlist)
        XCTAssertEqual(i.access, .catalog)
        XCTAssertEqual(Discovery.bundleIdentifier(b), "com.b")
    }

    func testOnlyRelayOneTakesPart() throws {
        let b = try bundle("C", discovery: #"{"relay":2,"access":"catalog"}"#)
        XCTAssertFalse(try XCTUnwrap(Discovery.info(inBundle: b)).takesPart)
        XCTAssertNil(Discovery.parse(["relay": "1"], source: .infoPlist))
        XCTAssertNil(Discovery.parse(["access": "catalog"], source: .infoPlist))
        XCTAssertNil(Discovery.info(inBundle: try bundle("D", discovery: "not json")))
        XCTAssertNil(Discovery.info(inBundle: dir.appendingPathComponent("missing.component")))
    }

    func testManifestPathMustStayInside() {
        for bad in ["../x.json", "/etc/x.json", "a/../../x", "file:x"] {
            XCTAssertNil(Discovery.parse(["relay": 1, "manifest": bad], source: .discoveryFile)?.manifest, bad)
        }
    }

    func testClapFeatureScan() throws {
        try write("x.clap", "binary\u{0}presetrelay\u{0}more")
        try write("y.clap", "binary only")
        XCTAssertTrue(Discovery.clapAdvertises(dir.appendingPathComponent("x.clap")))
        XCTAssertFalse(Discovery.clapAdvertises(dir.appendingPathComponent("y.clap")))
        XCTAssertFalse(Discovery.clapAdvertises(dir.appendingPathComponent("none.clap")))
    }

    // MARK: manifests

    let manifestText = """
        {"relay":1,"plugin":{"name":"Ex","id":"com.ex",
          "identity":{"au":{"type":"aumu","subtype":"Exmp","manufacturer":"Exam"}}},
         "revision":"7",
         "presets":[{"id":"a","name":"A\u{202E}A","rights":{"level":"restricted","acquire":"http://x.y/z"}},
                    {"id":"a","name":"dup"},{"name":"noid"},{"id":"b","name":"B","origin":"pack"}],
         "collections":[{"id":"c","name":"C","presetIds":["a","ghost","b"]}],
         "packs":[{"id":"p","rights":{"level":"free"}}],"policy":{"ai":"deny"}}
        """

    func testManifestReadAndValidate() throws {
        try write("m.json", manifestText)
        let m = try Discovery.readManifest(at: dir.appendingPathComponent("m.json"))
        XCTAssertEqual(m.plugin.id, "com.ex")
        XCTAssertEqual(m.revision, "7")
        XCTAssertEqual(m.presets.map(\.id), ["a", "b"])
        XCTAssertEqual(m.presets[0].name, "AA")
        XCTAssertNil(m.presets[0].rights?.acquire)
        XCTAssertEqual(m.drops.duplicate, 1)
        XCTAssertEqual(m.drops.invalidID, 1)
        XCTAssertEqual(m.collections[0].presetIds, ["a", "b"])
        XCTAssertEqual(m.danglingMembers, 1)
        XCTAssertEqual(m.policy?.ai, .deny)
        XCTAssertEqual(m.packs.count, 1)
        XCTAssertEqual(m.plugin.identity["au"]?["subtype"], "Exmp")
    }

    func testManifestRejections() throws {
        func parse(_ s: String) throws -> Manifest {
            try Discovery.parseManifest(try JSONSerialization.jsonObject(with: Data(s.utf8)) as! [String: Any])
        }
        XCTAssertThrowsError(
            try parse(#"{"relay":2,"plugin":{"name":"a","id":"b"},"presets":[{"id":"a","name":"a"}]}"#)
        ) {
            XCTAssertEqual($0 as? ManifestError, .notParticipating)
        }
        XCTAssertThrowsError(try parse(#"{"plugin":{"name":"a","id":"b"},"presets":[{"id":"a","name":"a"}]}"#))
        XCTAssertThrowsError(try parse(#"{"relay":1,"plugin":{"name":"a"},"presets":[{"id":"a","name":"a"}]}"#))
        XCTAssertThrowsError(try parse(#"{"relay":1,"plugin":{"name":"a","id":"b"},"presets":[]}"#))
        XCTAssertThrowsError(try parse(#"{"relay":1,"plugin":{"name":"a","id":"b"}}"#))
        try write("bad.json", "[1,2]")
        XCTAssertThrowsError(try Discovery.readManifest(at: dir.appendingPathComponent("bad.json"))) {
            XCTAssertEqual($0 as? ManifestError, .notJSON)
        }
        XCTAssertThrowsError(try Discovery.readManifest(at: dir.appendingPathComponent("nope.json"))) {
            XCTAssertEqual($0 as? ManifestError, .unreadable)
        }
    }

    func testManifestLookupOrderAndIdentityMatch() throws {
        let sys = dir.appendingPathComponent("sys"), usr = dir.appendingPathComponent("usr")
        let roots = ManifestRoots(system: sys, user: usr)
        let b = try bundle("E", discovery: #"{"relay":1}"#, plist: ["CFBundleIdentifier": "com.e"])
        XCTAssertNil(Discovery.manifest(bundle: b, roots: roots))
        try write(
            "usr/com.e/manifest.json",
            manifestText.replacingOccurrences(of: "\"revision\":\"7\"", with: "\"revision\":\"user\""))
        XCTAssertEqual(Discovery.manifest(bundle: b, roots: roots)?.revision, "user")
        try write(
            "sys/com.e/manifest.json",
            manifestText.replacingOccurrences(of: "\"revision\":\"7\"", with: "\"revision\":\"system\""))
        XCTAssertEqual(Discovery.manifest(bundle: b, roots: roots)?.revision, "system")
        try write("E.component/Contents/Resources/PresetRelay/manifest.json", manifestText)
        XCTAssertEqual(Discovery.manifest(bundle: b, roots: roots)?.revision, "7")
        // a bundle with another identifier is matched by the AU identity
        let other = try bundle("F", plist: ["CFBundleIdentifier": "com.other"])
        XCTAssertNil(Discovery.manifest(bundle: other, roots: roots))
        let au = ["type": "aumu", "subtype": "Exmp", "manufacturer": "Exam"]
        XCTAssertNotNil(Discovery.manifest(bundle: other, au: au, roots: roots))
        XCTAssertNil(
            Discovery.manifest(
                bundle: other, au: ["type": "aumu", "subtype": "Nope", "manufacturer": "Exam"], roots: roots))
    }

    // MARK: scan policy

    func testScanPolicy() {
        let yes = DiscoveryInfo(relay: 1, access: .catalog, kind: .unspecified, manifest: nil, source: .discoveryFile)
        let v2 = DiscoveryInfo(relay: 2, access: .catalog, kind: .unspecified, manifest: nil, source: .discoveryFile)
        var p = ScanPolicy()
        XCTAssertEqual(p.decision(identifiers: ["com.a"], discovery: nil), .notDiscovered)
        XCTAssertEqual(p.decision(identifiers: ["com.a"], discovery: yes), .ask)
        XCTAssertEqual(p.decision(identifiers: ["com.a"], discovery: v2), .notParticipating)
        p.askUndiscovered = true
        XCTAssertEqual(p.decision(identifiers: ["com.a"], discovery: nil), .ask)
        XCTAssertEqual(p.decision(identifiers: ["com.a"], discovery: v2), .notParticipating)
        p.skip = ["Roland Plugin", "com.roland"]
        XCTAssertEqual(p.decision(identifiers: ["x", "com.roland"], discovery: nil), .skipListed)
        XCTAssertEqual(p.decision(identifiers: ["Roland Plugin"], discovery: yes), .skipListed)
        XCTAssertEqual(ScanPolicy.parseSkipList("# c\n\n com.a \nB\r\n#x"), ["com.a", "B"])
    }
}
