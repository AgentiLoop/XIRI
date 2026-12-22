import XCTest
@testable import XIRI

final class ExpressGraphicsGeometryPrimitiveTests: XCTestCase {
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
        send(graphics, 0x1e5, [0, 0, 64, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        send(graphics, 0x03b, [1, 0, 63, 0, 63, 0, 1].map { Float($0).bitPattern })
        return graphics
    }

    private func vertex(_ graphics: ExpressGraphics, _ x: Float, _ y: Float, color: UInt32 = 0xffffff) {
        send(graphics, 0x6913, [color])
        for value in [x, y] { send(graphics, 0x1263, [value.bitPattern]) }
    }

    func testMeshSwapPreservesFacingAndChangesRetainedVertex() {
        // IRIX 5.3 swaptmesh(3G): toggle the replacement pointer, not the face orientation.
        let graphics = graphics()
        send(graphics, 0x01c, [1])
        send(graphics, 0x447, [0])
        vertex(graphics, -0.75, -0.75)
        vertex(graphics, 0.75, -0.75)
        send(graphics, 0x04b, [0])
        vertex(graphics, 0.75, 0.75)
        send(graphics, 0x04b, [0])
        vertex(graphics, -0.75, 0.75)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 48, y: 16), 0xffffff)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 16, y: 48), 0xffffff)
        XCTAssertEqual(graphics.geometryCommandInterpreter.drawnPrimitiveCount, 2)
    }

    func testTwoMeshSwapsCancelAndBackFacesRemainCulled() {
        let graphics = graphics()
        send(graphics, 0x01c, [1])
        send(graphics, 0x447, [0])
        vertex(graphics, -0.75, -0.75)
        vertex(graphics, 0.75, -0.75)
        send(graphics, 0x04b, [0])
        send(graphics, 0x04b, [0])
        vertex(graphics, 0.75, 0.75)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 48, y: 16), 0xffffff)
        send(graphics, 0x447, [0])
        vertex(graphics, -0.75, -0.75)
        vertex(graphics, -0.75, 0.75)
        send(graphics, 0x04b, [0])
        vertex(graphics, 0.75, 0.75)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 16, y: 48), 0)
        XCTAssertEqual(graphics.geometryCommandInterpreter.drawnPrimitiveCount, 1)
    }

    func testClippingDoesNotChangeFlatTriangleColor() {
        let graphics = graphics()
        send(graphics, 0x013, [0])
        send(graphics, 0x4f2, [0])
        vertex(graphics, -2, -0.5, color: 0xff)
        vertex(graphics, 0, -0.5, color: 0xff00)
        vertex(graphics, 0, 0.5, color: 0xff0000)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 16, y: 24), 0xff0000)
    }

    func testClippedFlatLineKeepsOriginalEndColor() {
        let graphics = graphics()
        send(graphics, 0x013, [0])
        send(graphics, 0x4eb, [0])
        vertex(graphics, 0, 0, color: 0xff)
        vertex(graphics, 2, 0, color: 0xff0000)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 48, y: 32), 0xff0000)
    }
}
