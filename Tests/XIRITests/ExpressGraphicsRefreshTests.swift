import XCTest
@testable import XIRI

final class ExpressGraphicsRefreshTests: XCTestCase {
    func testStateOnlyCommandsDoNotRequestAnotherHostFrame() {
        let graphics = ExpressGraphics()
        XCTAssertTrue(graphics.writeRegister(offset: 0x6a078, byteCount: 4, value: 0))
        XCTAssertTrue(graphics.writeRegister(offset: 0x4077c, byteCount: 4, value: 1))
        let generation = graphics.frameBufferGeneration
        for _ in 0..<100 {
            // Finish, flush, current visual, and write mask do not draw pixels.
            for (token, value): (UInt32, UInt64) in [(0x0a3, 0), (0x006, 0), (0x004, 4), (0x005, 0xffffff)] {
                XCTAssertTrue(graphics.writeRegister(offset: 0x40000 + token * 4, byteCount: 4, value: value))
            }
        }
        XCTAssertEqual(graphics.frameBufferGeneration, generation)
        XCTAssertTrue(graphics.writeRegister(offset: 0x40278, byteCount: 4, value: 0))
        XCTAssertGreaterThan(graphics.frameBufferGeneration, generation)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 0, y: 0), 0xffffff)
    }

    func testDisplayRegisterWritesStillRequestAFrame() {
        let graphics = ExpressGraphics()
        let generation = graphics.frameBufferGeneration
        XCTAssertTrue(graphics.writeRegister(offset: 0x6c004, byteCount: 4, value: 1))
        XCTAssertGreaterThan(graphics.frameBufferGeneration, generation)
    }
}
