import XCTest
@testable import XIRI

/// Blending, lines, points, clip planes, lighting, fog and pixel transfers of
/// the GR2 geometry commands. The window is the lower left 64 by 64 pixels
/// and object coordinates -1...1 fill it.
final class ExpressGraphicsRenderingTests: XCTestCase {
    private var board: ExpressGraphics!

    override func setUp() {
        board = ExpressGraphics()
        write(0x6a078, 0)
        send(0x1df, [1])
        write(0x6a04c, 0)
        send(0x1e5, [0, 0, 64, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        send(0x03b, [1, 0, 63, 0, 63, 100, 100].map { Float($0).bitPattern })
    }

    private func write(_ offset: UInt32, _ value: UInt32) {
        XCTAssertTrue(board.writeRegister(offset: offset, byteCount: 4, value: UInt64(value)), String(format: "%05x", offset))
    }
    private func send(_ command: UInt32, _ words: [UInt32]) {
        for (index, word) in words.enumerated() { write(0x40000 + (index == 0 ? command : 0x1df) * 4, word) }
    }
    private func port(_ command: UInt32, _ values: [Float]) { for value in values { write(0x40000 + command * 4, value.bitPattern) } }
    private func pixel(_ x: Int, _ y: Int) -> UInt32 { board.frameBuffer.pixelWord(x: x, y: y) & 0xffffff }
    private func clear(_ color: UInt32) { send(0x6913, [color]); send(0x09e, [0]) }
    private func fill(_ color: [Float]) {
        port(0x2113, color)
        port(0x053, [-1]); port(0x1df, [-1, 1, 1])
    }
    private func line(_ from: [Float], _ to: [Float]) {
        send(0x456, [0]); port(0xa63, from); port(0xa63, to); send(0x465, [0])
    }
    private func litRow(_ y: Int) -> [Int] { (0..<64).filter { pixel($0, y) != 0 } }

    // MARK: Fragments

    func testSourceAlphaBlendingMixesWithWhatIsThere() {
        clear(0x0000ff)
        // IRIX 5.3 blendfunction(BF_SA, BF_MSA) and OpenGL's factors.
        send(0x025, [1, 4, 5])
        fill([0, 0, 1, 0.5])
        let mixed = pixel(20, 20)
        XCTAssertEqual(Int(mixed & 0xff), 127, accuracy: 2)
        XCTAssertEqual(Int(mixed >> 16), 128, accuracy: 2)
        send(0x025, [0, 1, 0])
        fill([0, 1, 0, 0.5])
        XCTAssertEqual(pixel(20, 20), 0x00ff00)
        send(0x026, [1])
        fill([1, 0, 0, 0])
        XCTAssertEqual(pixel(20, 20), 0x00ff00, "alpha 0 leaves the pixel")
    }

    func testAddingAndMultiplyingFactorsSaturate() {
        clear(0x8080c0)
        send(0x025, [1, 1, 1])
        fill([0.5, 0.25, 0, 1])
        XCTAssertEqual(pixel(5, 5), 0x80c0ff)
        send(0x025, [1, 0, 2])
        fill([0, 1, 0.5, 1])
        XCTAssertEqual(pixel(5, 5), 0x40c000)
    }

    func testClearsAreNotBlended() {
        send(0x026, [1])
        port(0x2113, [1, 1, 1, 0])
        send(0x09e, [0])
        XCTAssertEqual(pixel(9, 9), 0xffffff)
    }

    func testDitheringKeepsTheAverageOfATwelveBitColor() {
        send(0x004, [2]); send(0x011, [1])
        fill([0.53, 0, 1, 1])
        let reds = (0..<16).map { Int(pixel($0 % 4, $0 / 4) & 0xf) }
        XCTAssertEqual(Set(reds), [8, 9])
        XCTAssertEqual(Double(reds.reduce(0, +)) / 16, 0.53 * 16, accuracy: 0.1)
        XCTAssertEqual(pixel(1, 1) >> 8 & 0xf, 0xf)
    }

    func testSpansStepDrawBlendAndSkip() {
        clear(0)
        send(0x026, [1])
        port(0x029, [6144 + 10, 1, 6144 + 7, 0, 0, 0])
        write(0x40000 + 0x682a * 4, 0xff0000ff)
        write(0x40000 + 0x02d * 4, 0)
        write(0x40000 + 0x682a * 4, 0x00ffffff) // A transparent texel.
        port(0x02a, [0, 1, 0, 1])
        XCTAssertEqual((9...14).map { pixel($0, 7) }, [0, 0x0000ff, 0, 0, 0x00ff00, 0])
    }

    // MARK: Lines and points

    func testWideAndStippledLines() {
        clear(0)
        port(0x1913, [1, 1, 1])
        send(0x017, [5, 0])
        line([-1, 0, 0], [0.99, 0, 0])
        XCTAssertEqual((0..<64).filter { pixel(30, $0) != 0 }, [30, 31, 32, 33, 34])
        clear(0); port(0x1913, [1, 1, 1])
        send(0x017, [1, 0]); send(0x018, [2]); send(0x016, [0x0f0f, 0])
        line([-1, 0, 0], [0.99, 0, 0])
        XCTAssertEqual(litRow(32), Array(0..<8) + Array(16..<24) + Array(32..<40) + Array(48..<56))
    }

    func testSmoothLineSharesItsPixelsThroughAlpha() {
        clear(0); port(0x2113, [1, 1, 1, 1])
        send(0x026, [1]); send(0x022, [1])
        // Halfway between two pixel centres: each takes half.
        line([-1, 0, 0], [0.99, 0, 0])
        XCTAssertEqual(Int(pixel(20, 31) & 0xff), 128, accuracy: 2)
        XCTAssertEqual(Int(pixel(20, 32) & 0xff), 128, accuracy: 2)
        XCTAssertEqual(pixel(20, 30), 0); XCTAssertEqual(pixel(20, 33), 0)
    }

    func testPointSize() {
        clear(0); port(0x1913, [1, 1, 1])
        send(0x18f, [3])
        send(0x523, [0]); port(0xa63, [0, 0, 0]); send(0x465, [0])
        XCTAssertEqual(litRow(32), [31, 32, 33])
        XCTAssertEqual(litRow(30), []); XCTAssertEqual(litRow(31), [31, 32, 33])
    }

    func testRelativeMovesAndDraws() {
        clear(0); port(0x1913, [1, 1, 1])
        // move(-0.5, -0.5), rdr(1, 0), rmv(0, 0.5), rdr(-1, 0)
        send(0x05b, [0]); port(0x85d, [-0.5, -0.5, 0])
        send(0x05e, [0]); port(0x05d, [1, 0, 0, 0])
        send(0x05c, [0]); port(0x05d, [0, 0.5, 0, 0])
        send(0x05e, [0]); port(0x05d, [-1, 0, 0, 0])
        XCTAssertEqual(litRow(16), Array(16...48)); XCTAssertEqual(litRow(32), Array(16...48))
        XCTAssertEqual(litRow(24), [])
    }

    // MARK: Polygons

    func testClipPlaneCutsInEyeSpace() {
        clear(0); port(0x1913, [1, 1, 1])
        send(0x02f, [2, Float(1).bitPattern, 0, 0, 0])
        send(0x02e, [1]); write(0x40000 + 0x02e * 4, 2)
        send(0x4f5, [0])
        for corner in [[-1, -1, 0], [1, -1, 0], [1, 1, 0], [-1, 1, 0]] as [[Float]] { port(0xa63, corner) }
        send(0x465, [0])
        XCTAssertEqual(litRow(20), Array(32..<64))
    }

    func testConcavePolygonLeavesItsNotchOpen() {
        clear(0); port(0x1913, [1, 1, 1]); send(0x013, [0])
        send(0x01d, [1]); send(0x1a4, [0]); send(0x5ae, [0])
        // A square whose top edge dips to the middle.
        for corner in [[-1, -1, 0], [1, -1, 0], [1, 1, 0], [0, 0, 0], [-1, 1, 0]] as [[Float]] { port(0xa63, corner) }
        send(0x465, [0])
        XCTAssertEqual(litRow(10).count, 64)
        XCTAssertEqual(pixel(32, 50), 0)
        XCTAssertEqual(pixel(2, 50), 0xffffff); XCTAssertEqual(pixel(61, 50), 0xffffff)
    }

    // MARK: Lighting

    private func light(position: [Float], ambient: [Float] = [0, 0, 0]) {
        send(0x0db, [0, 1])
        port(0x085, [3, 1])
        port(0x075, [0, 0, 0]); port(0x076, [0, 0, 0]); port(0x078, [1, 1, 1]); port(0x07a, [1, 1, 1, 1])
        port(0x080, [5, 0]); port(0x080, [6, -1])
        port(0x0e5, ambient); port(0x101, [1, 1, 1]); port(0x102, [0, 0, 0])
        port(0x07f, position); port(0x080, [31, -1])
        port(0x080, [4, 0]); port(0x080, [10, 1])
        port(0x035, [0, 0, 1])
    }
    private func dot(_ x: Float, _ y: Float) -> Int {
        send(0x523, [0]); port(0xa63, [x, y, 0]); send(0x465, [0])
        return Int(pixel(Int(32 + x * 32), Int(32 + y * 32)) & 0xff)
    }

    func testLocalLightFallsOffWithAngleAndDistance() {
        light(position: [0, 0, 1, 1])
        XCTAssertEqual(dot(0, 0), 255)
        XCTAssertEqual(dot(0.75, 0), Int(255 * 0.8), accuracy: 2) // Cosine of a 3-4-5 triangle.
        port(0x109, [0, 3, 1])
        XCTAssertEqual(dot(0, 0), 64, accuracy: 1)
    }

    func testSpotlightAndLightAmbient() {
        light(position: [0, 0, 1, 1])
        port(0x080, [31, 0]); port(0x080, [29, 31 / 0.1]); port(0x080, [30, 0.9]); port(0x080, [7, 2])
        port(0x086, [0] + [Float](repeating: 1, count: 31))
        port(0x084, [0, 0, -1])
        XCTAssertEqual(dot(0, 0), 255)
        XCTAssertEqual(dot(0.75, 0), 0, "outside the cone")
        port(0x080, [31, -1]); port(0x0e5, [0.25, 0, 0]); port(0x101, [0, 0, 0])
        XCTAssertEqual(dot(0.5, 0), 64)
    }

    func testTwoSidedLightingUsesTheBackMaterial() {
        light(position: [0, 0, -1, 0])
        send(0x0d4, [Float(1).bitPattern, 1])
        port(0x079, [0, 0, 0]); port(0x07b, [0, 0, 1, 1])
        clear(0); send(0x013, [1]); port(0x035, [0, 0, 1])
        for corners in [[[-1, -1, 0], [0, 1, 0], [1, -1, 0]], [[-1, -1, 0], [1, -1, 0], [0, 1, 0]]] as [[[Float]]] {
            send(0x4f2, [0]); for corner in corners { port(0xa63, corner) }; send(0x465, [0])
            // Seen from behind the lit back shows; from the front, unlit.
            XCTAssertEqual(pixel(32, 20), corners[1][1] == 1 ? 0xff0000 : 0)
        }
    }

    // MARK: Fog and depth cueing

    func testLinearFogFollowsEyeDistance() {
        clear(0); port(0x1913, [1, 0, 0])
        send(0x027, [1])
        write(0x40000 + 0x028 * 4, 0); port(0x028, [1, 1, 0, 0, 1])
        send(0x523, [0]); port(0xa63, [0, 0, 0.5]); port(0xa63, [0.5, 0, 0]); port(0xa63, [-0.5, 0, 1]); send(0x465, [0])
        XCTAssertEqual(pixel(32, 32), 0x800080)
        XCTAssertEqual(pixel(48, 32), 0x0000ff); XCTAssertEqual(pixel(16, 32), 0xff0000)
    }

    func testDepthCueTakesTheColorOfTheDepth() {
        clear(0)
        send(0x015, [1])
        // lRGBrange: near, far; red, green, blue low and high.
        send(0x4033, [0, 200, 0, 255, 0, 255, 0, 0])
        send(0x523, [0]); port(0xa63, [0, 0, -1]); port(0xa63, [0.5, 0, 1]); port(0xa63, [-0.5, 0, 0]); send(0x465, [0])
        XCTAssertEqual(pixel(32, 32), 0x00ffff); XCTAssertEqual(pixel(48, 32), 0)
        XCTAssertEqual(Int(pixel(16, 32) & 0xff), 128, accuracy: 1)
    }

    // MARK: Pixels and bitmaps

    func testOpenGLBitmapAtARasterPositionTakesItsColor() {
        clear(0); port(0x2182, [0, 0, 1, 1])
        // Captured from IRIX 5.3's __glExpRenderBitmap: 7 by 7, advance 8.
        send(0x106, [1] + [6154, 6154, 0, -1, 1, 0.99609375, 0, 0, 1].map { Float($0).bitPattern })
        for word in [0x00070007, 0, 0x00080000, 1] as [UInt32] { write(0x40000 + 0x06c * 4, word) }
        for row in [0x38, 0x44, 0x82, 0x82, 0x82, 0x44, 0x38, 0, 0] as [UInt32] { write(0x40000 + 0x1df * 4, row << 24) }
        XCTAssertEqual(litRow(16), [12, 13, 14]); XCTAssertEqual(litRow(13), [10, 16]); XCTAssertEqual(litRow(10), [12, 13, 14])
        XCTAssertEqual(pixel(12, 16), 0x0000ff)
        XCTAssertEqual(board.geometryCommandInterpreter.context.characterPosition?.x, 18)
    }

    func testCurrentColorIsReadBackAsNumbers() {
        port(0x2182, [0.25, 0.5, 0.75, 1])
        send(0x0e9, [0])
        let words = (0..<4).map { index in
            Float(bitPattern: UInt32(board.readRegister(offset: UInt32(0x4022 + index) * 4, byteCount: 4) ?? 0))
        }
        XCTAssertEqual(words, [0.25, 0.5, 0.75, 1])
    }

    func testPackedIndexRowThroughTheFIFO() {
        send(0x004, [9]); send(0x0a7, [2])
        port(0x0bb, [0, 2, 1])
        send(0x0b1, [0]); send(0x071, [0x01020304, 0x05000000] + [UInt32](repeating: 0, count: 14))
        send(0x0b2, [10, 3, 5, 2, 0]); send(0x0b3, [0])
        XCTAssertEqual((9..<21).map { pixel($0, 3) & 0xff }, [0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 0])
    }

    func testDMAReadReturnsTheTopRowFirstAndFinishes() {
        clear(0x112233)
        send(0x6913, [0x445566]); port(0x029, [6144, 1, 6144 + 1, 0, 0, 0]); write(0x40000 + 0x682a * 4, 0x445566)
        send(0x0ac, [0, 0, 2, 2, 2, 0, 0])
        XCTAssertEqual((board.readRegister(offset: 0x6a040, byteCount: 4) ?? 0) & 2, 0)
        let words = (0..<4).map { _ in board.readRegister(offset: 0x6a068, byteCount: 4) }
        XCTAssertEqual(words, [0xff445566, 0xff112233, 0xff112233, 0xff112233])
        XCTAssertEqual((board.readRegister(offset: 0x6a040, byteCount: 4) ?? 0) & 2, 2)
    }

    func testZoomedDMAWriteStartsAtTheBottomRow() {
        clear(0)
        port(0x0bb, [0, 2, 3])
        send(0x0b8, [4, 5, 1, 2, 1, 0, 0])
        write(0x6a068, 0xff); write(0x6a068, 0xff00)
        XCTAssertEqual((4..<12).map { pixel(5, $0) }, [0, 0xff, 0xff, 0xff, 0xff00, 0xff00, 0xff00, 0])
        XCTAssertEqual(litRow(6), [4, 5])
    }

    func testScreenCopyMayOverlapAndZoom() {
        clear(0)
        port(0x029, [6144 + 2, 1, 6144 + 2, 0, 0, 0])
        for color in [0xff, 0xff00, 0xff0000] as [UInt32] { write(0x40000 + 0x682a * 4, color) }
        port(0x0bb, [0, 1, 1])
        send(0x0ba, [0, 2, 2, 1, 2, 3, 3])
        XCTAssertEqual((2..<7).map { pixel($0, 2) }, [0xff, 0xff, 0xff00, 0xff0000, 0])
        port(0x0bb, [0, 2, 2])
        send(0x0ba, [0, 2, 10, 1, 3, 20, 2])
        XCTAssertEqual((20..<25).map { pixel($0, 11) }, [0xff, 0xff, 0xff00, 0xff00, 0])
    }
}
