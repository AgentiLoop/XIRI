import XCTest
@testable import XIRI

final class ExpressGraphicsGeometryDMATests: XCTestCase {
    private func startedGraphics() -> ExpressGraphics {
        let graphics = ExpressGraphics()
        XCTAssertTrue(graphics.writeRegister(offset: 0x6a078, byteCount: 4, value: 0))
        XCTAssertTrue(graphics.writeRegister(offset: 0x4077c, byteCount: 4, value: 1))
        clearFinish(graphics)
        return graphics
    }

    private func clearFinish(_ graphics: ExpressGraphics) {
        XCTAssertTrue(graphics.writeRegister(offset: 0x6a04c, byteCount: 4, value: 0))
    }

    private func send(_ graphics: ExpressGraphics, _ command: UInt32, _ words: [UInt32]) {
        for (index, word) in words.enumerated() {
            XCTAssertTrue(graphics.writeRegister(offset: index == 0 ? 0x40000 + command * 4 : 0x40000,
                                                 byteCount: 4, value: UInt64(word)))
        }
    }

    private func finish(_ graphics: ExpressGraphics) -> UInt64 {
        (graphics.readRegister(offset: 0x6a040, byteCount: 4) ?? 0) & 2
    }

    func testCapturedSystemTourTransferFinishesOnlyAfter31550Words() {
        let graphics = startedGraphics()
        // IRIX 5.3 capture: F0b5, six F000 arguments, then 1262 * 25 DMA words.
        send(graphics, 0x0bb, [0, 0x3f800000, 0x3f800000])
        send(graphics, 0x0b5, [0, 0, 0x4ee, 0x19, 0x4ee, 0, 0])
        XCTAssertEqual(finish(graphics), 0)
        for index in 0..<(1262 * 25) {
            XCTAssertTrue(graphics.writeRegister(offset: 0x6a068, byteCount: 4, value: 0x123456))
            XCTAssertEqual(finish(graphics), index == 1262 * 25 - 1 ? 2 : 0)
        }
        XCTAssertFalse(graphics.writeRegister(offset: 0x6a068, byteCount: 4, value: 0))
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 1261, y: 24), 0x123456)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 1261, y: 0), 0x123456)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 1262, y: 0), 0)
    }

    func testRowsAreTopFirstWindowRelativeWithPaddingAndScissor() {
        let graphics = startedGraphics()
        send(graphics, 0x1e5, [10, 20, 8, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        send(graphics, 0x03c, [2, 0, 7, 7])
        send(graphics, 0x0b5, [1, 2, 2, 2, 3, 0, 0])
        for word: UInt64 in [0xff, 0xff00, 0xffffff, 0xff0000, 0x123456, 0xffffff] {
            XCTAssertTrue(graphics.writeRegister(offset: 0x6a068, byteCount: 4, value: word))
        }
        XCTAssertEqual(finish(graphics), 2)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 11, y: 23), 0)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 12, y: 23), 0xff00)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 12, y: 22), 0x123456)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 13, y: 23), 0)
        clearFinish(graphics)
        send(graphics, 0x0b5, [2, 2, 1, 1, 1, 0, 0])
        XCTAssertEqual(finish(graphics), 0)
        XCTAssertTrue(graphics.writeRegister(offset: 0x6a068, byteCount: 4, value: 0xabcdef))
        XCTAssertEqual(finish(graphics), 2)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 12, y: 22), 0xabcdef)
    }

    func testInvalidHeaderDoesNotAcceptDMAOrRaiseFinish() {
        for header: [UInt32] in [[0, 0, 2, 1, 1, 0, 0], [0, 0, 1, 1, 1, 1, 0],
                                 [0, 0, 1, 0, 1, 0, 0], [0, 0, 1281, 1, 1281, 0, 0]] {
            let graphics = startedGraphics()
            for (index, word) in header.enumerated() {
                let accepted = graphics.writeRegister(offset: index == 0 ? 0x402d4 : 0x40000,
                                                       byteCount: 4, value: UInt64(word))
                XCTAssertEqual(accepted, index != 6)
            }
            XCTAssertFalse(graphics.writeRegister(offset: 0x6a068, byteCount: 4, value: 0))
            XCTAssertEqual(finish(graphics), 0)
        }
    }
}
