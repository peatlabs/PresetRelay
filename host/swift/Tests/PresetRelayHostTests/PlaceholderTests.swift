// SPDX-License-Identifier: Apache-2.0
import XCTest

@testable import PresetRelayHost

/// The cases of `host/tools/placeholders.py --test` and the rules in host/guide/HOSTING.md ("Placeholder preset lists").
final class PlaceholderTests: XCTestCase {
    func testPythonSelftestCases() {
        let cases: [([String], Bool)] = [
            (["Untitled"], true),
            (Array(repeating: "Untitled", count: 128), true),
            ((0..<128).map { "Prog \($0)" }, true),
            ((1...128).map { "Program " + String(format: "%03d", $0) }, true),
            ((1...128).map { "ProgramChange\($0)" }, true),
            ((0..<10).map { "Set List Slot \($0)" }, true),
            (Array(repeating: "<disabled>", count: 20), true),
            ((0..<16).map { "MIDI Channel 0 Program \($0)" }, true),
            ((0..<20).map { "ProgramChan... \($0)" }, true),
            (["INIT", "Warm Pad", "Sub Rumble", "Glass Bell", "Dirty Bass", "Soft Keys"], false),
            (
                [
                    "Preset 1", "Warm Pad", "Sub Rumble", "Glass Bell", "Dirty Bass", "Soft Keys", "Choir Aahs",
                    "Brass Hit",
                    "Pluck", "Strings",
                ], false
            ),
            (["Piano", "Piano"], true),
            ([], true),
        ]
        for (i, c) in cases.enumerated() { XCTAssertEqual(PlaceholderFilter.isPlaceholderList(c.0), c.1, "case \(i)") }
    }

    func testGenericNames() {
        for name in [
            "", "   ", "123", "Untitled", "  DEFAULT ", "Init", "Initial", "Empty", "None", "No Preset", "New",
            "New Patch", "New Program", "New Performance", "Basic", "Program", "Preset", "Patch", "<disabled>",
            "<empty>", "<>", "Prog 12", "Program 001", "Preset 1", "Patch-7", "slot_3", "User #4", "Bank 2",
            "Set List Slot 0", "ProgramChange1", "Program Change 5", "MIDI Program 9", "program\t 12",
            "Midi Channel 3 Program 4", "Program Change MIDI Channel 1 Program 2", "ProgramChan", "programchannel 1",
        ] {
            XCTAssertTrue(PlaceholderFilter.isGeneric(name), name)
        }
        for name in [
            "Warm Pad", "Preset Bass", "Init Bass", "Prog Rock", "User Bass 1", "<a>b", "Program 1a", "Bank", "Piano 2",
        ] {
            XCTAssertFalse(PlaceholderFilter.isGeneric(name), name)
        }
    }

    func testWhitespaceCollapseAndSeparatorRule() {
        XCTAssertTrue(PlaceholderFilter.isGeneric("Set   List \n Slot   12"))
        XCTAssertTrue(PlaceholderFilter.isGeneric("No\u{00A0}Preset"))
        XCTAssertTrue(PlaceholderFilter.isGeneric("Program - 12"))
        XCTAssertTrue(PlaceholderFilter.isGeneric("Program#12"))
        XCTAssertTrue(PlaceholderFilter.isGeneric("Program _ 12"))
        XCTAssertFalse(PlaceholderFilter.isGeneric("Program -- 12"))
        XCTAssertFalse(PlaceholderFilter.isGeneric("Program-_12"))
    }

    func testListThresholds() {
        let real = (0..<10).map { "Real Preset \($0)" }
        XCTAssertFalse(PlaceholderFilter.isPlaceholderList(real))
        // 9 of 10 generic is exactly 90%
        XCTAssertTrue(PlaceholderFilter.isPlaceholderList(Array(repeating: "Init", count: 9) + ["Real"]))
        XCTAssertFalse(PlaceholderFilter.isPlaceholderList(Array(repeating: "Init", count: 8) + ["Real", "Other"]))
        // only the first 32 names count
        XCTAssertTrue(PlaceholderFilter.isPlaceholderList(Array(repeating: "Untitled", count: 32) + real))
        XCTAssertFalse(PlaceholderFilter.isPlaceholderList(real + Array(repeating: "Untitled", count: 200)))
        // same string, case-insensitively
        XCTAssertTrue(PlaceholderFilter.isPlaceholderList(Array(repeating: "Warm Pad", count: 9) + ["warm pad"]))
        XCTAssertTrue(PlaceholderFilter.isPlaceholderList(["Warm Pad", "WARM PAD "]))
        XCTAssertFalse(PlaceholderFilter.isPlaceholderList(["Warm Pad", "Cold Pad"]))
        XCTAssertTrue(PlaceholderFilter.isPlaceholderList(["Only One"]))
    }
}
