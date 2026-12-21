import XCTest
@testable import XIRI

final class REXColorRegisterTests: XCTestCase {
    // Register reference: BSD-3-Clause MAME src/mame/sgi/light.h
    // colori_r/w and colorf_r/w; light.cpp maps 0x38...0x4c.
    // These test register storage, not RGB rasterization or scanout.
    func write(_ graphics: LightEntryGraphics, _ address: UInt32, _ value: UInt32) {
        XCTAssertTrue(graphics.writeRegister(offset: 0x003f_0000 + address, byteCount: 4, value: UInt64(value)))
    }

    func read(_ graphics: LightEntryGraphics, _ address: UInt32) -> UInt64? {
        graphics.readRegister(offset: 0x003f_0000 + address, byteCount: 4)
    }

    func testIntegerWritesMaskToEightBitsAndReplaceFractionInBothWindows() {
        let graphics = LightEntryGraphics()
        for window: UInt32 in [0, 0x800] {
            for address: UInt32 in [0x38, 0x40, 0x48] {
                for value: UInt32 in 0..<256 {
                    write(graphics, window + address + 4, 0x000f_ffff)
                    write(graphics, window + address, 0xffff_ff00 | value)
                    for readWindow: UInt32 in [0, 0x800] {
                        XCTAssertEqual(read(graphics, readWindow + address), UInt64(value))
                        XCTAssertEqual(read(graphics, readWindow + address + 4), UInt64(value << 11))
                    }
                }
            }
        }
        XCTAssertEqual(graphics.frameBufferGeneration, 0, "NOP must not draw through the go window")
    }

    func testFixedPointWritesPreserveFractionAndNinthIntegerBit() {
        let graphics = LightEntryGraphics()
        for window: UInt32 in [0, 0x800] {
            for address: UInt32 in [0x38, 0x40, 0x48] {
                for fraction: UInt32 in 0..<2048 {
                    let fixed: UInt32 = 0x000a_b800 | fraction
                    write(graphics, window + address + 4, 0xfff0_0000 | fixed)
                    for readWindow: UInt32 in [0, 0x800] {
                        XCTAssertEqual(read(graphics, readWindow + address), 0x157)
                        XCTAssertEqual(read(graphics, readWindow + address + 4), UInt64(fixed))
                    }
                }
            }
        }
    }

    func testColorComponentsRemainIndependentAndDoNotChangeIndexedDrawing() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x3c, 0x0001_2345)
        write(graphics, 0x44, 0x0006_789a)
        write(graphics, 0x4c, 0x000b_cdef)
        XCTAssertEqual(read(graphics, 0x3c), 0x12345)
        XCTAssertEqual(read(graphics, 0x44), 0x6789a)
        XCTAssertEqual(read(graphics, 0x4c), 0xbcdef)
        write(graphics, 0x38, 7)
        write(graphics, 0x40, 0x42)
        write(graphics, 0x48, 0x91)
        XCTAssertEqual(read(graphics, 0x38), 7)
        XCTAssertEqual(read(graphics, 0x40), 0x42)
        XCTAssertEqual(read(graphics, 0x48), 0x91)
        write(graphics, 0x0c, 0)
        write(graphics, 0x1c, 0)
        write(graphics, 0x84, 1)
        write(graphics, 0x800, 0x3000_0121)
        XCTAssertEqual(Array(graphics.frameBuffer.prefix(3)), [7, 7, 0])
    }
}
