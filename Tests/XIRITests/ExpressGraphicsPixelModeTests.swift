import XCTest
@testable import XIRI

/// IRIS GL's pixmode and scrbox, with the words its library sends for them.
final class ExpressGraphicsPixelModeTests: XCTestCase {
    private var board: ExpressGraphics!
    private let originX = 10, originY = 20

    override func setUp() { makeBoard(hasDepthPlanes: false) }

    private func makeBoard(hasDepthPlanes: Bool) {
        board = ExpressGraphics(usesMetalRenderer: false, hasDepthPlanes: hasDepthPlanes)
        write(0x6a078, 0)
        send(0x1df, [1])
        write(0x6a04c, 0)
        send(0x1e5, [10, 20, 100, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        send(0x004, [4])
        for (index, value) in [1, 0, 99, 0, 99, Float(0x3f_ffff), 0x40_0000].enumerated() {
            write(0x40000 + (index == 0 ? 0x03b : 0x1df) * 4, value.bitPattern)
        }
        send(0x00a, [0xff_ffff])
        send(0x024, [3])
    }

    private func write(_ offset: UInt32, _ value: UInt32, line: UInt = #line) {
        XCTAssertTrue(board.writeRegister(offset: offset, byteCount: 4, value: UInt64(value)), String(format: "%05x refused", offset), line: line)
    }
    private func send(_ command: UInt32, _ words: [UInt32], line: UInt = #line) {
        for (index, word) in words.enumerated() { write(0x40000 + (index == 0 ? command : 0x1df) * 4, word, line: line) }
    }
    private func port(_ command: UInt32, _ values: [Float]) { for value in values { write(0x40000 + command * 4, value.bitPattern) } }
    private func pixel(_ x: Int, _ y: Int) -> UInt32 { board.frameBuffer.pixelWord(x: originX + x, y: originY + y) }
    private func depth(_ x: Int, _ y: Int) -> UInt32 { board.frameBuffer.depthWord(x: originX + x, y: originY + y) & 0xff_ffff }

    /// A rectangle by graphics DMA, top row first.
    private func rectangle(x: UInt32, y: UInt32, width: UInt32, height: UInt32, wordsPerRow: UInt32, _ words: [UInt32]) {
        send(0x0b5, [x, y, width, height, wordsPerRow, 0, 0])
        for word in words { write(0x6a068, word) }
        write(0x6a04c, 0)
    }

    // MARK: Pixel modes

    /// PM_SIZE 1 with PM_EXPAND, PM_C0 and PM_C1.
    func testSingleBitsBecomeTheTwoColours() {
        send(0x0a7, [3])
        send(0x0a8, [31])
        send(0x0aa, [0x0000ff])
        send(0x0ab, [0x00ff00])
        rectangle(x: 2, y: 3, width: 34, height: 2, wordsPerRow: 2, [0xa000_0001, 0x4000_0000, 0, 0x8000_0000])
        XCTAssertEqual((0..<4).map { pixel(2 + $0, 4) }, [0x00ff00, 0x0000ff, 0x00ff00, 0x0000ff])
        XCTAssertEqual((30..<34).map { pixel(2 + $0, 4) }, [0x0000ff, 0x00ff00, 0x0000ff, 0x00ff00])
        XCTAssertEqual((31..<34).map { pixel(2 + $0, 3) }, [0x0000ff, 0x00ff00, 0x0000ff])
        XCTAssertEqual(pixel(36, 4), 0, "beyond the rectangle")
        // Expansion off again, as the library does it.
        send(0x0a7, [0])
        send(0x0aa, [0])
        send(0x0ab, [1])
        rectangle(x: 2, y: 3, width: 1, height: 1, wordsPerRow: 1, [0x123457])
        XCTAssertEqual(pixel(2, 3), 0x123457)
    }

    /// PM_OFFSET: 31 - bits for single bits, bytes for the other sizes.
    func testOffsetLeavesOutTheFirstPixelsOfEachRow() {
        send(0x004, [10])
        send(0x0a7, [3])
        send(0x0a8, [31 - 5])
        rectangle(x: 0, y: 0, width: 4, height: 1, wordsPerRow: 1, [0b0000_0101_1000_0000 << 16])
        XCTAssertEqual((0..<4).map { pixel($0, 0) & 1 }, [1, 0, 1, 1])
        send(0x0a7, [2])
        send(0x0a8, [3])
        rectangle(x: 0, y: 1, width: 3, height: 1, wordsPerRow: 2, [0x01020304, 0x05060708])
        XCTAssertEqual((0..<3).map { pixel($0, 1) & 0xff }, [4, 5, 6])
        send(0x0a7, [1])
        send(0x0a8, [2])
        rectangle(x: 0, y: 2, width: 2, height: 1, wordsPerRow: 2, [0x0001_0002, 0x0003_0004])
        XCTAssertEqual((0..<2).map { pixel($0, 2) & 0xff }, [2, 3])
    }

    func testSingleBitsAreReadThirtyTwoToAWord() {
        send(0x004, [10])
        rectangle(x: 0, y: 0, width: 4, height: 1, wordsPerRow: 4, [1, 2, 3, 1])
        send(0x0a7, [3])
        send(0x0ad, [0, 0, 4, 1, 1, 0, 0])
        let mailbox = UInt32(ExpressGraphicsGeometryCommandInterpreter.readbackMailboxSharedMemoryWord * 4)
        XCTAssertEqual(board.readRegister(offset: mailbox, byteCount: 4), 0xb000_0000)
    }

    /// PM_ZDATA stores depths, PM_ADD24 moves them; the picture stays.
    func testDepthsGoToTheDepthPlanes() {
        makeBoard(hasDepthPlanes: true)
        rectangle(x: 0, y: 0, width: 3, height: 1, wordsPerRow: 3, [0x111111, 0x222222, 0x333333])
        send(0x014, [0])
        send(0x0a9, [1])
        rectangle(x: 0, y: 0, width: 3, height: 1, wordsPerRow: 3, [1000, 0xff_ffff, 0x7f_fff0])
        XCTAssertEqual((0..<3).map { depth($0, 0) }, [1000, 0xff_ffff, 0x7f_fff0])
        send(0x0d1, [100])
        rectangle(x: 0, y: 1, width: 3, height: 1, wordsPerRow: 3, [1000, 0xff_ffff, 0x7f_fff0])
        XCTAssertEqual((0..<3).map { depth($0, 1) }, [1100, 99, 0x7f_ffff], "held at the limit")
        XCTAssertEqual((0..<3).map { pixel($0, 0) }, [0x111111, 0x222222, 0x333333])
        // Through the FIFO the library has added already; zbuffer(FALSE) sends a write mask of 0.
        send(0x00a, [0])
        send(0x0b1, [0])
        send(0x071, [1100, 99] + [UInt32](repeating: 0xdead_beef, count: 14))
        send(0x0b2, [0, 2, 2, 2, 0])
        send(0x0b3, [0])
        XCTAssertEqual((0..<2).map { depth($0, 2) }, [1100, 99])
        send(0x00a, [0xff_ffff])
        // "Writes are conditional if zbuffering is on."
        send(0x0d1, [0])
        send(0x014, [1])
        rectangle(x: 0, y: 0, width: 3, height: 1, wordsPerRow: 3, [2000, 0xff_fffe, 5])
        XCTAssertEqual((0..<3).map { depth($0, 0) }, [1000, 0xff_fffe, 5])
        // Colours again, which the depths do not hold back.
        send(0x0a9, [0])
        rectangle(x: 0, y: 0, width: 1, height: 1, wordsPerRow: 1, [0x445566])
        XCTAssertEqual(pixel(0, 0), 0x445566)
        XCTAssertEqual(depth(0, 0), 1000)
    }

    func testDepthsAreDroppedWithoutTheOption() {
        rectangle(x: 0, y: 0, width: 1, height: 1, wordsPerRow: 1, [0x111111])
        send(0x0a9, [1])
        rectangle(x: 0, y: 0, width: 1, height: 1, wordsPerRow: 1, [0x222222])
        XCTAssertEqual(pixel(0, 0), 0x111111)
    }

    func testStencilHoldsBackAPixelRectangle() {
        makeBoard(hasDepthPlanes: true)
        send(0x00e, [4])
        send(0x010, [15])
        send(0x0a1, [3, 15])
        send(0x00f, [1, 2, 2, 15, 0, 0, 0])
        rectangle(x: 0, y: 0, width: 1, height: 1, wordsPerRow: 1, [0x222222])
        XCTAssertEqual(pixel(0, 0), 0, "2 is not the 3 in the planes")
        send(0x00f, [1, 3, 2, 15, 0, 0, 0])
        rectangle(x: 0, y: 0, width: 1, height: 1, wordsPerRow: 1, [0x222222])
        XCTAssertEqual(pixel(0, 0), 0x222222)
    }

    // MARK: Screen box

    /// scrbox(SB_TRACK) from the reset limits: left 1279, right 0, bottom 1023, top 0.
    private func startTracking() { send(0x03d, [1, 1279, 1023]) }

    /// Left, right, bottom and top as getscrbox hands them out.
    private var screenBox: [Int32] {
        send(0x03e, [0])
        let mailbox = UInt32(ExpressGraphicsGeometryCommandInterpreter.readbackMailboxSharedMemoryWord * 4)
        let words = (0..<4).map { Int32(bitPattern: UInt32(truncatingIfNeeded: board.readRegister(offset: mailbox + UInt32($0) * 4, byteCount: 4) ?? 0)) }
        return [words[0], words[2], words[1], words[3]]
    }

    private func vertices(_ routine: UInt32, _ points: [(Float, Float)]) {
        write(0x40000 + (routine | 0x400) * 4, 0)
        // Window coordinates of pixel centres; the viewport is -1...1.
        for (x, y) in points { port(0x1063, [(x + 0.5 - 50) / 50, (y + 0.5 - 50) / 50]) }
        write(0x40000 + 0x465 * 4, 0)
    }

    func testBoxStartsEmptyAndGrowsWithWhatIsDrawn() {
        startTracking()
        XCTAssertEqual(screenBox, [1279, 0, 1023, 0])
        rectangle(x: 30, y: 40, width: 5, height: 2, wordsPerRow: 5, [UInt32](repeating: 0xffffff, count: 10))
        XCTAssertEqual(screenBox, [30, 34, 40, 41])
        write(0x40000 + 0x402b * 4, 6144 + 50)
        write(0x40000 + 0x402b * 4, 6144 + 12)
        for value in [0, 1, 1, 1, 1] as [Float] { write(0x40000 + 0x1df * 4, value.bitPattern) }
        XCTAssertEqual(screenBox, [30, 50, 12, 41], "a fragment")
        port(0x029, [6144 + 20, 1, 6144 + 60, 0, 0, 0])
        for _ in 0..<3 { write(0x40000 + 0x682a * 4, 0xffff_ffff) }
        XCTAssertEqual(screenBox, [20, 50, 12, 60], "a span")
    }

    /// The box must hold every changed pixel and be no larger than a pixel around them.
    func testBoxBoundsPointsLinesAndPolygons() {
        let shapes: [(String, UInt32, [(Float, Float)])] = [
            ("point", 0x123, [(20, 30)]), ("line", 0x0eb, [(10, 12), (40, 71)]), ("steep line", 0x0eb, [(60, 80), (55, 20)]),
            ("triangle", 0x0f2, [(10, 10), (70, 25), (33, 64)])
        ]
        for (name, routine, points) in shapes {
            for width in [1, 4] as [UInt32] {
                setUp()
                port(0x1913, [1, 1, 1])
                send(0x018, [width])
                send(0x18f, [width])
                startTracking()
                vertices(routine, points)
                var changed = [Int32.max, .min, .max, .min]
                for y in 0..<100 as Range<Int32> {
                    for x in 0..<100 as Range<Int32> where pixel(Int(x), Int(y)) != 0 {
                        changed = [min(changed[0], x), max(changed[1], x), min(changed[2], y), max(changed[3], y)]
                    }
                }
                let box = screenBox
                XCTAssertLessThanOrEqual(changed[0], changed[1], "\(name) drew nothing")
                XCTAssertTrue(box[0] <= changed[0] && box[1] >= changed[1] && box[2] <= changed[2] && box[3] >= changed[3],
                              "\(name) \(width): \(box) does not hold \(changed)")
                XCTAssertTrue(zip(box, changed).allSatisfy { abs($0 - $1) <= Int32(width) }, "\(name) \(width): \(box) is wide for \(changed)")
            }
        }
    }

    func testHoldingKeepsTheLimitsAndTheScissorCutsThem() {
        startTracking()
        send(0x03c, [25, 25, 60, 60])
        rectangle(x: 20, y: 20, width: 50, height: 1, wordsPerRow: 50, [UInt32](repeating: 0xffffff, count: 50))
        XCTAssertEqual(screenBox, [1279, 0, 1023, 0], "outside the scissor")
        send(0x03c, [0, 0, 0x7ff, 0x7ff])
        rectangle(x: 90, y: 5, width: 50, height: 1, wordsPerRow: 50, [UInt32](repeating: 0xffffff, count: 50))
        XCTAssertEqual(screenBox, [90, 99, 5, 5], "cut at the window")
        // scrbox(SB_HOLD) hands the limits back with tracking off.
        send(0x03d, [0, 99 << 11 | 90, 5 << 10 | 5])
        rectangle(x: 1, y: 1, width: 1, height: 1, wordsPerRow: 1, [0xffffff])
        XCTAssertEqual(screenBox, [90, 99, 5, 5])
    }
}
