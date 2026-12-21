import XCTest
@testable import XIRI

final class REXYContinuationTests: XCTestCase {
    // MAME src/mame/sgi/light.h (BSD-3-Clause), ystarti_w/ystartf_w:
    // updating programmed/current Y leaves current X unchanged.
    func write(_ graphics: LightEntryGraphics, _ register: UInt32, _ value: UInt32) {
        _ = graphics.writeRegister(offset: 0x003f_0000 + register, byteCount: 4, value: UInt64(value))
    }

    func testPatternContinuationPreservesXAcrossYAliases() {
        for pattern: UInt32 in [0x400, 0x800] {
            for length: UInt32 in [0, 0x10] {
                for fixed in [false, true] {
                    for window: UInt32 in [0, 0x800] {
                        let graphics = LightEntryGraphics()
                        write(graphics, 0x0c, 10); write(graphics, 0x1c, 20)
                        write(graphics, 0x84, 100); write(graphics, 0x88, 60)
                        write(graphics, 0x38, 7)
                        write(graphics, 0, 0x3000_01a1 | pattern | length)
                        let port: UInt32 = pattern == 0x400 ? 0x860 : 0x864
                        write(graphics, port, 0x8000_0000)
                        let nextX = length == 0 ? 26 : 42
                        let generation = graphics.frameBufferGeneration
                        write(graphics, window + (fixed ? 0x20 : 0x1c), fixed ? (40 << 11) | 7 : 40)
                        XCTAssertEqual(graphics.patternColumnX, nextX)
                        XCTAssertEqual(graphics.patternRowY, 40)
                        XCTAssertEqual(graphics.frameBufferGeneration, generation)
                        write(graphics, port, 0x8000_0000)
                        XCTAssertEqual(graphics.pixel(nextX, 40), 7)
                        XCTAssertEqual(graphics.pixel(10, 40), 0)
                        XCTAssertEqual(graphics.frameBuffer.filter { $0 != 0 }.count, 2)
                    }
                }
            }
        }
    }

    func testHostWritesAndPipelinedReadsRetainXWhenYChanges() {
        for fixed in [false, true] {
            for descending in [false, true] {
                let graphics = LightEntryGraphics()
                let start = descending ? 30 : 10
                let next = descending ? 26 : 14
                let step = descending ? -1 : 1
                write(graphics, 0x0c, UInt32(start)); write(graphics, 0x1c, 20)
                write(graphics, 0x84, descending ? 0 : 100)
                write(graphics, 0, 0x3020_00a1)
                write(graphics, 0x870, 0x0102_0304)
                write(graphics, fixed ? 0x20 : 0x1c, fixed ? (40 << 11) | 7 : 40)
                write(graphics, 0x870, 0x0506_0708)
                for i in 0..<4 { XCTAssertEqual(graphics.pixel(next + i * step, 40), UInt8(i + 5)) }
                XCTAssertEqual(graphics.pixel(start, 40), 0)
                write(graphics, 0x0c, UInt32(start)); write(graphics, 0x1c, 20)
                write(graphics, 0, 0x3020_00a3)
                _ = graphics.readRegister(offset: 0x003f_0870, byteCount: 4)
                XCTAssertEqual(graphics.readRegister(offset: 0x003f_0070, byteCount: 4), 0x0102_0304)
                let generation = graphics.frameBufferGeneration
                write(graphics, fixed ? 0x20 : 0x1c, fixed ? 40 << 11 : 40)
                XCTAssertEqual(graphics.readRegister(offset: 0x003f_0870, byteCount: 4), 0x0102_0304)
                XCTAssertEqual(graphics.readRegister(offset: 0x003f_0070, byteCount: 4), 0x0506_0708)
                XCTAssertEqual(graphics.frameBufferGeneration, generation)
            }
        }
    }

    func testNonContinuingCommandStillRestartsXAfterYWrite() {
        for host in [false, true] {
            let graphics = LightEntryGraphics()
            write(graphics, 0x0c, 10); write(graphics, 0x1c, 20)
            write(graphics, 0x84, 100)
            write(graphics, 0x38, 7)
            let command: UInt32 = host ? 0x3020_0021 : 0x3000_0521
            let port: UInt32 = host ? 0x870 : 0x860
            let word: UInt32 = host ? 0x0707_0707 : 0x8000_0000
            write(graphics, 0, command | 0x80)
            write(graphics, port, word)
            write(graphics, 0x1c, 40)
            write(graphics, 0, command)
            write(graphics, port, word)
            XCTAssertEqual(graphics.pixel(10, 40), 7)
            XCTAssertEqual(graphics.pixel(host ? 14 : 26, 40), 0)
        }
    }
}
