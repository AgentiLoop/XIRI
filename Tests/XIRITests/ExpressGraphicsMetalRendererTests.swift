import Metal
import XCTest
@testable import XIRI

/// Sends the same command streams to a board drawing with Metal and to one
/// drawing in software, and compares every pixel word.
final class ExpressGraphicsMetalRendererTests: XCTestCase {
    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }
    }

    private var metal: ExpressGraphics!
    private var software: ExpressGraphics!
    private var random = Generator(state: 1)

    override func setUpWithError() throws {
        let device = MTLCreateSystemDefaultDevice()
        try XCTSkipUnless(device?.hasUnifiedMemory == true && device?.supportsFamily(.apple4) == true, "no suitable GPU")
        makeBoards(hasDepthPlanes: false)
        guard metal.drawsWithMetal else { throw CocoaError(.featureUnsupported) }
        XCTAssertFalse(software.drawsWithMetal)
    }

    private var testsDepth = false

    private func makeBoards(hasDepthPlanes: Bool) {
        testsDepth = hasDepthPlanes
        metal = ExpressGraphics(hasDepthPlanes: hasDepthPlanes)
        software = ExpressGraphics(usesMetalRenderer: false, hasDepthPlanes: hasDepthPlanes)
        write(0x6a078, 0)
        send(0x1df, [1])
        write(0x6a04c, 0)
    }

    private func write(_ offset: UInt32, _ value: UInt32, line: UInt = #line) {
        let first = metal.writeRegister(offset: offset, byteCount: 4, value: UInt64(value))
        let second = software.writeRegister(offset: offset, byteCount: 4, value: UInt64(value))
        XCTAssertEqual(first, second, "the boards must accept the same words", line: line)
        XCTAssertTrue(first, String(format: "%05x refused", offset), line: line)
    }

    private func send(_ command: UInt32, _ words: [UInt32], line: UInt = #line) {
        for (index, word) in words.enumerated() { write(0x40000 + (index == 0 ? command : 0x1df) * 4, word, line: line) }
    }

    private func port(_ command: UInt32, _ values: [Float]) {
        for value in values { write(0x40000 + command * 4, value.bitPattern) }
    }

    private func assertSamePixels(_ context: String, line: UInt = #line) {
        let first = metal.frameBuffer.pixelWords, second = software.frameBuffer.pixelWords
        guard first != second else { return }
        let wrong = first.indices.filter { first[$0] != second[$0] }
        let index = wrong[0]
        XCTFail(String(format: "%@: %d pixels differ, first at x %d y %d: Metal %08x, software %08x", context, wrong.count,
                       index % 1280, index / 1280, first[index], second[index]), line: line)
    }

    private func number(_ range: ClosedRange<Int>) -> UInt32 {
        UInt32(truncatingIfNeeded: Int.random(in: range, using: &random))
    }
    private func fraction(_ range: ClosedRange<Float>) -> Float { Float.random(in: range, using: &random) }
    private func anyWord() -> UInt32 { UInt32.random(in: .min ... .max, using: &random) }

    // MARK: Window system commands

    private func setWindowSystemState() {
        send(331, [[0, 2, 8, 0xb][Int(number(0...3))]])
        send(309, [number(1...15)])
        send(332, [anyWord(), number(0...2) == 0 ? anyWord() : 0xffffff, number(0...15), number(0...1) * 8])
        send(311, [anyWord()]); send(312, [anyWord()]); send(313, [number(0...1)])
        send(336, [number(0...7) == 0 ? 0xf000 | number(0...15) << 8 : 0])
        send(330, [number(-5...600), number(500...1300), number(-5...500), number(400...1100)])
    }

    private func drawWithWindowSystem() {
        let x = number(-40...1290), y = number(-40...1030)
        switch number(0...11) {
        case 0: send(304, [0, x, y, x &+ number(-3...300), y &+ number(-3...200)])
        case 1: send(305, [0, number(0...1279), number(0...1023), number(0...400)])
        case 2:
            send([301, 345][Int(number(0...1))], [0, x, y, x &+ number(-200...200), y &+ number(-200...200)])
            send(354, [0, number(0...0xffff), x, y, x &+ number(-200...200), y &+ number(-200...200)])
            let dx = number(-200...200), dy = number(-200...200), longer = max(abs(Int32(bitPattern: dx)), abs(Int32(bitPattern: dy)))
            send(307, [0, x, y, number(0...Int(2 * longer)), dx, dy, number(0...Int(longer) + 1)])
            send(303, [0, x, y])
        case 3:
            var points: [UInt32] = [0]
            for _ in 0..<5 { points += [number(-20...1300), number(-20...1040)] }
            send(302, points)
        case 4: send(346, [0, x, y, number(0...200), anyWord()])
        case 5:
            let width = number(1...70), height = number(1...40), format = number(0...3)
            send(314, [0, width, height, format, 0])
            let perWord: UInt32 = [1, 2, 4, 32][Int(format)]
            // Sometimes too few words; the rest of the tile reads zero.
            let count = Int((width + perWord - 1) / perWord * height) - Int(number(0...1))
            for _ in 0..<max(count, 1) { write(0x40000 + 315 * 4, anyWord()) }
            send(321, [0, number(-100...1300), x, number(-100...1100), y, x &+ number(-3...200), y &+ number(-3...150)])
        case 6:
            let width = number(0...64)
            send(326, [x, y, width, number(0...32)] + (0..<64).map { _ in anyWord() })
        case 7:
            let format = number(0...2), width = number(0...90), rows = number(0...12)
            let perWord: UInt32 = [1, 2, 4][Int(format)]
            let wordsPerRow = max(1, (width + 3 + perWord - 1) / perWord)
            send(342, [x, y, width, rows, wordsPerRow, format, number(0...3)] + (0..<wordsPerRow * rows).map { _ in anyWord() })
        case 8, 9:
            let sourceX = number(-30...1250), sourceY = number(-30...1000)
            // Near its source, so that most copies overlap.
            send(340, [0, 0, sourceX, sourceY, number(0...300), number(0...200), sourceX &+ number(-60...60), sourceY &+ number(-40...40)])
        case 10: send(353, [0, x, y])
        default:
            let width = number(1...80), rows = number(1...6)
            send(327, [x, y, width, rows, width, 0, 0])
            for _ in 0..<width * rows { write(0x6a068, anyWord()) }
        }
    }

    func testWindowSystemDrawingMatchesTheSoftwarePath() {
        for round in 0..<12 {
            for _ in 0..<12 {
                setWindowSystemState()
                for _ in 0..<10 { drawWithWindowSystem() }
            }
            assertSamePixels("round \(round)")
        }
    }

    // MARK: Text console

    func testTextConsoleDrawingMatchesTheSoftwarePath() {
        for _ in 0..<150 {
            send(402, [number(0...255)])
            send(405, [number(-20...1300), number(-20...1040), number(-20...1300), number(-20...1040)])
            send(406, [number(-20...1290), number(-20...1030)])
            send(408, [number(0...32), number(0...18), number(1...2), number(0...4), number(0...4), 9, 0]
                 + (0..<18).map { _ in anyWord() })
        }
        send(409, [0, 0, 0, 20, 1280, 1004, 0, 0])
        assertSamePixels("text console")
    }

    // MARK: IRIS GL and OpenGL

    private func setGeometryState() {
        let left = number(0...700), bottom = number(0...600), width = number(20...600), height = number(20...450)
        var pieces: [UInt32] = [0, 0, 0, 0, 0, 0, 0, 0]
        let visibility = number(0...3), pieceCount: UInt32 = visibility == 1 ? number(1...4) : visibility == 2 ? 6 : 0
        for piece in 0..<4 {
            let x = left + number(0...200), y = bottom + number(0...200)
            pieces[piece * 2] = (x + number(0...300)) << 11 | x
            pieces[piece * 2 + 1] = min(y + number(0...200), 1023) << 10 | y
        }
        send(0x1e5, [left, bottom, width, height, number(0...3), number(0...1) & (visibility == 3 ? 1 : 0), pieceCount] + pieces)
        send(0x004, [[0, 1, 2, 4, 4, 4, 8, 9, 10, 11][Int(number(0...9))]])
        send(0x005, [number(0...2) == 0 ? anyWord() : 0xffffff])
        send(0x003, [number(1...15)])
        send(0x01a, [number(0...1) == 0 ? 3 : number(0...15)])
        send(0x013, [number(0...1)])
        send(0x0e2, [number(0...4) == 0 ? number(2...3) : 1])
        send(0x01f, [number(0...1)] + (0..<32).map { _ in anyWord() })
        write(0x40000 + 0x03b * 4, 0)
        for value in [0, Float(width - 1), 0, Float(height - 1), testsDepth ? 0x3f_ffff : 0, testsDepth ? 0x40_0000 : 1] { write(0x40000 + 0x1df * 4, value.bitPattern) }
        send(0x026, [number(0...3) == 0 ? 1 : 0])
        send(0x025, [number(0...1), number(0...5), number(0...5)])
        send(0x011, [number(0...1)])
        send(0x016, [number(0...2) == 0 ? anyWord() & 0xffff : 0xffff, 0])
        send(0x018, [number(1...4)])
        send(0x017, [number(0...2) == 0 ? number(2...9) : 1, 0])
        send(0x18f, [number(0...2) == 0 ? number(2...9) : 1])
        send(0x021, [number(0...1)])
        send(0x022, [number(0...1)])
        send(0x01d, [number(0...1)])
        send(0x03c, number(0...2) == 0 ? [number(0...100), number(0...100), number(50...500), number(50...400)] : [0, 0, 0x7ff, 0x7ff])
    }

    private func sendVertex() {
        if number(0...3) == 0 { port(0x3030, [fraction(0...4100)]) }
        port(0x2113, [fraction(-0.1...1.1), fraction(0...1), fraction(0...1), fraction(0...1)])
        // Some lie outside the view volume and are clipped.
        if testsDepth {
            port(0x0863, [fraction(-1.4...1.4), fraction(-1.4...1.4), fraction(-1.1...1.1)])
        } else {
            port(0x1063, [fraction(-1.4...1.4), fraction(-1.4...1.4)])
        }
    }

    private func setDepthState() {
        send(0x014, [number(0...3) == 0 ? 0 : 1])
        send(0x024, [[1, 3, 4, 6, number(0...7)][Int(number(0...4))]])
        send(0x00a, [[0xff_ffff, 0x7f_ffff, 0, anyWord() & 0xff_ffff][Int(number(0...3))]])
        send(0x00e, [number(0...1) * 4])
        send(0x00f, [number(0...1), number(0...15), number(0...7), number(0...15), number(0...5), number(0...5), number(0...5)])
        send(0x010, [number(0...15)])
        send(0x00d, [number(0...4) == 0 ? 1 : 0])
        write(0x40000 + 0x0e4 * 4, fraction(0...2).bitPattern)
        write(0x40000 + 0x0e4 * 4, fraction(-3000...3000).bitPattern)
        switch number(0...4) {
        case 0: send(0x09f, [0xff_ffff])
        case 1: send(0x0a1, [number(0...15), number(0...15)])
        case 2: send(0x68a0, [anyWord(), number(-0x80_0000...0x7f_ffff), number(0...1) * 0xff_ffff])
        default: break
        }
    }

    private func drawWithGeometry() {
        switch number(0...9) {
        case 8:
            // A span of finished pixels, as textured primitives arrive.
            port(0x029, [6144 + fraction(-20...400), 1, 6144 + fraction(-5...300), 0, fraction(0...8e6), fraction(-9e4...9e4)])
            for _ in 0..<30 {
                if number(0...5) == 0 { write(0x40000 + 0x02d * 4, 0) }
                write(0x40000 + 0x682a * 4, anyWord())
            }
        case 9:
            // A row of pixels through the FIFO, zoomed, in either direction.
            send(0x0a7, [number(0...3)])
            send(0x0a8, [number(0...31)])
            send(0x0a9, [number(0...2) == 0 ? 1 : 0])
            send(0x0aa, [number(0...2) == 0 ? anyWord() : 0])
            send(0x0ab, [number(0...2) == 0 ? anyWord() : 1])
            send(0x0d1, [number(0...1) == 0 ? anyWord() : 0])
            port(0x0bb, [0, fraction(1...3.9), 1])
            send(0x0b1, [0])
            send(0x071, (0..<16).map { _ in anyWord() })
            send(0x0b2, [number(-20...300), number(-5...300), 16, 16, number(0...1)])
            send(0x0b3, [0])
        case 0:
            send(0x09e, [0])
        case 1, 2, 3:
            // Points, lines, line strip, triangles, strip, fan, quadrilaterals, quadrilateral strip.
            let routine: UInt32 = [0x123, 0x0eb, 0x056, 0x0f2, 0x047, 0x0ed, 0x0f5, 0x04d][Int(number(0...7))]
            write(0x40000 + (routine | 0x400) * 4, 0)
            for _ in 0..<12 { sendVertex() }
            write(0x40000 + (0x065 | 0x400) * 4, 0)
        case 4:
            // A convex polygon.
            send(0x044, [0])
            write(0x40000 + (0x0f8 | 0x400) * 4, 0)
            let corners = Int(number(3...12)), size = fraction(0.05...1.3)
            for corner in 0..<corners {
                port(0x1913, [fraction(0...1), 0.5, 0.25])
                let angle = Float(corner) / Float(corners) * 2 * .pi
                port(0x1063, [size * cosf(angle), size * sinf(angle)])
            }
            write(0x40000 + (0x065 | 0x400) * 4, 0)
        case 5:
            // Screen boxes, filled and outlined.
            write(0x40000 + [0x052, 0x053][Int(number(0...1))] * 4, fraction(-1...1).bitPattern)
            for _ in 0..<3 { write(0x40000 + 0x1df * 4, fraction(-1.1...1.1).bitPattern) }
        case 6:
            port(0x1066, [fraction(-1...1), fraction(-1...1)])
            for word in [number(1...32) << 16 | number(1...17), number(0...3) << 16 | number(0...3), 9 << 16, 1]
                + (0..<17).map({ _ in anyWord() }) { write(0x40000 + 0x06d * 4, word) }
        default:
            // Fragments of one row, as an OpenGL pixel rectangle arrives.
            let x = number(0...300), y = number(0...300)
            for column in 0..<40 {
                write(0x40000 + 0x402b * 4, 6144 + x + UInt32(column))
                write(0x40000 + 0x402b * 4, 6144 + y)
                for value in [0, fraction(0...1), fraction(0...1), fraction(0...1), 1] {
                    write(0x40000 + 0x1df * 4, value.bitPattern)
                }
            }
        }
    }

    func testDepthAndStencilMatchTheSoftwarePath() {
        makeBoards(hasDepthPlanes: true)
        for round in 0..<8 {
            for _ in 0..<12 {
                setGeometryState()
                setDepthState()
                for _ in 0..<8 { drawWithGeometry() }
            }
            assertSamePixels("round \(round)")
            var wrong = 0
            for y in 0..<1024 {
                for x in 0..<1280 where metal.frameBuffer.depthWord(x: x, y: y) != software.frameBuffer.depthWord(x: x, y: y) { wrong += 1 }
            }
            XCTAssertEqual(wrong, 0, "depth words of round \(round)")
        }
        XCTAssertEqual(metal.frameBuffer.renderer?.failedBatchCount, 0)
    }

    func testGeometryDrawingMatchesTheSoftwarePath() {
        // Clipping identifiers for the windows that are tested against them.
        for column in 0..<20 {
            send(336, [0xf000 | UInt32(column % 4) << 8])
            send(332, [0, 0xffffff, 3, 0])
            send(304, [0, UInt32(column * 64), 0, UInt32(column * 64 + 64), 1024])
        }
        send(336, [0])
        for round in 0..<6 {
            for _ in 0..<10 {
                setGeometryState()
                for _ in 0..<8 { drawWithGeometry() }
            }
            assertSamePixels("round \(round)")
        }
        XCTAssertGreaterThan(software.geometryCommandInterpreter.drawnPrimitiveCount, 500)
        XCTAssertEqual(metal.geometryCommandInterpreter.drawnPrimitiveCount, software.geometryCommandInterpreter.drawnPrimitiveCount)
    }

    /// Far more than one batch holds, each fill depending on the one before.
    func testOrderHoldsAcrossBatches() throws {
        send(332, [0x010101, 0xffffff, 6, 0])
        for index in 0..<9001 as Range<UInt32> { send(304, [0, index % 64, index % 48, index % 64 + 200, index % 48 + 100]) }
        for index in 0..<40 as Range<UInt32> { send(304, [0, index, 0, 1280, 1024]) }
        assertSamePixels("many batches")
        let renderer = try XCTUnwrap(metal.frameBuffer.renderer)
        XCTAssertGreaterThan(renderer.submittedBatchCount, 2)
        XCTAssertEqual(renderer.failedBatchCount, 0)
    }

    func testScanoutShowsWhatWasJustDrawn() throws {
        let scanout = try XCTUnwrap(ExpressGraphicsMetalScanout())
        write(0x6c004, 1)
        for color in [0x123456, 0xabcdef, 0x00ff00] as [UInt32] {
            send(332, [color, 0xffffff, 3, 0])
            send(304, [0, 0, 0, 1280, 1024])
            let picture = try XCTUnwrap(scanout.render(metal))
            XCTAssertEqual(picture, metal.renderTrueColorPixels())
            XCTAssertEqual(metal.frameBuffer.pixelWord(x: 5, y: 5), color)
        }
    }

    /// The window composes frames on its own thread while the guest draws.
    func testDrawingWhileAnotherThreadComposesFrames() throws {
        let scanout = try XCTUnwrap(ExpressGraphicsMetalScanout())
        write(0x6c004, 1)
        let board = metal!, stop = DispatchSemaphore(value: 0), finished = expectation(description: "display thread")
        Thread.detachNewThread {
            var frames = 0
            while stop.wait(timeout: .now()) == .timedOut {
                if scanout.render(board) != nil { frames += 1 }
            }
            XCTAssertGreaterThan(frames, 1)
            finished.fulfill()
        }
        for _ in 0..<60 {
            setWindowSystemState()
            for _ in 0..<10 { drawWithWindowSystem() }
        }
        stop.signal()
        wait(for: [finished], timeout: 30)
        assertSamePixels("drawing during scanout")
        XCTAssertEqual(metal.frameBuffer.renderer?.failedBatchCount, 0)
    }
}
