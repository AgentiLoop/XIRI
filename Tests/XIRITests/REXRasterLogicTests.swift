import XCTest
@testable import XIRI

final class REXRasterLogicTests: XCTestCase {
    // Model tests, not hardware verification: lightreg.h confirms SRC=3;
    // other LG1 encodings are assumed from NetBSD newportreg.h's REX3 table.
    func write(_ graphics: LightEntryGraphics, _ register: UInt32, _ value: UInt32) {
        XCTAssertTrue(graphics.writeRegister(offset: 0x003f_0000 + register, byteCount: 4, value: UInt64(value)))
    }

    func read(_ graphics: LightEntryGraphics, _ register: UInt32) -> UInt64? {
        graphics.readRegister(offset: 0x003f_0000 + register, byteCount: 4)
    }

    // Evaluate each bit independently, rather than duplicate the production switch.
    func expected(_ operation: UInt32, _ source: UInt8, _ destination: UInt8) -> UInt8 {
        var result: UInt8 = 0
        for bit in 0..<8 {
            let input = Int((source >> bit) & 1) * 2 + Int((destination >> bit) & 1)
            if operation & (1 << (3 - input)) != 0 { result |= 1 << bit }
        }
        return result
    }

    func testAllOperationsAcrossDrawingPathsAndPlanes() {
        for overlay in [false, true] {
            let graphics = LightEntryGraphics()
            write(graphics, 0x47a8, overlay ? 0x4000_0000 : 0x2000_0000)
            let mask: UInt8 = overlay ? 3 : 255
            for operation: UInt32 in 0..<16 {
                // Together these exercise all four bit-input combinations, including
                // all combinations in the low two bits of the overlay plane.
                for (source, destination): (UInt8, UInt8) in [(0, 0), (255, 0), (0, 255), (255, 255), (0xc3, 0x5a)] {
                    for path in 0..<7 {
                        write(graphics, 0x0c, 10); write(graphics, 0x84, 13)
                        write(graphics, 0x1c, 20); write(graphics, 0x88, 20)
                        write(graphics, 0x38, UInt32(source))
                        write(graphics, 0x5c, UInt32(~source))
                        for x in 9...14 { graphics.plot(x, 20, destination) }
                        for x in 30...33 { graphics.plot(x, 20, source) }
                        let generation = graphics.frameBufferGeneration
                        let logic = operation << 28
                        switch path {
                        case 0:
                            write(graphics, 0x00, logic | 0x329)
                        case 1:
                            write(graphics, 0x00, logic | 0x80000 | 0x329)
                        case 2:
                            write(graphics, 0x00, logic | 0x200021)
                        default:
                            let zPattern = path < 5
                            let opaque = path == 4 || path == 6
                            write(graphics, 0x00, logic | 0x121 | (zPattern ? 0x400 : 0x800)
                                | (opaque ? (zPattern ? 0x800000 : 0x400000) : 0))
                        }
                        XCTAssertEqual(graphics.pixel(10, 20), destination & mask, "set window must not draw")
                        XCTAssertEqual(graphics.frameBufferGeneration, generation)
                        switch path {
                        case 0: _ = read(graphics, 0x800)
                        case 1: write(graphics, 0x834, 20 << 16)
                        case 2: write(graphics, 0x870, UInt32(source) * 0x0101_0101)
                        default: write(graphics, path < 5 ? 0x860 : 0x864, 0xa000_0000)
                        }
                        for x in 10...13 {
                            let background = path >= 3 && (x - 10) % 2 != 0
                            let transparent = background && (path == 3 || path == 5)
                            let input = background ? ~source : source
                            let result = transparent ? destination & mask : expected(operation, input, destination) & mask
                            XCTAssertEqual(graphics.pixel(x, 20), result,
                                "operation=\(operation) path=\(path) overlay=\(overlay) x=\(x)")
                            let index = 20 * 1024 + x
                            XCTAssertEqual(overlay ? graphics.frameBuffer[index] : graphics.overlayBuffer[index], 0,
                                "inactive plane must remain untouched")
                        }
                        XCTAssertEqual(graphics.pixel(9, 20), destination & mask)
                        XCTAssertEqual(graphics.pixel(14, 20), destination & mask)
                        XCTAssertEqual(graphics.pixel(30, 20), source & mask)
                        XCTAssertEqual(graphics.frameBufferGeneration, generation + 1)
                    }
                }
            }
        }
    }

    func testHostReadsIgnoreEveryLogicOperationAndRetainPipeline() {
        for overlay in [false, true] {
            let graphics = LightEntryGraphics()
            write(graphics, 0x47a8, overlay ? 0x4000_0000 : 0x2000_0000)
            let pixels: [UInt8] = [0xc0, 0x95, 0x6a, 0x3f]
            for x in 0..<4 { graphics.plot(x, 0, pixels[x]) }
            let expectedWord: UInt64 = overlay ? 0x0001_0203 : 0xc095_6a3f
            let frame = graphics.frameBuffer, auxiliary = graphics.overlayBuffer
            let generation = graphics.frameBufferGeneration
            for operation: UInt32 in 0..<16 {
                write(graphics, 0x0c, 0); write(graphics, 0x84, 3)
                write(graphics, 0x70, 0xdead_beef)
                write(graphics, 0x00, operation << 28 | 0x200023)
                XCTAssertEqual(read(graphics, 0x870), 0xdead_beef)
                XCTAssertEqual(read(graphics, 0x70), expectedWord)
                XCTAssertEqual(read(graphics, 0x870), expectedWord)
                XCTAssertEqual(graphics.frameBufferGeneration, generation)
            }
            XCTAssertEqual(graphics.frameBuffer, frame)
            XCTAssertEqual(graphics.overlayBuffer, auxiliary)
        }
    }
}
