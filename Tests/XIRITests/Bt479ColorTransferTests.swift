import XCTest
@testable import XIRI

final class Bt479ColorTransferTests: XCTestCase {
    // Brooktree 1989 Product Databook, Bt479 pp. 5-213 and 5-222.
    // Test host transfers independently of the still-unverified SGI cursor wiring.
    func dac(_ graphics: LightEntryGraphics, _ function: UInt64, _ value: UInt64) {
        _ = graphics.writeRegister(offset: 0x003f_47ec, byteCount: 4, value: function)
        _ = graphics.writeRegister(offset: 0x003f_4fe8, byteCount: 4, value: value)
    }

    func readDAC(_ graphics: LightEntryGraphics, _ function: UInt64) -> UInt64? {
        _ = graphics.writeRegister(offset: 0x003f_47ec, byteCount: 4, value: function)
        return graphics.readRegister(offset: 0x003f_4fe8, byteCount: 4)
    }

    func testSixBitTransfersIgnoreUpperBitsInEveryPaletteBank() {
        let graphics = LightEntryGraphics()
        dac(graphics, 0, 0x83); dac(graphics, 6, 0)
        for bank in 0..<4 {
            dac(graphics, 0, 0x82); dac(graphics, 6, UInt64(bank << 4 | 15))
            dac(graphics, 0, 0)
            for value in 0..<256 {
                for _ in 0..<3 { dac(graphics, 1, UInt64(value)) }
                let level = UInt32((value & 63) << 2)
                XCTAssertEqual(graphics.palette[bank * 256 + value], level * 0x010101)
            }
            XCTAssertEqual(readDAC(graphics, 0), 0, "address wraps after 256 RGB triples")
            dac(graphics, 3, 0)
            for value in 0..<256 {
                for _ in 0..<3 { XCTAssertEqual(readDAC(graphics, 1), UInt64(value & 63)) }
            }
            XCTAssertEqual(readDAC(graphics, 3), 0)
        }
        graphics.plot(0, 0, 63)
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xfffcfcfc,
                       "six-bit full scale leaves the low two DAC bits zero")
    }

    func testTransferModeChangesPreserveStoredColorsAndEightBitPrecision() {
        let graphics = LightEntryGraphics()
        dac(graphics, 0, 0x83); dac(graphics, 6, 2)
        dac(graphics, 0, 9)
        for component: UInt64 in [0xff, 0x81, 0x57] { dac(graphics, 1, component) }
        let stored = graphics.palette
        let generation = graphics.frameBufferGeneration
        dac(graphics, 0, 0x83); dac(graphics, 6, 0)
        XCTAssertGreaterThan(graphics.frameBufferGeneration, generation)
        dac(graphics, 3, 9)
        for expected: UInt64 in [63, 32, 21] { XCTAssertEqual(readDAC(graphics, 1), expected) }
        dac(graphics, 0, 0x83); dac(graphics, 6, 2)
        dac(graphics, 3, 9)
        for expected: UInt64 in [0xff, 0x81, 0x57] { XCTAssertEqual(readDAC(graphics, 1), expected) }
        XCTAssertEqual(graphics.palette, stored)
        dac(graphics, 0, 0x83); dac(graphics, 6, 0)
        dac(graphics, 0, 9)
        for component: UInt64 in [0xff, 0x80, 0x55] { dac(graphics, 1, component) }
        XCTAssertEqual(graphics.palette[9], 0xfc0054)
        dac(graphics, 0, 0x83); dac(graphics, 6, 2)
        dac(graphics, 3, 9)
        for expected: UInt64 in [0xfc, 0, 0x54] { XCTAssertEqual(readDAC(graphics, 1), expected) }
    }

    func testSixBitOverlayTransfersWrapAndCommitOnlyCompleteTriples() {
        let graphics = LightEntryGraphics()
        let palette = graphics.palette
        dac(graphics, 0, 0x83); dac(graphics, 6, 0)
        dac(graphics, 4, 0xff)
        let generation = graphics.frameBufferGeneration
        dac(graphics, 5, 0xff); dac(graphics, 5, 0x80)
        XCTAssertEqual(graphics.overlayPalette[15], 0)
        XCTAssertEqual(graphics.frameBufferGeneration, generation)
        dac(graphics, 5, 0x55)
        XCTAssertEqual(graphics.overlayPalette[15], 0xfc0054)
        XCTAssertGreaterThan(graphics.frameBufferGeneration, generation)
        for component: UInt64 in [0xc1, 0xe0, 0xff] { dac(graphics, 5, component) }
        XCTAssertEqual(graphics.overlayPalette[0], 0x0480fc)
        XCTAssertEqual(graphics.palette, palette)
        dac(graphics, 7, 0xff)
        for expected: UInt64 in [63, 0, 21, 1, 32, 63] { XCTAssertEqual(readDAC(graphics, 5), expected) }
        dac(graphics, 0, 0x83); dac(graphics, 6, 2)
        dac(graphics, 7, 0xff)
        for expected: UInt64 in [252, 0, 84, 4, 128, 252] { XCTAssertEqual(readDAC(graphics, 5), expected) }
    }
}
