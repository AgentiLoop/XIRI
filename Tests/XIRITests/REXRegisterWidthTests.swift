import XCTest
@testable import XIRI

final class REXRegisterWidthTests: XCTestCase {
    // Reference: BSD-3-Clause MAME src/mame/sgi/light.h write handlers
    // and light.cpp map(). These verify modeled widths, not physical hardware.
    private let registers: [(UInt32, UInt32)] = [
        (0x2c, 0x0fff), (0x5c, 0xff), (0x68, 0x000f_ffff),
        (0x78, 0xffff), (0x7c, 0x03ff_03ff), (0x80, 0x03ff_03ff),
        (0x4790, 0x03ff_03ff), (0x4794, 0x03ff_03ff),
        (0x4798, 0x03ff_03ff), (0x479c, 0x03ff_03ff),
        (0x47a0, 0x03ff_03ff), (0x47a4, 0x03ff_03ff),
        (0x47a8, 0x7fff_ffff)
    ]

    private func write(_ graphics: LightEntryGraphics, _ register: UInt32, _ value: UInt32) {
        XCTAssertTrue(graphics.writeRegister(offset: 0x003f_0000 + register, byteCount: 4, value: UInt64(value)))
    }

    private func read(_ graphics: LightEntryGraphics, _ register: UInt32) -> UInt64? {
        graphics.readRegister(offset: 0x003f_0000 + register, byteCount: 4)
    }

    func testWidthsInBothWindowsWithWalkingBitsAndReplacementWrites() {
        let graphics = LightEntryGraphics()
        let values: [UInt32] = [.max, 0, 0xaaaa_aaaa, 0x5555_5555] + (0..<32).map { UInt32(1) << $0 }
        for (register, mask) in registers {
            for window: UInt32 in [0, 0x800] {
                for value in values {
                    write(graphics, register + window, .max)
                    write(graphics, register + window, value)
                    for readWindow: UInt32 in [0, 0x800] {
                        XCTAssertEqual(read(graphics, register + readWindow), UInt64(value & mask),
                                       "register \(String(register, radix: 16)), value \(String(value, radix: 16))")
                    }
                }
            }
        }
        // Command remains NOP; register probes must not draw or invalidate scanout.
        XCTAssertEqual(graphics.frameBufferGeneration, 0)
        XCTAssertTrue(graphics.frameBuffer.allSatisfy { $0 == 0 })
    }

    func testRegistersRemainIndependentAndAuxiliaryPlaneSelectSurvivesMask() {
        let graphics = LightEntryGraphics()
        for (index, entry) in registers.enumerated() {
            write(graphics, entry.0, UInt32(index + 1))
        }
        for (index, entry) in registers.enumerated() {
            XCTAssertEqual(read(graphics, entry.0 + 0x800), UInt64(index + 1))
        }
        // aux2 keeps bits 0-30: plane select 2 (overlay) survives, bit 31 does not.
        write(graphics, 0x4fa8, 0xc000_0000)
        XCTAssertEqual(read(graphics, 0x47a8), 0x4000_0000)
        write(graphics, 0x78, 0xff)
        write(graphics, 0x38, 3)
        write(graphics, 0x800, 0x3000_0001)
        XCTAssertEqual(graphics.overlayBuffer[0], 3)
        XCTAssertEqual(graphics.frameBuffer[0], 0)
        // With no plane set selected nothing is drawn.
        write(graphics, 0x47a8, 0x8000_0000)
        XCTAssertEqual(read(graphics, 0x4fa8), 0)
        write(graphics, 0x800, 0x3000_0001)
        XCTAssertEqual(graphics.frameBuffer[0], 0)
        write(graphics, 0x47a8, 0x2000_0000)
        write(graphics, 0x800, 0x3000_0001)
        XCTAssertEqual(graphics.frameBuffer[0], 3)
        XCTAssertEqual(graphics.overlayBuffer[0], 3)
    }
}
