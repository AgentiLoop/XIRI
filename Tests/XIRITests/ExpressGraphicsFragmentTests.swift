import XCTest
@testable import XIRI

final class ExpressGraphicsFragmentTests: XCTestCase {
    private func send(_ graphics: ExpressGraphics, _ command: UInt32, _ words: [UInt32]) {
        for (index, word) in words.enumerated() {
            XCTAssertTrue(graphics.writeRegister(offset: 0x40000 + (index == 0 ? command : 0x1df) * 4,
                                                 byteCount: 4, value: UInt64(word)))
        }
    }

    private func graphics() -> ExpressGraphics {
        let graphics = ExpressGraphics()
        XCTAssertTrue(graphics.writeRegister(offset: 0x6a078, byteCount: 4, value: 0))
        send(graphics, 0x1df, [1])
        send(graphics, 0x1e5, [10, 20, 64, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        return graphics
    }

    private func fragment(_ graphics: ExpressGraphics, x: Int, y: Int, color: [Float]) {
        let ports: [UInt32] = [0x402b, 0x41df, 0x41df, 0x1df, 0x1df, 0x1df, 0x1df]
        let words = [UInt32(truncatingIfNeeded: x + 6144), UInt32(truncatingIfNeeded: y + 6144), 0x35987840]
            + color.map { $0.bitPattern }
        for (index, word) in words.enumerated() {
            XCTAssertTrue(graphics.writeRegister(offset: 0x40000 + ports[index] * 4, byteCount: 4, value: UInt64(word)))
        }
    }

    func testCapturedFragmentUsesWindowRelativeBiasedCoordinatesAndFloatColor() {
        let graphics = graphics()
        fragment(graphics, x: 3, y: 4, color: [1, 0.15, 0.05, 1])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 13, y: 24), 0x0c26ff)
        XCTAssertEqual(graphics.geometryCommandInterpreter.completedCommandCounts[0x02b], 1)
        XCTAssertEqual(graphics.geometryCommandInterpreter.drawnPrimitiveCount, 1)
    }

    func testFragmentWaitsForLastWordAndDoesNotChangeCurrentColor() {
        let graphics = graphics()
        let generation = graphics.displayGeneration
        send(graphics, 0x402b, [6147, 6148, 0, Float(1).bitPattern, 0, 0])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 13, y: 24), 0)
        XCTAssertEqual(graphics.displayGeneration, generation)
        send(graphics, 0x1df, [Float(1).bitPattern])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 13, y: 24), 0xff)
        XCTAssertGreaterThan(graphics.displayGeneration, generation)
        XCTAssertEqual(graphics.geometryCommandInterpreter.context.green, 1)
    }

    func testFragmentHonorsScissorAndTwelveBitBufferMasks() {
        let graphics = graphics()
        send(graphics, 0x004, [2])
        send(graphics, 0x10b, [0xfff000, 0x000fff])
        send(graphics, 0x03c, [2, 3, 4, 5])
        fragment(graphics, x: 3, y: 4, color: [1, 0, 0, 1])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 13, y: 24), 0x00f000)
        send(graphics, 0x1e7, [1])
        fragment(graphics, x: 3, y: 4, color: [0, 1, 0, 1])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 13, y: 24), 0x00f0f0)
        fragment(graphics, x: 5, y: 4, color: [1, 1, 1, 1])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 15, y: 24), 0)
        fragment(graphics, x: -1, y: 4, color: [1, 1, 1, 1])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 9, y: 24), 0)
    }
}
