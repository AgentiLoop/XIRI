import XCTest
@testable import XIRI

final class ExpressGraphicsStreamedGlyphTests: XCTestCase {
    func testLargeBlackGlyphRowsPaddingAndAdvance() {
        var geometry = ExpressGraphicsGeometryCommandInterpreter()
        var frame = ExpressGraphicsFrameBuffer()
        func send(_ command: UInt32, _ words: [UInt32]) {
            for (index, word) in words.enumerated() {
                let result = geometry.receive(fifoWordIndex: index == 0 ? command : 0x1df,
                                              value: word, frameBuffer: &frame)
                if case .rejected = result { XCTFail("Rejected glyph command") }
                if case .notAGeometryCommand = result { XCTFail("Unrecognized glyph command") }
            }
        }
        send(0x6913, [0xffffff])
        send(0x09e, [0])
        send(0x6913, [0])
        send(0x0d0, [100, 100, 0])
        for glyph in 0..<2 {
            send(0x06f, [0])
            for row in 0..<48 {
                send(0x070, [0x00210030, 0xfffd0001, 2])
                send(0x071, [UInt32(0x80000000) >> UInt32(row % 32), 0x80000000]
                     + [UInt32](repeating: 0xdeadbeef, count: 14))
                send(0x072, [0])
            }
            send(0x073, [0x00240000, 0x00210030])
            for row in 0..<48 {
                for column in 0..<36 {
                    let expected: UInt32 = column == row % 32 || column == 32 ? 0 : 0xffffff
                    XCTAssertEqual(frame.pixelWord(x: 103 + glyph * 36 + column, y: 99 + row), expected)
                }
            }
        }
        XCTAssertEqual(geometry.context.characterPosition?.x, 172)
        XCTAssertEqual(geometry.context.characterPosition?.y, 100)
        XCTAssertEqual(geometry.completedCommandCounts[0x071], 96)
    }

    func testStreamedGlyphHonorsScissorAndWriteMask() {
        var geometry = ExpressGraphicsGeometryCommandInterpreter()
        var frame = ExpressGraphicsFrameBuffer()
        func send(_ command: UInt32, _ words: [UInt32]) {
            for (index, word) in words.enumerated() {
                _ = geometry.receive(fifoWordIndex: index == 0 ? command : 0,
                                     value: word, frameBuffer: &frame)
            }
        }
        send(0x6913, [0x123456])
        send(0x09e, [0])
        send(0x1e5, [10, 20, 64, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        send(0x03c, [8, 0, 8, 63])
        send(0x005, [0xff])
        send(0x6913, [0])
        send(0x0d0, [10, 20, 0])
        send(0x06f, [0])
        send(0x070, [0x00150030, 0xffff0000, 1])
        send(0x071, [UInt32.max] + [UInt32](repeating: 0xdeadbeef, count: 15))
        send(0x072, [0])
        send(0x073, [0x00170000, 0x00150030])
        XCTAssertEqual(frame.pixelWord(x: 18, y: 20), 0x123400)
        XCTAssertEqual(frame.pixelWord(x: 19, y: 20), 0x123456)
        XCTAssertEqual(frame.pixelWord(x: 18, y: 21), 0x123456)
    }
}
