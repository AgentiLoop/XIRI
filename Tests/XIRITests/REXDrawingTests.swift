import XCTest
@testable import XIRI

/// Drawing behaviour of the REX, each test replaying a register sequence
/// that real system software issues: the IP20 boot PROM, the IRIX 5.3 kernel
/// (lg1.a) and the IRIX X server's LG1 driver (lg1mc.so).
final class REXDrawingTests: XCTestCase {
    let width = LightEntryGraphics.screenWidth

    func write(_ graphics: LightEntryGraphics, _ register: UInt32, _ value: UInt32) {
        _ = graphics.writeRegister(offset: 0x003f_0000 + register, byteCount: 4, value: UInt64(value))
    }

    func read(_ graphics: LightEntryGraphics, _ register: UInt32) -> UInt32 {
        UInt32(graphics.readRegister(offset: 0x003f_0000 + register, byteCount: 4) ?? 0)
    }

    func row(_ graphics: LightEntryGraphics, _ y: Int, _ columns: ClosedRange<Int>) -> [UInt8] {
        Array(graphics.frameBuffer[(y * width + columns.lowerBound)...(y * width + columns.upperBound)])
    }

    /// What the X server writes to xstate: foreground, background, plane
    /// mask, raster operation and the four flag bits.
    func xState(foreground: UInt32, background: UInt32 = 0, planeMask: UInt32 = 0xff, operation: UInt32 = 3, flags: UInt32 = 0) -> UInt32 {
        foreground | background << 8 | planeMask << 16 | operation << 24 | flags << 28
    }

    // MARK: Text

    /// The text port (and NetBSD's light.c): coordinates, a NOP written to the
    /// go window to load them, then one z pattern word per glyph row. The PROM
    /// stores glyphs bottom row first and draws towards y end.
    func testGlyphRowsFollowNoOperationGoTowardsYEnd() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x1c, 20); write(graphics, 0x88, 13)
        write(graphics, 0x0c, 10); write(graphics, 0x84, 17)
        write(graphics, 0x38, 7); write(graphics, 0x5c, 4)
        write(graphics, 0x800, 0)
        write(graphics, 0x00, 0x3080_05b9)
        XCTAssertTrue(graphics.frameBuffer.allSatisfy { $0 == 0 }, "nothing is drawn before a pattern arrives")
        write(graphics, 0x860, 0xff00_0000)
        write(graphics, 0x860, 0x8100_0000)
        write(graphics, 0x860, 0x0fff_ffff)
        XCTAssertEqual(row(graphics, 20, 9...18), [0, 7, 7, 7, 7, 7, 7, 7, 7, 0])
        XCTAssertEqual(row(graphics, 19, 9...18), [0, 7, 4, 4, 4, 4, 4, 4, 7, 0])
        XCTAssertEqual(row(graphics, 18, 9...18), [0, 4, 4, 4, 4, 7, 7, 7, 7, 0], "bits past x end are dropped")
        XCTAssertTrue(row(graphics, 17, 9...18).allSatisfy { $0 == 0 })
        XCTAssertEqual(graphics.patternColumnX, 10)
        XCTAssertEqual(graphics.patternRowY, 17)
    }

    /// Without z-opaque only the one bits are drawn.
    func testTransparentGlyphLeavesBackgroundAlone() {
        let graphics = LightEntryGraphics()
        for x in 0..<8 { graphics.plot(x, 5, 9) }
        write(graphics, 0x0c, 0); write(graphics, 0x84, 7)
        write(graphics, 0x1c, 5); write(graphics, 0x88, 5)
        write(graphics, 0x38, 1)
        write(graphics, 0x800, 0)
        write(graphics, 0x00, 0x3000_05b9)
        write(graphics, 0x860, 0xa500_0000)
        XCTAssertEqual(row(graphics, 5, 0...7), [1, 9, 1, 9, 9, 1, 9, 1])
    }

    /// The PROM's large font is 17 or more pixels wide. It draws 16 bits with
    /// a span command limited by x end, then the remainder with a block
    /// command, whose end of row moves on to the next row.
    func testWideGlyphRowIsSixteenBitsPlusRemainder() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x0c, 100); write(graphics, 0x1c, 30)
        write(graphics, 0x84, 116); write(graphics, 0x88, 0)
        write(graphics, 0x38, 5)
        write(graphics, 0x800, 0)
        for (first, rest) in [(UInt32(0xffff_0000), UInt32(0x8000_0000)), (0x8001_0000, 0)] {
            write(graphics, 0x00, 0x3000_05a1); write(graphics, 0x84, 115)
            write(graphics, 0x860, first)
            write(graphics, 0x00, 0x3000_05a9); write(graphics, 0x84, 116)
            write(graphics, 0x860, rest)
        }
        XCTAssertEqual(row(graphics, 30, 99...117), [0] + [UInt8](repeating: 5, count: 17) + [0])
        XCTAssertEqual(row(graphics, 29, 99...117), [0, 5] + [UInt8](repeating: 0, count: 14) + [5, 0, 0])
        XCTAssertEqual(graphics.patternRowY, 28)
        XCTAssertEqual(graphics.patternColumnX, 100)
    }

    // MARK: X server fills

    /// rexDrawSolidRects: command 0x329 without a logic operation, xstate
    /// with colour, plane mask and raster operation, then one go per box on
    /// y end.
    func testSolidRectanglesTakeColourAndOperationFromXState() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x78, 0)    // the X server's context leaves rwmask clear
        write(graphics, 0x00, 0x329)
        write(graphics, 0x08, xState(foreground: 0x2e, planeMask: 0xff))
        XCTAssertEqual(read(graphics, 0x00), 0x3000_0329)
        write(graphics, 0x47a8, 0x2000_0000)
        for box in [(4, 2, 9, 3), (20, 10, 20, 10)] {
            write(graphics, 0x0c, UInt32(box.0)); write(graphics, 0x1c, UInt32(box.1))
            write(graphics, 0x84, UInt32(box.2)); write(graphics, 0x888, UInt32(box.3))
        }
        XCTAssertEqual(row(graphics, 2, 3...10), [0, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0])
        XCTAssertEqual(row(graphics, 3, 3...10), [0, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0x2e, 0])
        XCTAssertEqual(graphics.frameBuffer.filter { $0 != 0 }.count, 13)

        // GXxor through four of the eight planes.
        write(graphics, 0x00, 0x329)
        write(graphics, 0x08, xState(foreground: 0xff, planeMask: 0x0f, operation: 6))
        write(graphics, 0x0c, 4); write(graphics, 0x1c, 2); write(graphics, 0x84, 5); write(graphics, 0x888, 2)
        XCTAssertEqual(row(graphics, 2, 3...7), [0, 0x21, 0x21, 0x2e, 0x2e])
    }

    /// rexSolidSpans: command 0x121 and one go on y start per span.
    func testSpansGoOnYStart() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x00, 0x121)
        write(graphics, 0x08, xState(foreground: 0x39))
        for (left, right, y) in [(335, 335, 74), (335, 336, 75), (334, 337, 77)] {
            write(graphics, 0x0c, UInt32(left)); write(graphics, 0x84, UInt32(right)); write(graphics, 0x81c, UInt32(y))
        }
        XCTAssertEqual(row(graphics, 74, 333...338), [0, 0, 0x39, 0, 0, 0])
        XCTAssertEqual(row(graphics, 75, 333...338), [0, 0, 0x39, 0x39, 0, 0])
        XCTAssertEqual(row(graphics, 76, 333...338), [0, 0, 0, 0, 0, 0])
        XCTAssertEqual(row(graphics, 77, 333...338), [0, 0x39, 0x39, 0x39, 0x39, 0])
    }

    /// rexSolidZeroSeg draws thin lines as runs: xstate carries only colour
    /// and plane mask, the command its own logic operation.
    func testRunsWithLogicOperationInTheCommand() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x08, 0x00ff_001a)
        write(graphics, 0x47a8, 0x2000_0000)
        write(graphics, 0x00, 0x3000_0121)
        write(graphics, 0x0c, 3); write(graphics, 0x84, 5); write(graphics, 0x81c, 1)
        write(graphics, 0x0c, 6); write(graphics, 0x84, 8); write(graphics, 0x81c, 2)
        write(graphics, 0x00, 0x3000_0329)
        write(graphics, 0x0c, 9); write(graphics, 0x84, 9); write(graphics, 0x1c, 3); write(graphics, 0x888, 5)
        XCTAssertEqual(row(graphics, 1, 2...9), [0, 0x1a, 0x1a, 0x1a, 0, 0, 0, 0])
        XCTAssertEqual(row(graphics, 2, 2...9), [0, 0, 0, 0, 0x1a, 0x1a, 0x1a, 0])
        XCTAssertEqual((3...6).map { graphics.pixel(9, $0) }, [0x1a, 0x1a, 0x1a, 0])
    }

    /// NetBSD's light.c starts its fills by reading the command register
    /// through the go window.
    func testReadingTheGoWindowExecutesTheCommand() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x1c, 4); write(graphics, 0x88, 5)
        write(graphics, 0x0c, 2); write(graphics, 0x84, 3)
        write(graphics, 0x38, 6)
        write(graphics, 0x00, 0x3000_0329)
        XCTAssertTrue(graphics.frameBuffer.allSatisfy { $0 == 0 })
        XCTAssertEqual(read(graphics, 0x800), 0x3000_0329)
        XCTAssertEqual(row(graphics, 4, 1...4), [0, 6, 6, 0])
        XCTAssertEqual(row(graphics, 5, 1...4), [0, 6, 6, 0])
        XCTAssertEqual(row(graphics, 6, 1...4), [0, 0, 0, 0])
    }

    /// rexDrawOpaqueMonoImage: background in xstate bits 8-15 and the
    /// z-opaque flag in bit 31; rows of up to 16 pixels arrive in the upper
    /// half of the pattern word.
    func testOpaqueMonoImageUsesXStateBackground() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x0c, 40); write(graphics, 0x1c, 8)
        write(graphics, 0x84, 45); write(graphics, 0x88, 9)
        write(graphics, 0x47a8, 0x2000_0000)
        write(graphics, 0x800, 0)
        write(graphics, 0x00, 0x5b9)
        write(graphics, 0x08, xState(foreground: 0x11, background: 0x22, flags: 8))
        XCTAssertEqual(read(graphics, 0x00), 0x3080_05b9)
        XCTAssertEqual(read(graphics, 0x5c), 0x22)
        write(graphics, 0x860, 0xb400_0000)
        write(graphics, 0x860, 0x4800_0000)
        XCTAssertEqual(row(graphics, 8, 39...46), [0, 0x11, 0x22, 0x11, 0x11, 0x22, 0x11, 0])
        XCTAssertEqual(row(graphics, 9, 39...46), [0, 0x22, 0x11, 0x22, 0x22, 0x11, 0x22, 0])
    }

    // MARK: Host pixels

    /// rexDrawImage and rexReadImage: four pixels per word, a block six
    /// pixels wide takes two words per row; reads are one word behind.
    func testHostPixelBlockWrapsRowsAndReadsBackOneWordLate() {
        let graphics = LightEntryGraphics()
        func select() {
            write(graphics, 0x0c, 336); write(graphics, 0x1c, 578)
            write(graphics, 0x84, 341); write(graphics, 0x88, 580)
            write(graphics, 0x47a8, 0x2000_0000)
            write(graphics, 0x800, 0)
        }
        select()
        write(graphics, 0x08, 0x03ff_0000)
        write(graphics, 0x00, 0x3020_00a9)
        for rowIndex in UInt32(0)..<3 {
            write(graphics, 0x870, 0x0102_0304 + rowIndex * 0x1010_1010)
            write(graphics, 0x870, 0x0506_0708 + rowIndex * 0x1010_1010)
        }
        XCTAssertEqual(row(graphics, 578, 335...342), [0, 1, 2, 3, 4, 5, 6, 0])
        XCTAssertEqual(row(graphics, 579, 335...342), [0, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0])
        XCTAssertEqual(row(graphics, 580, 335...342), [0, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0])
        XCTAssertTrue(row(graphics, 581, 335...342).allSatisfy { $0 == 0 })

        select()
        write(graphics, 0x00, 0x0020_00ab)
        var words = [UInt32]()
        for _ in 0..<7 { words.append(read(graphics, 0x870)) }
        XCTAssertEqual(Array(words.dropFirst()), [0x0102_0304, 0x0506_0000, 0x1112_1314, 0x1516_0000, 0x2122_2324, 0x2526_0000])
        XCTAssertEqual(row(graphics, 578, 335...342), [0, 1, 2, 3, 4, 5, 6, 0], "reading does not draw")
    }

    /// rexTileRects with a four-pixel tile: one host word repeated along
    /// the span.
    func testHostWordRepeatsAlongStopOnXSpan() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x00, 0x0020_0121)
        write(graphics, 0x08, 0x13ff_0000)
        write(graphics, 0x47a8, 0x2000_0000)
        write(graphics, 0x0c, 0); write(graphics, 0x84, 1023)
        for y in UInt32(0)..<2 {
            write(graphics, 0x1c, y)
            write(graphics, 0x870, y == 0 ? 0x1011_1213 : 0x2021_2223)
        }
        XCTAssertEqual(row(graphics, 0, 0...9), [0x10, 0x11, 0x12, 0x13, 0x10, 0x11, 0x12, 0x13, 0x10, 0x11])
        XCTAssertEqual(row(graphics, 0, 1020...1023), [0x10, 0x11, 0x12, 0x13])
        XCTAssertEqual(row(graphics, 1, 1018...1023), [0x22, 0x23, 0x20, 0x21, 0x22, 0x23])
        XCTAssertTrue(row(graphics, 2, 0...1023).allSatisfy { $0 == 0 })
    }

    // MARK: Screen copies

    /// rexCopyRect: the source lies at destination + xymove; the server
    /// picks the direction by ordering start and end.
    func testScreenCopyReadsAtMoveOffsetInTheProgrammedDirection() {
        let graphics = LightEntryGraphics()
        for y in 70...71 { for x in 214...229 { graphics.plot(x, y, UInt8(x - 213 + (y - 70) * 16)) } }
        // Double a 16-pixel tile to the right, copying right to left.
        write(graphics, 0x0c, 245); write(graphics, 0x84, 230)
        write(graphics, 0x47a8, 0x2000_0000)
        write(graphics, 0x1c, 70); write(graphics, 0x88, 71)
        write(graphics, 0x00, 0x0008_0329)
        write(graphics, 0x08, 0x23ff_0000)
        write(graphics, 0x834, 0xfff0_0000)
        XCTAssertEqual(row(graphics, 70, 230...245), Array(UInt8(1)...UInt8(16)))
        XCTAssertEqual(row(graphics, 71, 230...245), Array(UInt8(17)...UInt8(32)))
        XCTAssertEqual(graphics.pixel(246, 70), 0)

        // An overlapping move by three columns to the left, left to right.
        write(graphics, 0x0c, 214); write(graphics, 0x84, 226)
        write(graphics, 0x1c, 70); write(graphics, 0x88, 70)
        write(graphics, 0x834, 0x0003_0000)
        XCTAssertEqual(row(graphics, 70, 214...229), Array(UInt8(4)...UInt8(16)) + [14, 15, 16])

        // Two rows up: y part of the move is the low half.
        write(graphics, 0x0c, 214); write(graphics, 0x84, 216)
        write(graphics, 0x1c, 68); write(graphics, 0x88, 68)
        write(graphics, 0x834, 0x0000_0003)
        XCTAssertEqual(row(graphics, 68, 214...216), [17, 18, 19])
    }

    // MARK: Logic operations and plane masks

    func testAllSixteenLogicOperationsThroughPlaneMask() {
        let source: UInt8 = 0b1100_1010, destination: UInt8 = 0b1010_0110
        let expected: [UInt8] = [
            0, source & destination, source & ~destination, source, ~source & destination, destination,
            source ^ destination, source | destination, ~(source | destination), ~(source ^ destination),
            ~destination, source | ~destination, ~source, ~source | destination, ~(source & destination), 0xff
        ]
        for operation in UInt32(0)..<16 {
            for mask: UInt32 in [0xff, 0x3c, 0] {
                let graphics = LightEntryGraphics()
                graphics.plot(7, 7, destination)
                write(graphics, 0x38, UInt32(source)); write(graphics, 0x78, mask)
                write(graphics, 0x0c, 7); write(graphics, 0x84, 7); write(graphics, 0x1c, 7); write(graphics, 0x88, 7)
                write(graphics, 0x800, operation << 28 | 0x329)
                let kept = destination & ~UInt8(mask), changed = expected[Int(operation)] & UInt8(mask)
                XCTAssertEqual(graphics.pixel(7, 7), kept | changed, "operation \(operation) mask \(mask)")
            }
        }
    }

    // MARK: Planes and clipping

    /// aux2 bits 29-30 pick pixel, overlay or clip-ID planes (rexClear in
    /// the kernel clears the overlay with 0x40000000).
    func testPlaneSetsAreIndependent() {
        let graphics = LightEntryGraphics()
        func fill(_ planes: UInt32, _ color: UInt32) {
            write(graphics, 0x47a8, planes)
            write(graphics, 0x00, 0x329)
            write(graphics, 0x08, 0x03ff_0000 | color)
            write(graphics, 0x0c, 0); write(graphics, 0x1c, 0); write(graphics, 0x84, 3); write(graphics, 0x888, 0)
        }
        fill(0x2000_0000, 0x41)
        fill(0x4000_0000, 0x07)
        fill(0x6000_0000, 0x02)
        fill(0, 0x99)
        XCTAssertEqual(Array(graphics.frameBuffer.prefix(5)), [0x41, 0x41, 0x41, 0x41, 0])
        XCTAssertEqual(Array(graphics.overlayBuffer.prefix(5)), [3, 3, 3, 3, 0], "two overlay planes")
        XCTAssertEqual(Array(graphics.clipIdentifierBuffer.prefix(5)), [2, 2, 2, 2, 0])
        // rexReadImage on the overlay returns overlay pixels.
        write(graphics, 0x47a8, 0x4000_0000)
        write(graphics, 0x800, 0)
        write(graphics, 0x00, 0x0020_00ab)
        _ = read(graphics, 0x870)
        XCTAssertEqual(read(graphics, 0x70), 0x0303_0303)
        fill(0x4000_0000, 0)
        XCTAssertEqual(Array(graphics.frameBuffer.prefix(5)), [0x41, 0x41, 0x41, 0x41, 0], "clearing the overlay reveals the pixels")
        XCTAssertTrue(graphics.overlayBuffer.allSatisfy { $0 == 0 })
    }

    /// rexSolidFillSpans with one clip box: smask1 (right#left, bottom#top,
    /// written with the 0x800 window bias) and aux2 0x20000f11.
    func testScreenMaskEdgesAreInclusive() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x08, 0x00ff_003c)
        write(graphics, 0x7c, 0x0b3e_0b2d); write(graphics, 0x80, 0x0a13_0859)
        XCTAssertEqual(read(graphics, 0x7c), 0x033e_032d, "the mask registers keep ten bits")
        write(graphics, 0x47a8, 0x2000_0f11)
        write(graphics, 0x800, 0)
        write(graphics, 0x0c, 0x320); write(graphics, 0x84, 0x350)
        write(graphics, 0x1c, 0x50); write(graphics, 0x88, 0x220)
        write(graphics, 0x800, 0x3000_0329)
        XCTAssertEqual(row(graphics, 0x59, 0x32c...0x32e), [0, 0x3c, 0x3c])
        XCTAssertEqual(row(graphics, 0x213, 0x33d...0x33f), [0x3c, 0x3c, 0])
        XCTAssertEqual(row(graphics, 0x58, 0x32c...0x33f), [UInt8](repeating: 0, count: 20))
        XCTAssertEqual(row(graphics, 0x214, 0x32c...0x33f), [UInt8](repeating: 0, count: 20))
        XCTAssertEqual(graphics.frameBuffer.filter { $0 != 0 }.count, 18 * (0x213 - 0x59 + 1))
        // With the mask switched off again the whole block is drawn.
        write(graphics, 0x47a8, 0x2000_0000)
        write(graphics, 0x38, 9)
        write(graphics, 0x800, 0x3000_0329)
        XCTAssertEqual(graphics.pixel(0x320, 0x50), 9)
        XCTAssertEqual(graphics.pixel(0x350, 0x220), 9)
    }

    /// A mask without its "inside" bit draws outside the box, and the four
    /// clip-ID bits say which values of the clip-ID planes may be drawn on.
    func testScreenMaskPolarityAndClipIdentifierSets() {
        let graphics = LightEntryGraphics()
        func fillRow(_ aux2: UInt32, _ color: UInt32) {
            write(graphics, 0x47a8, aux2)
            write(graphics, 0x38, color)
            write(graphics, 0x0c, 0); write(graphics, 0x84, 9); write(graphics, 0x1c, 0)
            write(graphics, 0x800, 0x3000_0121)
        }
        write(graphics, 0x7c, 6 << 16 | 3); write(graphics, 0x80, 0)
        fillRow(0x2000_0f01, 5)
        XCTAssertEqual(row(graphics, 0, 0...9), [5, 5, 5, 0, 0, 0, 0, 5, 5, 5])
        // Clip-ID 2 on columns 4...9.
        write(graphics, 0x47a8, 0x6000_0000)
        write(graphics, 0x38, 2)
        write(graphics, 0x0c, 4); write(graphics, 0x84, 9); write(graphics, 0x1c, 0)
        write(graphics, 0x800, 0x3000_0121)
        // Inside columns 3...6, only where the clip ID is 2.
        fillRow(0x2000_0411, 7)
        XCTAssertEqual(row(graphics, 0, 0...9), [5, 5, 5, 0, 7, 7, 7, 5, 5, 5])
        // The visibility mask cannot bypass either the window boundary or its CID set.
        write(graphics, 0x4790, 9 << 16 | 3); write(graphics, 0x4794, 0)
        fillRow(0x2000_f133, 8)
        XCTAssertEqual(row(graphics, 0, 0...9), [5, 5, 5, 8, 7, 7, 7, 5, 5, 5])
        // The window admits CID 0 and 2; visibility admits only CID 2.
        fillRow(0x2000_4533, 9)
        XCTAssertEqual(row(graphics, 0, 0...9), [5, 5, 5, 8, 9, 9, 9, 5, 5, 5])
    }

    /// Captured IRIX overlap clear: window 64...625 × 64...513, visible
    /// top strip and left strip. The obscured lower-right area must survive.
    func testWindowClearPreservesOccludedPixelsWithTwoVisibilityMasks() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x38, 0x55)
        write(graphics, 0x0c, 0); write(graphics, 0x1c, 0)
        write(graphics, 0x84, 1023); write(graphics, 0x88, 767)
        write(graphics, 0x800, 0x3000_0329)
        write(graphics, 0x7c, 0x0271_0040); write(graphics, 0x80, 0x0201_0040)
        write(graphics, 0x4790, 0x0271_0040); write(graphics, 0x4794, 0x00a7_0040)
        write(graphics, 0x4798, 0x00bf_0040); write(graphics, 0x479c, 0x0201_00a8)
        write(graphics, 0x47fc, 0x0040_0040); write(graphics, 0x47a8, 0x200f_fff7)
        write(graphics, 0x38, 6)
        write(graphics, 0x20, 0x45c0_0000); write(graphics, 0x28, 0x45ce_0800)
        write(graphics, 0x10, 0x45c0_0000); write(graphics, 0x18, 0x45d1_8800)
        write(graphics, 0x800, 0x3000_0329)
        let pixels = graphics.frameBuffer
        var incorrect = 0
        for y in 0..<768 { for x in 0..<1024 {
            let visible = (64...625).contains(x) && (64...513).contains(y) && (y <= 167 || x <= 191)
            if pixels[y * width + x] != (visible ? 6 : 0x55) { incorrect += 1 }
        } }
        XCTAssertEqual(incorrect, 0)
        XCTAssertEqual(pixels.filter { $0 == 6 }.count, 102736)
        XCTAssertEqual(pixels[300 * width + 300], 0x55)
    }

    func testVisibilityUnionIsConstrainedByWindowOnEveryPlane() {
        for planes: UInt32 in [0x2000_0000, 0x4000_0000, 0x6000_0000] {
            let graphics = LightEntryGraphics()
            write(graphics, 0x7c, 7 << 16 | 2); write(graphics, 0x80, 0)
            write(graphics, 0x4790, 3 << 16); write(graphics, 0x4794, 0)
            write(graphics, 0x4798, 9 << 16 | 6); write(graphics, 0x479c, 0)
            write(graphics, 0x47a8, planes | 0x000f_ff77)
            write(graphics, 0x38, 3)
            write(graphics, 0x0c, 0); write(graphics, 0x84, 9); write(graphics, 0x1c, 0)
            write(graphics, 0x800, 0x3000_0121)
            XCTAssertEqual((0...9).map { graphics.pixel($0, 0) }, [0, 0, 3, 3, 0, 0, 3, 3, 0, 0])
            // Disabling only mask 0 leaves the visibility union active.
            write(graphics, 0x47a8, planes | 0x000f_ff76)
            write(graphics, 0x38, 2)
            write(graphics, 0x800, 0x3000_0121)
            XCTAssertEqual((0...9).map { graphics.pixel($0, 0) }, [2, 2, 2, 2, 0, 0, 2, 2, 2, 2])
        }
    }
    /// IRIX movieplayer with two covering xterms programs 0x200fff17:
    /// window 501...820 × 33...272 minus two obscuring rectangles.
    func testMovieDMAExcludesBothComplementedVisibilityRectangles() {
        let graphics = LightEntryGraphics()
        for y in 0..<768 { for x in 0..<1024 { graphics.plot(x, y, 0x55) } }
        write(graphics, 0x7c, 0x0334_01f5); write(graphics, 0x80, 0x0110_0021)
        write(graphics, 0x4790, 0x02b3_0201); write(graphics, 0x4794, 0x007b_0021)
        write(graphics, 0x4798, 0x0334_02a1); write(graphics, 0x479c, 0x00df_0081)
        write(graphics, 0x47fc, 0x01f5_0021); write(graphics, 0x47a8, 0x200f_ff17)
        write(graphics, 0x0c, 0x800); write(graphics, 0x84, 0x93f)
        write(graphics, 0x1c, 0x8ef); write(graphics, 0x88, 0x800)
        write(graphics, 0x800, 0)
        write(graphics, 0x00, 0x3024_c089)
        for _ in 0..<(320 * 240) { _ = graphics.writeDMAWord(0, byteLaneMask: 0xf) }
        let pixels = graphics.frameBuffer
        var incorrect = 0
        var changed = 0
        for y in 0..<768 { for x in 0..<1024 {
            let inWindow = (501...820).contains(x) && (33...272).contains(y)
            let firstCover = (513...691).contains(x) && (33...123).contains(y)
            let secondCover = (673...820).contains(x) && (129...223).contains(y)
            let visible = inWindow && !firstCover && !secondCover
            if pixels[y * width + x] != (visible ? 0 : 0x55) { incorrect += 1 }
            if pixels[y * width + x] == 0 { changed += 1 }
        } }
        XCTAssertEqual(incorrect, 0)
        XCTAssertEqual(changed, 46451)
    }

    func testComplementedVisibilityExcludesUnionOnEveryPlane() {
        for planes: UInt32 in [0x2000_0000, 0x4000_0000, 0x6000_0000] {
            let graphics = LightEntryGraphics()
            write(graphics, 0x47a8, planes)
            for x in 0...11 { graphics.plot(x, 0, 1) }
            write(graphics, 0x7c, 9 << 16 | 2); write(graphics, 0x80, 0)
            write(graphics, 0x4790, 4 << 16 | 3); write(graphics, 0x4794, 0)
            write(graphics, 0x4798, 8 << 16 | 7); write(graphics, 0x479c, 0)
            write(graphics, 0x47a0, 6 << 16 | 4); write(graphics, 0x47a4, 0)
            write(graphics, 0x38, 2)
            write(graphics, 0x0c, 0); write(graphics, 0x84, 11); write(graphics, 0x1c, 0)
            write(graphics, 0x47a8, planes | 0x000f_ff17)
            write(graphics, 0x800, 0x3000_0121)
            XCTAssertEqual((0...11).map { graphics.pixel($0, 0) }, [1, 1, 2, 1, 1, 2, 2, 1, 1, 2, 1, 1])
            // A third exclusion overlaps the first; neither may admit the other's pixels.
            write(graphics, 0x47a8, planes | 0x00ff_ff1f)
            write(graphics, 0x38, 3)
            write(graphics, 0x800, 0x3000_0121)
            XCTAssertEqual((0...11).map { graphics.pixel($0, 0) }, [1, 1, 3, 1, 1, 2, 2, 1, 1, 3, 1, 1])
        }
    }



    /// The PROM and the kernel find the REX revision by drawing 09 over
    /// 01 08 10 20 with "source greater than destination".
    func testRevisionProbeReportsRevisionOne() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x78, 0xff)
        write(graphics, 0x00, 0x3020_0021)
        write(graphics, 0x0c, 0); write(graphics, 0x1c, 0); write(graphics, 0x84, 3); write(graphics, 0x88, 0)
        write(graphics, 0x870, 0x0108_1020)
        write(graphics, 0x00, 0x3021_0021)
        write(graphics, 0x04, 0x100)
        write(graphics, 0x870, 0x0909_0909)
        write(graphics, 0x00, 0x3020_0023)
        _ = read(graphics, 0x870)
        XCTAssertEqual(read(graphics, 0x870), 0x0909_1020)
        // Less-than and equal comparisons.
        write(graphics, 0x00, 0x3021_0021)
        write(graphics, 0x04, 0x0c0)
        write(graphics, 0x870, 0x090a_0f20)
        XCTAssertEqual(Array(graphics.frameBuffer.prefix(4)), [9, 9, 0x0f, 0x20])
    }

    // MARK: Line stipple

    /// The X server's text cursor: six-pixel rows through the line stipple
    /// with lsmode 0x70000.
    func testLineStippleRowsInBlockMode() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x04, 0)
        write(graphics, 0x08, 0x00ff_0007)
        write(graphics, 0x68, 0x0007_0000)
        write(graphics, 0x47a8, 0x2000_0000)
        write(graphics, 0x0c, 336); write(graphics, 0x1c, 578)
        write(graphics, 0x84, 341); write(graphics, 0x88, 580)
        write(graphics, 0x800, 0)
        write(graphics, 0x00, 0x3000_09a9)
        write(graphics, 0x864, 0xffff_ffff)
        XCTAssertEqual(row(graphics, 578, 335...342), [0, 7, 7, 7, 7, 7, 7, 0])
        XCTAssertTrue(row(graphics, 579, 335...342).allSatisfy { $0 == 0 }, "one stipple word draws one row")
        write(graphics, 0x864, 0x30c3_0c30)
        XCTAssertEqual(row(graphics, 579, 335...342), [0, 0, 0, 7, 7, 0, 0, 0])
        // rexStippledFillRects with an opaque stipple.
        write(graphics, 0x5c, 4)
        write(graphics, 0x00, 0x3040_09a9)
        write(graphics, 0x864, 0x30c3_0c30)
        XCTAssertEqual(row(graphics, 580, 335...342), [0, 4, 4, 7, 7, 4, 4, 0])
    }

    /// rexLineSD: horizontal and vertical dashes run to the end coordinate;
    /// the pattern length comes from lsmode and the stipple carries on from
    /// segment to segment.
    func testDashedSegmentsAlongBothAxes() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x08, 0x00ff_0403)
        write(graphics, 0x47a8, 0x2000_0000)
        // A 20-bit pattern: four on, four off, twelve on.
        write(graphics, 0x68, (20 - 17) << 16 | 0x101)
        write(graphics, 0x64, 0xf0ff_f000)
        write(graphics, 0x800, 0)
        write(graphics, 0x0c, 10); write(graphics, 0x84, 33); write(graphics, 0x1c, 5)
        write(graphics, 0x30, 0)
        write(graphics, 0x800, 0x3000_3941)
        let dash: [UInt8] = [3, 3, 3, 3, 0, 0, 0, 0] + [UInt8](repeating: 3, count: 12)
        XCTAssertEqual(row(graphics, 5, 9...34), [0] + dash + [3, 3, 3, 3] + [0])
        XCTAssertEqual(graphics.frameBuffer.filter { $0 != 0 }.count, 20)
        // The vertical segment continues four bits into the pattern.
        write(graphics, 0x0c, 40); write(graphics, 0x1c, 10); write(graphics, 0x88, 17)
        write(graphics, 0x800, 0x3040_3a01)
        XCTAssertEqual((9...18).map { graphics.pixel(40, $0) }, [0, 4, 4, 4, 4, 3, 3, 3, 3, 0], "opaque dashes draw the background")
        // Leftwards.
        write(graphics, 0x800, 0)
        write(graphics, 0x0c, 60); write(graphics, 0x84, 55); write(graphics, 0x1c, 30)
        write(graphics, 0x800, 0x3000_3941)
        XCTAssertEqual(row(graphics, 30, 54...61), [0, 0, 0, 3, 3, 3, 3, 0])
    }

    /// Sloped dashed lines are stepped by the server: every go draws the
    /// single pixel at x/y start and takes the next stipple bit.
    func testSinglePixelStepsShareTheStipple() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x08, 0x00ff_0009)
        write(graphics, 0x47a8, 0x2000_0000)
        write(graphics, 0x68, 0x0000_0101)
        write(graphics, 0x64, 0xcccc_8000)
        write(graphics, 0x800, 0)
        write(graphics, 0x00, 0x3000_3801)
        for step in UInt32(0)..<8 {
            if step % 2 == 0 { write(graphics, 0x1c, 100 + step / 2) }
            write(graphics, 0x80c, 200 + step)
        }
        XCTAssertEqual((0..<8).map { graphics.pixel(200 + $0, 100 + $0 / 2) }, [9, 9, 0, 0, 9, 9, 0, 0])
        XCTAssertEqual(graphics.frameBuffer.filter { $0 != 0 }.count, 4)
    }

    /// lsmode's repeat factor stretches every stipple bit.
    func testLineStippleRepeatFactor() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x38, 1)
        write(graphics, 0x68, 0x000f_0301)
        write(graphics, 0x64, 0xa000_0000)
        write(graphics, 0x800, 0)
        write(graphics, 0x0c, 0); write(graphics, 0x84, 11); write(graphics, 0x1c, 0)
        write(graphics, 0x800, 0x3000_1941)
        XCTAssertEqual(row(graphics, 0, 0...11), [1, 1, 1, 0, 0, 0, 1, 1, 1, 0, 0, 0])
    }

    // MARK: Lines

    /// Without block or quad mode the engine walks the major axis one pixel
    /// at a time and adds the signed 1.15 minor slope to the other.
    func testLinesStepTheMajorAxisAndAddTheMinorSlope() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x38, 2)
        // X major, one row down every four columns.
        write(graphics, 0x14, 10 << 15); write(graphics, 0x24, (20 << 15) | 0x4000)
        write(graphics, 0x84, 17)
        write(graphics, 0x30, 0x2000)
        write(graphics, 0x800, 0x3000_0141)
        let rows: [Int] = (10...18).map { x in (0..<768).first(where: { graphics.pixel(x, $0) != 0 }) ?? -1 }
        XCTAssertEqual(rows, [20, 20, 21, 21, 21, 21, 22, 22, -1])
        // Y major, upwards, drifting left by half a pixel per row.
        write(graphics, 0x14, (50 << 15) | 0x4000); write(graphics, 0x24, 40 << 15)
        write(graphics, 0x88, 37)
        write(graphics, 0x30, 0x8000_4000)
        XCTAssertEqual(read(graphics, 0x30), 0x1_c000)
        write(graphics, 0x800, 0x3000_0201)
        let columns: [Int] = (36...41).map { y in (0..<1024).first(where: { graphics.pixel($0, y) != 0 }) ?? -1 }
        XCTAssertEqual(columns, [-1, 49, 49, 50, 50, -1])
    }
    /// Showcase intro.trace uses 0x3204c4c1 with zpattern zero to skip
    /// pixels between antialiased text samples, then 0x3204c0c1 to draw.
    func testTourTextSkipsPreservePixelsAndAdvanceCoordinates() {
        let graphics = LightEntryGraphics()
        for x in 10...15 { graphics.plot(x, 20, 0x55) }
        write(graphics, 0x0c, 10); write(graphics, 0x1c, 20); write(graphics, 0x84, 15)
        write(graphics, 0x3c, 0x4597_f800); write(graphics, 0x44, 0x4597_f800); write(graphics, 0x4c, 0x4597_f800)
        write(graphics, 0x60, 0); write(graphics, 0x800, 0)
        for _ in 0..<3 { write(graphics, 0x800, 0x3204_c4c1) }
        XCTAssertEqual(row(graphics, 20, 10...15), [UInt8](repeating: 0x55, count: 6))
        XCTAssertEqual(graphics.patternColumnX, 13)
        write(graphics, 0x800, 0x3204_c0c1)
        XCTAssertEqual(row(graphics, 20, 10...15), [0x55, 0x55, 0x55, 0xff, 0x55, 0x55])
        XCTAssertEqual(graphics.patternColumnX, 14)
    }

    func testLineZPatternContinuationRestartAndOpaqueBackground() {
        for xMajor in [true, false] {
            let graphics = LightEntryGraphics()
            let axis: UInt32 = xMajor ? 0x40 : 0
            for step in 0..<6 { graphics.plot(10 + (xMajor ? step : 0), 20 + (xMajor ? 0 : step), 9) }
            write(graphics, 0x0c, 10); write(graphics, 0x1c, 20)
            write(graphics, 0x84, 15); write(graphics, 0x88, 25)
            write(graphics, 0x38, 7); write(graphics, 0x5c, 3)
            write(graphics, 0x60, 0xa000_0000); write(graphics, 0x800, 0)
            write(graphics, 0x800, 0x3100_0481 | axis)
            write(graphics, 0x800, 0x3100_0481 | axis)
            write(graphics, 0x800, 0x3100_0481 | axis)
            write(graphics, 0x800, 0x3180_0481 | axis)
            // Without ZCONTINUE the next command restarts at the high bit.
            write(graphics, 0x800, 0x3000_0481 | axis)
            XCTAssertEqual((0..<6).map { graphics.pixel(10 + (xMajor ? $0 : 0), 20 + (xMajor ? 0 : $0)) }, [7, 9, 7, 3, 7, 9])
            XCTAssertEqual(graphics.zPatternBitIndex, 1)
        }
    }

    func testMaskedLinePixelsStillAdvanceSlopeAndShading() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x0c, 10); write(graphics, 0x1c, 20); write(graphics, 0x84, 13)
        write(graphics, 0x38, 1); write(graphics, 0x50, 1 << 11)
        write(graphics, 0x30, 0x4000); write(graphics, 0x60, 0x5000_0000)
        write(graphics, 0x800, 0x3002_0541)
        XCTAssertEqual(graphics.pixel(10, 20), 0)
        XCTAssertEqual(graphics.pixel(11, 20), 2)
        XCTAssertEqual(graphics.pixel(12, 21), 0)
        XCTAssertEqual(graphics.pixel(13, 21), 4)
        XCTAssertEqual(graphics.patternColumnX, 14)
        XCTAssertEqual(graphics.patternRowY, 22)
        XCTAssertEqual(graphics.zPatternBitIndex, 4)
        XCTAssertEqual(graphics.currentColorFixedPoint[0], 5 << 11)
    }



    // MARK: Register behaviour

    func testXStateLoadsColoursMaskOperationAndFlags() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x00, 0x0100_0d29)
        write(graphics, 0x08, 0xf6a5_c3d2)
        XCTAssertEqual(read(graphics, 0x08), 0xf6a5_c3d2)
        XCTAssertEqual(read(graphics, 0x00), 0x61e8_0d29, "logic operation 6 and all four flags; the rest of the command stays")
        XCTAssertEqual(read(graphics, 0x38), 0xd2)
        XCTAssertEqual(read(graphics, 0x3c), 0xd2 << 11)
        XCTAssertEqual(read(graphics, 0x5c), 0xc3)
        XCTAssertEqual(read(graphics, 0x78), 0xa5)
        write(graphics, 0x08, 0x0300_0000)
        XCTAssertEqual(read(graphics, 0x00), 0x3100_0d29)
        // A later command write replaces what xstate put there.
        write(graphics, 0x00, 0x0000_0121)
        XCTAssertEqual(read(graphics, 0x00), 0x0000_0121)
    }

    /// Start coordinates move the working position at once; the other
    /// coordinate stays where the last command left it.
    func testStartRegistersMoveOnlyTheirOwnWorkingCoordinate() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x0c, 10); write(graphics, 0x1c, 20)
        write(graphics, 0x84, 12); write(graphics, 0x88, 30)
        write(graphics, 0x38, 1)
        write(graphics, 0x800, 0)
        write(graphics, 0x00, 0x3020_00a9)
        write(graphics, 0x870, 0x0101_0101)
        XCTAssertEqual(graphics.patternColumnX, 10)
        XCTAssertEqual(graphics.patternRowY, 21)
        write(graphics, 0x1c, 25)
        XCTAssertEqual(graphics.patternColumnX, 10)
        XCTAssertEqual(graphics.patternRowY, 25)
        write(graphics, 0x0c, 11)
        XCTAssertEqual(graphics.patternColumnX, 11)
        XCTAssertEqual(graphics.patternRowY, 25)
        XCTAssertEqual(read(graphics, 0x2c), 11, "xsave follows x start")
    }

    /// xywin moves the drawing origin; 0x800 in each half means no offset.
    func testWindowOffsetIsBiasedByTwoThousandFortyEight() {
        let graphics = LightEntryGraphics()
        _ = graphics.writeRegister(offset: 0x003f_47fc, byteCount: 4, value: 0x0864_0832)
        write(graphics, 0x38, 3)
        write(graphics, 0x0c, 1); write(graphics, 0x84, 2); write(graphics, 0x1c, 4)
        write(graphics, 0x800, 0x3000_0121)
        XCTAssertEqual(row(graphics, 54, 100...103), [0, 3, 3, 0])
        XCTAssertEqual(graphics.frameBuffer.filter { $0 != 0 }.count, 2)
    }
}
