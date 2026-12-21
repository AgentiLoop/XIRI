import XCTest
@testable import XIRI

final class REXPatternRestartTests: XCTestCase {
    // NetBSD lightreg.h names XYCONTINUE (0x80); light.c uses it for glyph rows.
    // Restart at programmed coordinates is the emulator model, corroborated by
    // BSD-3-Clause MAME light.cpp's start/current selection, not hardware-tested.
    func write(_ graphics: LightEntryGraphics, _ register: UInt32, _ value: UInt32) {
        _ = graphics.writeRegister(offset: 0x003f_0000 + register, byteCount: 4, value: UInt64(value))
    }

    func testNonContinuingPatternsRestartForBothLengthsAndPatternSources() {
        for patternFlag: UInt32 in [0x400, 0x800] {
            for block: UInt32 in [0, 8] {
                for length: UInt32 in [0, 0x10] {
                    let graphics = LightEntryGraphics()
                    let port: UInt32 = patternFlag == 0x400 ? 0x860 : 0x864
                    write(graphics, 0x0c, 10); write(graphics, 0x1c, 20)
                    write(graphics, 0x84, block == 0 ? 73 : 25); write(graphics, 0x88, 25)
                    write(graphics, 0x38, 7)
                    write(graphics, 0, 0x3000_0121 | patternFlag | block | length)
                    write(graphics, port, 0x8000_0000)
                    write(graphics, 0x38, 4)
                    write(graphics, port, 0x8000_0000)
                    XCTAssertEqual(graphics.frameBuffer[20 * 1024 + 10], 4)
                    XCTAssertEqual(graphics.frameBuffer.filter { $0 != 0 }.count, 1)
                    XCTAssertEqual(graphics.patternColumnX, block == 0 ? 10 + (length == 0 ? 16 : 32) : 10)
                    XCTAssertEqual(graphics.patternRowY, block == 0 ? 20 : 21)
                }
            }
        }
    }

    func testContinueRestartAndContinueAgainWithSetWindowNotDrawing() {
        for patternFlag: UInt32 in [0x400, 0x800] {
            for block: UInt32 in [0, 8] {
                let graphics = LightEntryGraphics()
                let port: UInt32 = patternFlag == 0x400 ? 0x860 : 0x864
                let command = 0x3000_0121 | patternFlag | block
                write(graphics, 0x0c, 10); write(graphics, 0x1c, 20)
                write(graphics, 0x84, block == 0 ? 73 : 25); write(graphics, 0x88, 25)
                write(graphics, 0x38, 7)
                write(graphics, 0, command | 0x80)
                write(graphics, port, 0x8000_0000)
                write(graphics, port, 0x8000_0000)
                let next = block == 0 ? 20 * 1024 + 26 : 21 * 1024 + 10
                XCTAssertEqual(graphics.frameBuffer[20 * 1024 + 10], 7)
                XCTAssertEqual(graphics.frameBuffer[next], 7)
                let generation = graphics.frameBufferGeneration
                let x = graphics.patternColumnX, y = graphics.patternRowY
                write(graphics, 0, command)
                write(graphics, port - 0x800, 0xffff_ffff)
                XCTAssertEqual(graphics.frameBufferGeneration, generation)
                XCTAssertEqual(graphics.patternColumnX, x)
                XCTAssertEqual(graphics.patternRowY, y)
                write(graphics, 0x38, 4)
                write(graphics, port, 0x8000_0000)
                XCTAssertEqual(graphics.frameBuffer[20 * 1024 + 10], 4)
                XCTAssertEqual(graphics.frameBuffer[next], 7)
                write(graphics, 0, command | 0x80)
                write(graphics, 0x38, 5)
                write(graphics, port, 0x8000_0000)
                XCTAssertEqual(graphics.frameBuffer[next], 5)
                XCTAssertEqual(graphics.frameBuffer.filter { $0 != 0 }.count, 2)
            }
        }
    }

    func testRestartUsesProgrammedCoordinateAliasesRatherThanStaleIteration() {
        for (xRegister, yRegister, shift): (UInt32, UInt32, UInt32) in [(0x0c, 0x1c, 0), (0x10, 0x20, 11), (0x14, 0x24, 15)] {
            let graphics = LightEntryGraphics()
            write(graphics, 0x84, 100); write(graphics, 0x88, 50)
            write(graphics, 0x38, 7)
            write(graphics, 0, 0x3000_05a9)
            write(graphics, 0x860, 0x8000_0000)
            write(graphics, xRegister, (30 << shift) | (shift == 0 ? 0 : 5))
            write(graphics, yRegister, (40 << shift) | (shift == 0 ? 0 : 7))
            write(graphics, 0, 0x3000_0529)
            write(graphics, 0x860, 0x8000_0000)
            XCTAssertEqual(graphics.frameBuffer[40 * 1024 + 30], 7)
            XCTAssertEqual(graphics.frameBuffer.filter { $0 != 0 }.count, 2)
            XCTAssertEqual(graphics.xStart, 30)
            XCTAssertEqual(graphics.yStart, 40)
            XCTAssertEqual(graphics.patternColumnX, 46)
            XCTAssertEqual(graphics.patternRowY, 40)
        }
    }
}
