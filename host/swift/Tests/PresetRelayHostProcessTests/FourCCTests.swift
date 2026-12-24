// SPDX-License-Identifier: Apache-2.0
import PresetRelayHostAudioUnit
import XCTest

final class FourCCTests: XCTestCase {
    func testFourCC() {
        XCTAssertEqual(FourCC.value("aumu"), 0x61756D75)
        XCTAssertEqual(FourCC.string(0x61756D75), "aumu")
        XCTAssertEqual(FourCC.value("0x61756D75"), 0x61756D75)
        XCTAssertEqual(FourCC.string(0xA9010203), "0xA9010203")
        XCTAssertNil(FourCC.value("abc"))
        XCTAssertNotNil(FourCC.description(type: "aumu", sub: "Odn2", manufacturer: "WAWA"))
    }
}
