import XCTest
@testable import XIRI

final class ExpressGraphicsGeometryStippleTests: XCTestCase {
    private func send(_ graphics: ExpressGraphics, _ command: UInt32, _ words: [UInt32]) {
        for (index, word) in words.enumerated() {
            XCTAssertTrue(graphics.writeRegister(offset: 0x40000 + (index == 0 ? command * 4 : 0),
                                                 byteCount: 4, value: UInt64(word)))
        }
    }

    private func graphics() -> ExpressGraphics {
        let graphics = ExpressGraphics()
        XCTAssertTrue(graphics.writeRegister(offset: 0x6a078, byteCount: 4, value: 0))
        send(graphics, 0x1df, [1])
        send(graphics, 0x1e5, [10, 20, 64, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        send(graphics, 0x03b, [1, 0, 63, 0, 63, 0, 1].map { Float($0).bitPattern })
        send(graphics, 0x6913, [0x123456])
        send(graphics, 0x09e, [0])
        send(graphics, 0x6913, [0xffffff])
        return graphics
    }

    private func box(_ graphics: ExpressGraphics) {
        send(graphics, 0x053, [-1, -1, 1, 1].map { Float($0).bitPattern })
    }

    func testTourZeroMaskPreservesPixelsAndDisableRestoresFill() {
        let graphics = graphics()
        // Captured Showcase sequence: enable, 32 zero rows, then filled geometry.
        send(graphics, 0x01f, [1] + [UInt32](repeating: 0, count: 32))
        box(graphics)
        for y in 20..<84 {
            for x in 10..<74 { XCTAssertEqual(graphics.frameBuffer.pixelWord(x: x, y: y), 0x123456) }
        }
        send(graphics, 0x01e, [0])
        box(graphics)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 20, y: 30), 0xffffff)
    }

    func testMaskRepeatsInWindowCoordinatesAndHonorsWriteMaskAndScissor() {
        let graphics = graphics()
        var rows = [UInt32](repeating: 0, count: 32)
        rows[0] = 0x80000000
        rows[1] = 0x40000000
        send(graphics, 0x01f, [1] + rows)
        send(graphics, 0x005, [0xff])
        send(graphics, 0x03c, [0, 0, 32, 32])
        box(graphics)
        for (x, y) in [(10, 20), (42, 20), (10, 52), (42, 52), (11, 21)] {
            XCTAssertEqual(graphics.frameBuffer.pixelWord(x: x, y: y), 0x1234ff)
        }
        for (x, y) in [(11, 20), (10, 21), (43, 21), (11, 53)] {
            XCTAssertEqual(graphics.frameBuffer.pixelWord(x: x, y: y), 0x123456)
        }
    }

    func testSmoothTrianglesRespectMaskButClearAndLinesDoNot() {
        let graphics = graphics()
        send(graphics, 0x01f, [1] + [UInt32](repeating: 0, count: 32))
        send(graphics, 0x4f2, [0])
        for (color, x, y): (UInt32, Float, Float) in [(0xff, -1, -1), (0xff00, 1, -1), (0xff0000, 0, 1)] {
            send(graphics, 0x6913, [color])
            for value in [x, y] { send(graphics, 0x1263, [value.bitPattern]) }
        }
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 42, y: 40), 0x123456)
        send(graphics, 0x6913, [0xabcdef])
        send(graphics, 0x09e, [0])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 42, y: 40), 0xabcdef)
        send(graphics, 0x6913, [0xffffff])
        send(graphics, 0x052, [-0.5, -0.5, 0.5, 0.5].map { Float($0).bitPattern })
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 26, y: 36), 0xffffff)
    }

    func testContextSwitchRetainsMask() {
        let graphics = graphics()
        send(graphics, 0x01f, [1] + [UInt32](repeating: 0, count: 32))
        send(graphics, 0x1f0, [7, 0, 0])
        XCTAssertFalse(graphics.geometryCommandInterpreter.context.polygonStippleEnabled)
        send(graphics, 0x1f0, [0, 1, 0])
        XCTAssertTrue(graphics.geometryCommandInterpreter.context.polygonStippleEnabled)
        box(graphics)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 42, y: 40), 0x123456)
    }
}
