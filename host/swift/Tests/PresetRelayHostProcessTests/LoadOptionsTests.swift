// SPDX-License-Identifier: Apache-2.0
import AVFoundation
import AudioToolbox
import PresetRelayHostAudioUnit
import XCTest

/// The per-component choice between in-process and out-of-process instantiation (HOSTING.md section 1).
final class LoadOptionsTests: XCTestCase {
    private let v3Flag = AudioComponentFlags.isV3AudioUnit.rawValue

    func testV3FlagIsOutOfProcess() {
        XCTAssertEqual(AudioUnitTransport.loadOptions(flags: v3Flag), .loadOutOfProcess)
        XCTAssertTrue(AudioUnitTransport.isExtension(flags: v3Flag))
    }

    func testV2ComponentIsInProcess() {
        XCTAssertEqual(AudioUnitTransport.loadOptions(flags: 0), .loadInProcess)
        XCTAssertFalse(AudioUnitTransport.isExtension(flags: 0))
    }

    func testOtherFlagsDoNotMakeAnExtension() {
        let other = AudioComponentFlags.sandboxSafe.rawValue
        XCTAssertEqual(AudioUnitTransport.loadOptions(flags: other), .loadInProcess)
    }
}
