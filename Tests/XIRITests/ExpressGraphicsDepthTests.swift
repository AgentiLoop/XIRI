import XCTest
@testable import XIRI

/// The Z option of the GR2 board, drawn in software (ExpressGraphicsMetalRendererTests
/// compares Metal with it).
final class ExpressGraphicsDepthTests: XCTestCase {
    private var board: ExpressGraphics!
    private let red: [Float] = [1, 0, 0], green: [Float] = [0, 1, 0], blue: [Float] = [0, 0, 1]

    override func setUp() { makeBoard(hasDepthPlanes: true) }

    private func makeBoard(hasDepthPlanes: Bool) {
        board = ExpressGraphics(usesMetalRenderer: false, hasDepthPlanes: hasDepthPlanes)
        write(0x6a078, 0)
        send(0x1df, [1])
        write(0x6a04c, 0)
        send(0x1e5, [0, 0, 100, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        send(0x004, [4])
        for (index, value) in [1, 0, 99, 0, 99, Float(0x3f_ffff), 0x40_0000].enumerated() {
            write(0x40000 + (index == 0 ? 0x03b : 0x1df) * 4, value.bitPattern)
        }
        send(0x00a, [0xff_ffff])
        send(0x024, [3])
        send(0x09f, [0xff_ffff])
        send(0x014, [1])
    }

    private func write(_ offset: UInt32, _ value: UInt32) {
        XCTAssertTrue(board.writeRegister(offset: offset, byteCount: 4, value: UInt64(value)), String(format: "%05x refused", offset))
    }
    private func send(_ command: UInt32, _ words: [UInt32]) {
        for (index, word) in words.enumerated() { write(0x40000 + (index == 0 ? command : 0x1df) * 4, word) }
    }
    private func port(_ command: UInt32, _ values: [Float]) { for value in values { write(0x40000 + command * 4, value.bitPattern) } }

    /// A quadrilateral over the whole window, its depth given at the left and right edge.
    private func fill(_ color: [Float], left: Float, right: Float? = nil) {
        write(0x40000 + 0x4f5 * 4, 0)
        for (x, y) in [(-1, -1), (1, -1), (1, 1), (-1, 1)] as [(Float, Float)] {
            port(0x1913, color)
            port(0x0863, [x, y, x < 0 ? left : right ?? left])
        }
        write(0x40000 + 0x465 * 4, 0)
    }
    private func pixel(_ x: Int, _ y: Int = 50) -> UInt32 { board.frameBuffer.pixelWord(x: x, y: y) }
    private func stencil(_ x: Int = 50) -> UInt32 { board.frameBuffer.depthWord(x: x, y: 50) >> 20 }

    func testRegisterTellsOfTheOption() {
        XCTAssertEqual(board.readRegister(offset: 0x6c004, byteCount: 1), 0x32)
        makeBoard(hasDepthPlanes: false)
        XCTAssertEqual(board.readRegister(offset: 0x6c004, byteCount: 1), 0x12)
        fill(red, left: -0.5)
        fill(green, left: 0.5)
        XCTAssertEqual(pixel(50), 0x00ff00, "without the option the last one shows")
    }

    func testNearerSurfaceStaysWhateverTheOrder() {
        fill(red, left: -0.5)
        fill(green, left: 0.5)
        XCTAssertEqual(pixel(50), 0x0000ff)
        fill(blue, left: -0.9)
        XCTAssertEqual(pixel(50), 0xff0000)
    }

    func testCrossingSurfacesMeetInTheMiddle() {
        fill(red, left: -0.8, right: 0.8)
        fill(green, left: 0.8, right: -0.8)
        XCTAssertEqual([pixel(5), pixel(48), pixel(51), pixel(95)], [0x0000ff, 0x0000ff, 0x00ff00, 0x00ff00])
    }

    func testSameSurfaceDrawnTwicePassesLessOrEqualAndShadingDoesNotMatter() {
        fill(red, left: -0.73, right: 0.61)
        // Smoothly shaded now: other colours at two corners.
        write(0x40000 + 0x4f5 * 4, 0)
        for (x, y, color) in [(-1, -1, green), (1, -1, green), (1, 1, blue), (-1, 1, blue)] as [(Float, Float, [Float])] {
            port(0x1913, color)
            port(0x0863, [x, y, x < 0 ? -0.73 : 0.61])
        }
        write(0x40000 + 0x465 * 4, 0)
        for y in 0..<100 { for x in 0..<100 { XCTAssertEqual(pixel(x, y) & 0xff, 0, "x \(x) y \(y)") } }
    }

    func testDepthsBelowZeroCompareAsSigned() {
        send(0x68a0, [0x00ff_ffff, 0xff80_0000, 0xff_ffff])
        XCTAssertEqual(pixel(50), 0xffffff)
        send(0x024, [6])
        fill(red, left: 0)
        XCTAssertEqual(pixel(50), 0x0000ff)
        send(0x024, [1])
        fill(green, left: 0.5)
        XCTAssertEqual(pixel(50), 0x0000ff)
    }

    func testDepthWriteMaskAndDisabledTest() {
        send(0x00a, [0])
        fill(red, left: -0.5)
        send(0x00a, [0xff_ffff])
        fill(green, left: 0.5)
        XCTAssertEqual(pixel(50), 0x00ff00, "red left no depth")
        send(0x014, [0])
        fill(blue, left: 0.9)
        XCTAssertEqual(pixel(50), 0xff0000)
        send(0x014, [1])
        fill(red, left: 0.7)
        XCTAssertEqual(pixel(50), 0xff0000, "green's depth is still there")
    }

    func testPolygonOffsetBringsAnOutlineForward() {
        send(0x024, [1])
        fill(red, left: 0)
        fill(green, left: 0)
        XCTAssertEqual(pixel(50), 0x0000ff)
        port(0x0e4, [0, -100])
        fill(green, left: 0)
        XCTAssertEqual(pixel(50), 0x00ff00)
    }

    func testStencilOperations() {
        send(0x00e, [4])
        send(0x0a1, [5, 15])
        XCTAssertEqual(stencil(), 5)
        XCTAssertEqual(board.frameBuffer.depthWord(x: 50, y: 50) & 0xf_ffff, 0xf_ffff)
        // Always; keep on failure, decrement behind, increment in front.
        send(0x00f, [1, 0, 7, 15, 0, 5, 4])
        for (index, value) in [1, 0, 99, 0, 99, Float(0x7_ffff), 0x8_0000].enumerated() {
            write(0x40000 + (index == 0 ? 0x03b : 0x1df) * 4, value.bitPattern)
        }
        fill(red, left: 0)
        XCTAssertEqual(stencil(), 6)
        fill(green, left: 0.5)
        XCTAssertEqual([stencil(), pixel(50)], [5, 0x0000ff])
        // Only where the stencil is 5; replaced under a write mask.
        send(0x00f, [1, 5, 2, 15, 1, 0, 2])
        send(0x010, [1])
        fill(green, left: -0.5)
        XCTAssertEqual([stencil(), pixel(50)], [4, 0x00ff00])
        fill(blue, left: -0.9)
        XCTAssertEqual([stencil(), pixel(50)], [5, 0x00ff00], "the test failed and inverted the low plane")
        // Depth clears leave it alone.
        send(0x09f, [0xff_ffff])
        XCTAssertEqual(stencil(), 5)
    }

    func testStencilWithNoColourPlanesEnabled() {
        send(0x00e, [4])
        send(0x005, [0])
        send(0x00f, [1, 9, 7, 15, 0, 3, 3])
        fill(red, left: 0)
        XCTAssertEqual([stencil(), pixel(50)], [9, 0])
    }

    func testDrawingIntoTheDepthPlanesAndCopyingOut() {
        send(0x014, [0])
        send(0x00d, [1])
        send(0x005, [0])
        fill(green, left: 0)
        XCTAssertEqual(pixel(50), 0)
        XCTAssertEqual(board.frameBuffer.depthWord(x: 50, y: 50), 0x00ff00)
        send(0x00d, [0])
        send(0x005, [0xff_ffff])
        send(0x009, [1])
        send(0x0ba, [0, 0, 0, 100, 0, 0, 100])
        XCTAssertEqual(pixel(50), 0x00ff00)
    }

    func testClearKeepsToTheScissor() {
        fill(red, left: -0.5)
        send(0x03c, [0, 0, 49, 99])
        send(0x09f, [0xff_ffff])
        send(0x03c, [0, 0, 0x7ff, 0x7ff])
        fill(green, left: 0.5)
        XCTAssertEqual([pixel(20), pixel(80)], [0x00ff00, 0x0000ff])
    }
}
