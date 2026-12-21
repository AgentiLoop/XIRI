import XCTest
@testable import XIRI

final class REXPatternEndpointTests: XCTestCase {
    func write(_ graphics: LightEntryGraphics, _ register: UInt32, _ value: UInt32) {
        _ = graphics.writeRegister(offset: 0x003f_0000 + register, byteCount: 4, value: UInt64(value))
    }

    func testBlockPatternsConsumeWholeRowBeforeAdvancing() {
        for pattern: UInt32 in [0x400, 0x800] {
            for length: UInt32 in [0, 0x10] {
                for extra in [0, 3] {
                    for descending in [false, true] {
                        let graphics = LightEntryGraphics()
                        let count = length == 0 ? 16 : 32
                        let width = count * 2 + extra
                        let nextY = descending ? 19 : 21
                        write(graphics, 0x0c, 10); write(graphics, 0x1c, 20)
                        write(graphics, 0x84, UInt32(9 + width))
                        write(graphics, 0x88, UInt32(nextY))
                        write(graphics, 0x38, 7)
                        write(graphics, 0, 0x3000_01a9 | pattern | length)
                        let port: UInt32 = pattern == 0x400 ? 0x860 : 0x864
                        for word in 0..<((width + count - 1) / count) {
                            write(graphics, port, 0xffff_ffff)
                            let drawn = min((word + 1) * count, width)
                            XCTAssertEqual(Array(graphics.frameBuffer[(20 * 1024 + 10)..<(20 * 1024 + 10 + drawn)]),
                                [UInt8](repeating: 7, count: drawn))
                            XCTAssertEqual(graphics.pixel(10 + drawn, 20), 0)
                            XCTAssertEqual(graphics.pixel(10, nextY), 0)
                            XCTAssertEqual(graphics.patternColumnX, drawn == width ? 10 : 10 + drawn)
                            XCTAssertEqual(graphics.patternRowY, drawn == width ? nextY : 20)
                        }
                        write(graphics, port, 0x8000_0000)
                        XCTAssertEqual(graphics.pixel(10, nextY), 7)
                        XCTAssertEqual(graphics.pixel(11, nextY), 0)
                        XCTAssertEqual(graphics.frameBuffer.filter { $0 != 0 }.count, width + 1)
                    }
                }
            }
        }
    }

    func testOpaqueAndTransparentPartialWordsDoNotSpillIntoNextRow() {
        for pattern: UInt32 in [0x400, 0x800] {
            for opaque in [false, true] {
                for overlay in [false, true] {
                    let graphics = LightEntryGraphics()
                    if overlay { write(graphics, 0x47a8, 0x4000_0000) }
                    for x in 10...30 { graphics.plot(x, 20, 2) }
                    write(graphics, 0x0c, 10); write(graphics, 0x1c, 20)
                    write(graphics, 0x84, 28); write(graphics, 0x88, 21)
                    write(graphics, 0x38, 1); write(graphics, 0x5c, 3)
                    let opaqueFlag: UInt32 = !opaque ? 0 : (pattern == 0x400 ? 0x800000 : 0x400000)
                    write(graphics, 0, 0x3000_01a9 | pattern | opaqueFlag)
                    let port: UInt32 = pattern == 0x400 ? 0x860 : 0x864
                    write(graphics, port, 0x8000_0000)
                    XCTAssertEqual(graphics.patternColumnX, 26)
                    XCTAssertEqual(graphics.patternRowY, 20)
                    write(graphics, port, 0xa000_0000)
                    for x in 10...28 {
                        XCTAssertEqual(graphics.pixel(x, 20), [10, 26, 28].contains(x) ? 1 : (opaque ? 3 : 2))
                    }
                    XCTAssertEqual(graphics.pixel(29, 20), 2)
                    XCTAssertEqual(graphics.pixel(10, 21), 0)
                    XCTAssertEqual(graphics.patternColumnX, 10)
                    XCTAssertEqual(graphics.patternRowY, 21)
                    if overlay { XCTAssertTrue(graphics.frameBuffer.allSatisfy { $0 == 0 }) }
                    else { XCTAssertTrue(graphics.overlayBuffer.allSatisfy { $0 == 0 }) }
                }
            }
        }
    }
}
