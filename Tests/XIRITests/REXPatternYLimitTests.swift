import XCTest
@testable import XIRI

final class REXPatternYLimitTests: XCTestCase {
    func write(_ graphics: LightEntryGraphics, _ register: UInt32, _ value: UInt32) {
        _ = graphics.writeRegister(offset: 0x003f_0000 + register, byteCount: 4, value: UInt64(value))
    }

    // Extra words after completion are modeled as no-ops, not hardware-verified.
    func testStopOnYIncludesLastRowAndRejectsExtraPatternWords() {
        for pattern: UInt32 in [0x400, 0x800] {
            for length: UInt32 in [0, 0x10] {
                for lastY in [19, 20, 21] {
                    for overlay in [false, true] {
                        for opaque in [false, true] {
                            let graphics = LightEntryGraphics()
                            let count = length == 0 ? 16 : 32
                            let width = count + 3
                            let step = lastY < 20 ? -1 : 1
                            let outsideY = lastY + step
                            let port: UInt32 = pattern == 0x400 ? 0x860 : 0x864
                            let opaqueFlag: UInt32 = !opaque ? 0 : (pattern == 0x400 ? 0x800000 : 0x400000)
                            let command: UInt32 = 0x3000_03a9 | pattern | length | opaqueFlag
                            if overlay { write(graphics, 0x47a8, 0x4000_0000) }
                            for y in 18...22 {
                                for x in 9...(10 + width) { graphics.plot(x, y, 2) }
                            }
                            write(graphics, 0x0c, 10); write(graphics, 0x84, UInt32(9 + width))
                            write(graphics, 0x1c, 20); write(graphics, 0x88, UInt32(lastY))
                            write(graphics, 0x38, 1); write(graphics, 0x5c, 3)
                            write(graphics, 0, command)
                            for row in 0...abs(lastY - 20) {
                                let y = 20 + row * step
                                write(graphics, port, 0x8000_0000)
                                XCTAssertEqual(graphics.patternRowY, y)
                                XCTAssertEqual(graphics.patternColumnX, 10 + count)
                                write(graphics, port, 0xa000_0000)
                                for x in 10..<(10 + width) {
                                    let foreground = [10, 10 + count, 12 + count].contains(x)
                                    XCTAssertEqual(graphics.pixel(x, y), foreground ? 1 : (opaque ? 3 : 2))
                                }
                                XCTAssertEqual(graphics.pixel(9, y), 2)
                                XCTAssertEqual(graphics.pixel(10 + width, y), 2)
                            }
                            let completedFrame = graphics.frameBuffer
                            let completedOverlay = graphics.overlayBuffer
                            for _ in 0..<4 { write(graphics, port, 0xffff_ffff) }
                            XCTAssertEqual(graphics.frameBuffer, completedFrame)
                            XCTAssertEqual(graphics.overlayBuffer, completedOverlay)
                            XCTAssertEqual(graphics.patternRowY, outsideY)
                            XCTAssertEqual(graphics.patternColumnX, 10)
                            if overlay { XCTAssertTrue(graphics.frameBuffer.allSatisfy { $0 == 0 }) }
                            else { XCTAssertTrue(graphics.overlayBuffer.allSatisfy { $0 == 0 }) }

                            // Clearing CONTINUE restarts at the programmed origin.
                            write(graphics, 0x38, 3)
                            write(graphics, 0, command & ~0x80)
                            XCTAssertEqual(graphics.pixel(10, 20), 1)
                            write(graphics, port, 0x8000_0000)
                            XCTAssertEqual(graphics.pixel(10, 20), 3)
                            XCTAssertEqual(graphics.patternRowY, 20)
                            XCTAssertEqual(graphics.patternColumnX, 10 + count)
                        }
                    }
                }
            }
        }
    }

    func testClearingStopOnYResumesBeyondEndpoint() {
        for pattern: UInt32 in [0x400, 0x800] {
            for lastY in [19, 20, 21] {
                let graphics = LightEntryGraphics()
                let step = lastY < 20 ? -1 : 1
                let port: UInt32 = pattern == 0x400 ? 0x860 : 0x864
                let command: UInt32 = 0x3000_03a9 | pattern
                write(graphics, 0x0c, 10); write(graphics, 0x84, 10)
                write(graphics, 0x1c, 20); write(graphics, 0x88, UInt32(lastY))
                write(graphics, 0x38, 7); write(graphics, 0, command)
                for _ in 0...(abs(lastY - 20) + 1) { write(graphics, port, 0x8000_0000) }
                XCTAssertEqual(graphics.pixel(10, lastY), 7)
                XCTAssertEqual(graphics.pixel(10, lastY + step), 0)
                write(graphics, 0, command & ~0x200)
                XCTAssertEqual(graphics.pixel(10, lastY + step), 0)
                write(graphics, port, 0x8000_0000)
                write(graphics, port, 0x8000_0000)
                XCTAssertEqual(graphics.pixel(10, lastY + step), 7)
                XCTAssertEqual(graphics.pixel(10, lastY + 2 * step), 7)
            }
        }
    }
}
