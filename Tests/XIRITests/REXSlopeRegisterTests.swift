import XCTest
@testable import XIRI

final class REXSlopeRegisterTests: XCTestCase {
    // Reference-model encodings: BSD-3-Clause MAME src/mame/sgi/light.cpp,
    // minorslope_w and slopecolor_w. Not a hardware or shading test.
    private func write(_ graphics: LightEntryGraphics, _ register: UInt32, _ value: UInt32) {
        XCTAssertTrue(graphics.writeRegister(offset: 0x003f_0000 + register, byteCount: 4, value: UInt64(value)))
    }

    private func read(_ graphics: LightEntryGraphics, _ register: UInt32) -> UInt64? {
        graphics.readRegister(offset: 0x003f_0000 + register, byteCount: 4)
    }

    func testSignedSlopeBoundariesAndWindowAliases() {
        let graphics = LightEntryGraphics()
        let minor: [(UInt32, UInt32)] = [
            (0, 0), (1, 1), (0xffff, 0xffff), (0x10000, 0x10000),
            (0x1ffff, 0x1ffff), (0x20000, 0), (0x7fffffff, 0x1ffff),
            (0x80000000, 0), (0x80000001, 0x1ffff), (0x8000ffff, 0x10001),
            (0x80010000, 0), (0xffffffff, 0x10001)
        ]
        let color: [(UInt32, UInt32)] = [
            (0, 0), (1, 1), (0x7ffff, 0x7ffff), (0x80000, 0x180000),
            (0xfffff, 0x1fffff), (0x100000, 0x100000), (0x200000, 0),
            (0x7fffffff, 0x1fffff), (0x80000000, 0), (0x80000001, 0x1fffff),
            (0x8007ffff, 0x180001), (0x80080000, 0x180000),
            (0x800fffff, 0x100001), (0x80100000, 0), (0xffffffff, 0x100001)
        ]
        for register: UInt32 in [0x30, 0x50, 0x54, 0x58] {
            for window: UInt32 in [0, 0x800] {
                for (input, expected) in register == 0x30 ? minor : color {
                    write(graphics, register + window, .max)
                    write(graphics, register + window, input)
                    XCTAssertEqual(read(graphics, register), UInt64(expected))
                    XCTAssertEqual(read(graphics, register + 0x800), UInt64(expected))
                }
            }
        }
        XCTAssertEqual(graphics.frameBufferGeneration, 0)
        XCTAssertTrue(graphics.frameBuffer.allSatisfy { $0 == 0 })
    }

    func testWalkingBitsAndIndependentSlopeStorage() {
        let graphics = LightEntryGraphics()
        let registers: [UInt32] = [0x30, 0x50, 0x54, 0x58]
        for (index, register) in registers.enumerated() {
            write(graphics, register, UInt32(index + 1))
        }
        write(graphics, 0x38, 0x12)
        write(graphics, 0x40, 0x34)
        write(graphics, 0x48, 0x56)
        for (index, register) in registers.enumerated() {
            for bit in 0..<32 {
                let input = UInt32(1) << bit
                let positive: UInt32 = register == 0x30
                    ? (bit < 17 ? input : 0)
                    : (bit == 19 ? 0x180000 : (bit < 21 ? input : 0))
                for window: UInt32 in [0, 0x800] {
                    write(graphics, register + window, input)
                    XCTAssertEqual(read(graphics, register), UInt64(positive))
                    // Arithmetic oracle in a wider signed type, then encode
                    // the modeled low bits rather than duplicating UInt32 wrap.
                    let magnitude = Int64(input & (register == 0x30 ? 0xffff : 0xfffff))
                    var negative = UInt32(truncatingIfNeeded: -magnitude) & (register == 0x30 ? 0x1ffff : 0x1fffff)
                    if register != 0x30 && negative & 0x80000 != 0 { negative |= 0x100000 }
                    write(graphics, register + window, input | 0x80000000)
                    XCTAssertEqual(read(graphics, register + 0x800), UInt64(negative))
                    for (otherIndex, other) in registers.enumerated() where other != register {
                        XCTAssertEqual(read(graphics, other), UInt64(otherIndex + 1))
                    }
                }
            }
            write(graphics, register, UInt32(index + 1))
        }
        XCTAssertEqual(read(graphics, 0x38), 0x12)
        XCTAssertEqual(read(graphics, 0x40), 0x34)
        XCTAssertEqual(read(graphics, 0x48), 0x56)
        XCTAssertEqual(graphics.frameBufferGeneration, 0)
    }
}
