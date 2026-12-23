import XCTest
@testable import XIRI

/// Curves and surfaces from control points, worded as IRIX 5.3's libgl sends
/// them. The window is the lower left 64 by 64 pixels; -1...1 fill it.
final class ExpressGraphicsEvaluatorTests: XCTestCase {
    private var board: ExpressGraphics!

    override func setUp() {
        board = ExpressGraphics()
        write(0x6a078, 0)
        send(0x1df, [1])
        write(0x6a04c, 0)
        send(0x1e5, [0, 0, 64, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        send(0x03b, [1, 0, 63, 0, 63, 100, 100].map { Float($0).bitPattern })
        send(0x6913, [0]); send(0x09e, [0]); send(0x6913, [0xffffff])
    }

    private func write(_ offset: UInt32, _ value: UInt32) {
        XCTAssertTrue(board.writeRegister(offset: offset, byteCount: 4, value: UInt64(value)), String(format: "%05x", offset))
    }
    private func send(_ command: UInt32, _ words: [UInt32]) {
        for (index, word) in words.enumerated() { write(0x40000 + (index == 0 ? command : 0x1df) * 4, word) }
    }
    private func port(_ command: UInt32, _ values: [Float]) { for value in values { write(0x40000 + command * 4, value.bitPattern) } }
    private func pixel(_ x: Int, _ y: Int) -> UInt32 { board.frameBuffer.pixelWord(x: x, y: y) & 0xffffff }
    private var litPixels: [(x: Int, y: Int)] {
        (0..<64).flatMap { y in (0..<64).filter { pixel($0, y) != 0 }.map { ($0, y) } }
    }

    private func map(_ type: UInt32, u: (order: UInt32, offset: Float, scale: Float),
                     v: (order: UInt32, offset: Float, scale: Float) = (0, 0, 0), _ points: [[Float]]) {
        for word in [type, u.order, u.offset.bitPattern, u.scale.bitPattern, v.order, v.offset.bitPattern, v.scale.bitPattern] {
            write(0x40000 + 0x088 * 4, word)
        }
        for (index, point) in points.enumerated() {
            let command = 0x087 + UInt32(point.count)
            write(0x40000 + command * 4, UInt32(index))
            port(command, point)
        }
        send(0x08d, [0])
    }
    private func curve(_ parameters: [Float]) {
        send(0x09a, [0]); port(0x09b, parameters); send(0x09c, [0])
    }

    func testRationalCurveIsAnExactCircleArc() {
        send(0x087, [0])
        // N_V3DR, a quarter circle; the piece runs from 0.25 to 0.5 as the
        // library's circles do.
        let w = Float(0.5).squareRoot()
        map(0x51, u: (3, -1, 4), [[0.9, 0, 0, 1], [0.9 * w, 0.9 * w, 0, w], [0, 0.9, 0, 1]])
        curve((0...40).map { 0.25 + Float($0) / 160 })
        send(0x09d, [0])
        XCTAssertGreaterThan(litPixels.count, 28)
        for (x, y) in litPixels {
            let radius = hypot(Double(x) + 0.5 - 32, Double(y) + 0.5 - 32)
            XCTAssertEqual(radius, 0.9 * 32, accuracy: 1)
        }
        XCTAssertEqual(pixel(60, 32), 0xffffff); XCTAssertEqual(pixel(32, 60), 0xffffff)
    }

    func testColorMapRunsAlongACurveAndRationalTwoDimensionalPoints() {
        send(0x087, [0])
        map(0xd0, u: (2, 0, 1), [[1, 0, 0, 1], [0, 0, 1, 1]])
        map(0x4d, u: (2, 0, 1), [[-1, 0, 1], [1.98, 0, 2]]) // N_V2DR: x, y, w.
        curve([0, 1])
        XCTAssertEqual(litPixels.count, 64)
        XCTAssertGreaterThan(pixel(4, 32) & 0xff, 0xe0); XCTAssertGreaterThan(pixel(60, 32) >> 16, 0xe0)
        XCTAssertEqual(pixel(32, 32) >> 8 & 0xff, 0)
    }

    func testANewCurveForgetsTheMapsOfTheLast() {
        send(0x087, [0])
        map(0xd0, u: (2, 0, 1), [[1, 0, 0, 1], [1, 0, 0, 1]])
        send(0x087, [0])
        curve([0, 1])
        XCTAssertEqual(litPixels.count, 0, "no positions")
        send(0x6913, [0x00ff00])
        map(0x48, u: (2, 0, 1), [[-1, 0], [0.99, 0]])
        curve([0, 1])
        XCTAssertEqual(pixel(20, 32), 0x00ff00)
    }

    /// A flat square, x along u and y along v; the second row of strips keeps
    /// nothing of the first.
    private func square() {
        map(0x4c, u: (2, 0, 1), v: (2, 0, 1), [[-1, -1, 0], [-1, 1, 0], [1, -1, 0], [1, 1, 0]])
    }

    func testStripsAndMeshesCoverASurfaceOnce() {
        // Exclusive or shows a pixel drawn twice as black.
        send(0x01a, [6])
        send(0x087, [0]); square()
        for (low, high) in [(0, 0.5), (0.5, 0.75)] as [(Float, Float)] {
            port(0x08e, [low]); send(0x08f, [0]); port(0x08e, [high]); send(0x090, [0])
            port(0x091, [0]); port(0x092, [0.5, 1]); port(0x093, [0])
        }
        send(0x094, [0])
        port(0x095, [0, 0.75]); port(0x096, [0, 1]); port(0x097, [1, 0.75]); port(0x097, [1, 1])
        send(0x099, [0])
        XCTAssertEqual(litPixels.count, 64 * 64)
    }

    func testMeshSwapKeepsTheOtherVertex() {
        send(0x087, [0]); square()
        send(0x094, [0])
        port(0x095, [0, 0]); port(0x096, [1, 0]); send(0x098, [0]); port(0x097, [1, 1]); send(0x098, [0]); port(0x097, [0, 1])
        send(0x099, [0])
        XCTAssertNotEqual(pixel(60, 10), 0); XCTAssertNotEqual(pixel(4, 50), 0)
    }

    func testSurfaceNormalsLightASurfaceAndWeightsDoNotTiltThem() {
        send(0x0db, [0, 1])
        port(0x075, [0, 0, 0]); port(0x076, [0, 0, 0]); port(0x07a, [1, 1, 1, 1])
        port(0x080, [5, 0]); port(0x080, [6, -1]); port(0x101, [1, 1, 1]); port(0x102, [0, 0, 0])
        port(0x07f, [0, 0, 1, 0]); port(0x080, [4, 0]); port(0x080, [10, 1])
        func level(_ points: [[Float]], _ type: UInt32) -> UInt32 {
            send(0x087, [0]); map(type, u: (2, 0, 1), v: (2, 0, 1), points)
            port(0x08e, [0]); send(0x08f, [0]); port(0x08e, [1]); send(0x090, [0]); port(0x091, [0]); port(0x092, [1]); port(0x093, [0])
            send(0x09d, [0])
            return pixel(32, 32) & 0xff
        }
        XCTAssertEqual(level([[-1, -1, 0], [-1, 1, 0], [1, -1, 0], [1, 1, 0]], 0x4c), 255)
        // Uneven weights on the same plane.
        XCTAssertEqual(level([[-1, -1, 0, 1], [-2, 2, 0, 2], [3, -3, 0, 3], [1, 1, 0, 1]], 0x51), 255)
        // Tilted by a 3-4-5 triangle.
        XCTAssertEqual(Int(level([[-1, -1, -0.75], [-1, 1, -0.75], [1, -1, 0.75], [1, 1, 0.75]], 0x4c)), 204, accuracy: 2)
        // Seen from behind the normal points away.
        XCTAssertEqual(level([[1, -1, 0], [1, 1, 0], [-1, -1, 0], [-1, 1, 0]], 0x4c), 0)
    }

    func testImpossibleMapsAndPointsAreLeftOut() {
        send(0x087, [0])
        for type_order in [(0x4c, 0), (0x4c, 5000), (0x7c, 2)] as [(UInt32, UInt32)] {
            map(type_order.0, u: (type_order.1, 0, 1), [[0, 0, 0]])
        }
        map(0x4c, u: (2, 0, 1), [[-1, 0, 0], [0.99, 0, 0], [9, 9, 9]]) // One point too many.
        curve([0, 1])
        XCTAssertEqual(litPixels.count, 64)
    }

    func testBezierMatchesTheBernsteinPolynomials() {
        let points: [Float] = [1, -2, 4, 0.5, 3]
        for t: Float in [-0.25, 0, 0.3, 0.77, 1] {
            let s = 1 - t
            let expected = points[0] * s * s * s * s + 4 * points[1] * t * s * s * s + 6 * points[2] * t * t * s * s
                + 4 * points[3] * t * t * t * s + points[4] * t * t * t * t
            let got = ExpressGraphicsGeometryCommandInterpreter.EvaluatorMap.bezier(points, first: 0, stride: 1, order: 5, at: t)
            XCTAssertEqual(got.value, expected, accuracy: 1e-4)
        }
    }
}
