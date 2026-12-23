import XCTest
@testable import XIRI

/// The X server's two-dimensional commands on the GR2 model. Expectations
/// follow the documented command formats (see
/// ExpressGraphicsWindowSystemCommandInterpreter.swift), not a real board.
final class ExpressGraphicsWindowSystemTests: XCTestCase {
    private var graphics = ExpressGraphics()
    private var bus = PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20)
    private var faults = [PhysicalBusFault]()

    override func setUpWithError() throws {
        graphics = ExpressGraphics()
        bus = PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20)
        bus.attachDevice(graphics, physicalStart: ExpressGraphics.physicalAddress,
                         length: ExpressGraphics.graphicsSlotLength, name: "GR2 window system")
        faults = []
        bus.busFaultObserver = { [unowned self] in faults.append($0) }
        // The kernel's start: unstall, then the start argument.
        try bus.writeWord(0x1f06_a078, 0)
        try bus.writeWord(0x1f04_077c, 1)
        try send(300, [0])
    }

    /// First word at the command's FIFO address, the others at the data word.
    private func send(_ command: UInt32, _ words: [UInt32]) throws {
        try bus.writeWord(0x1f04_0000 + command * 4, words[0])
        for word in words.dropFirst() { try bus.writeWord(0x1f04_077c, word) }
    }

    private func data(_ words: [Int32]) throws {
        for word in words { try bus.writeWord(0x1f04_077c, UInt32(bitPattern: word)) }
    }

    /// Mode, auxiliary mask and raster operation as the driver sends them
    /// before every primitive.
    private func select(mode: UInt32, auxiliaryMask: UInt32 = 0, foreground: UInt32, planeMask: UInt32,
                        rasterOperation: UInt32 = 3, flag: UInt32 = 0) throws {
        try send(331, [mode])
        try send(309, [auxiliaryMask])
        try send(332, [foreground, planeMask, rasterOperation, flag])
    }

    private func fill(_ boxes: [[Int32]]) throws {
        try send(304, [0])
        for box in boxes { try data(box) }
        try send(490, [0])
    }

    private func pixel(_ x: Int, _ y: Int) -> UInt32 { graphics.frameBuffer.pixelWord(x: x, topDownY: y) }

    private var changedPixelCount: Int { graphics.frameBuffer.pixelWords.filter { $0 != 0 }.count }

    func testSolidRectanglesUseTopDownExclusiveBoxesPlaneMaskAndRasterOperation() throws {
        try select(mode: 0x1004, foreground: 0x123456, planeMask: 0xffffff)
        try fill([[10, 20, 13, 22], [0, 0, 1, 1]])
        for y in 18...23 {
            for x in 8...14 {
                XCTAssertEqual(pixel(x, y), (10...12).contains(x) && (20...21).contains(y) ? 0x123456 : 0, "(\(x), \(y))")
            }
        }
        XCTAssertEqual(pixel(0, 0), 0x123456)
        // Row 0 of the window system is the top scanline: the last frame buffer row.
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 0, y: 1023), 0x123456)
        XCTAssertEqual(changedPixelCount, 7)
        // Exclusive or through a plane mask.
        try select(mode: 0x1004, foreground: 0xff, planeMask: 0x0f0f0f, rasterOperation: 6)
        try fill([[10, 20, 11, 21]])
        XCTAssertEqual(pixel(10, 20), 0x123459)
        XCTAssertEqual(pixel(11, 20), 0x123456)
        // Invert, set and clear inside the mask only.
        try select(mode: 0x1004, foreground: 0, planeMask: 0x0000ff, rasterOperation: 10)
        try fill([[11, 20, 12, 21]])
        XCTAssertEqual(pixel(11, 20), 0x1234a9)
        try select(mode: 0x1004, foreground: 0, planeMask: 0x00ff00, rasterOperation: 15)
        try fill([[11, 20, 12, 21]])
        XCTAssertEqual(pixel(11, 20), 0x12ffa9)
        try select(mode: 0x1004, foreground: 0xffffff, planeMask: 0xff0000, rasterOperation: 0)
        try fill([[11, 20, 12, 21]])
        XCTAssertEqual(pixel(11, 20), 0x00ffa9)
        // Boxes are clipped to the screen; empty and inverted boxes draw nothing.
        try select(mode: 0x1004, foreground: 0x77, planeMask: 0xffffff)
        try fill([[-5, -5, 2, 2], [1279, 1023, 2000, 2000], [50, 50, 50, 60], [60, 60, 55, 70]])
        XCTAssertEqual(pixel(1, 1), 0x77)
        XCTAssertEqual(pixel(1279, 1023), 0x77)
        XCTAssertEqual(pixel(2, 2), 0)
        XCTAssertEqual(changedPixelCount, 7 - 1 + 4 + 1)
        XCTAssertTrue(faults.isEmpty)
    }

    func testModeSelectsOverlayPopupClippingAndTwelveBitPlanes() throws {
        try select(mode: 0x1004, foreground: 0xabcdef, planeMask: 0xffffff)
        try fill([[0, 0, 4, 1]])
        // Four overlay planes, bits 27...24, through the auxiliary mask.
        try select(mode: 8, auxiliaryMask: 0xf, foreground: 5, planeMask: 0xffffff)
        try fill([[0, 0, 4, 1]])
        XCTAssertEqual(pixel(0, 0), 0x05ab_cdef)
        try select(mode: 8, auxiliaryMask: 0x3, foreground: 0xf, planeMask: 0)
        try fill([[0, 0, 1, 1]])
        XCTAssertEqual(pixel(0, 0), 0x07ab_cdef)
        // Two popup planes, bits 27...26, or two overlay planes, bits 25...24.
        try select(mode: 0xb, auxiliaryMask: 0xc, foreground: 2, planeMask: 0)
        try fill([[0, 0, 1, 1]])
        XCTAssertEqual(pixel(0, 0), 0x0bab_cdef)
        try select(mode: 0xb, auxiliaryMask: 0x3, foreground: 0, planeMask: 0)
        try fill([[0, 0, 1, 1]])
        XCTAssertEqual(pixel(0, 0), 0x08ab_cdef)
        // Clipping-ID planes, bits 31...28, whatever the mode; 0 switches back.
        try send(336, [3 << 8 | 0xf000])
        try fill([[1, 0, 2, 1]])
        XCTAssertEqual(pixel(1, 0), 0x35ab_cdef)
        try send(336, [0])
        try select(mode: 0x1004, foreground: 0x000001, planeMask: 0xffffff)
        try fill([[1, 0, 2, 1]])
        XCTAssertEqual(pixel(1, 0), 0x3500_0001)
        // Twelve-bit colour: the flag's bit 3 names the second buffer.
        try select(mode: 0x1002, foreground: 0xabc, planeMask: 0xfff)
        try fill([[2, 0, 3, 1]])
        XCTAssertEqual(pixel(2, 0), 0x05ab_cabc)
        try select(mode: 0x1002, foreground: 0x123, planeMask: 0xfff, flag: 8)
        try fill([[2, 0, 3, 1]])
        XCTAssertEqual(pixel(2, 0), 0x0512_3abc)
        XCTAssertTrue(faults.isEmpty)
    }

    func testSpansPointsAndLinesWithPaddingEndPointsAndClipBox() throws {
        try select(mode: 0x1009, foreground: 0x21, planeMask: 0xff)
        // Spans: left x, y, width; a point off the screen is padding.
        try send(305, [0])
        try data([100, 3, 5, 1280, 1024, 1, 1278, 4, 10])
        try send(490, [0])
        XCTAssertEqual((99...105).map { pixel($0, 3) }, [0, 0x21, 0x21, 0x21, 0x21, 0x21, 0])
        XCTAssertEqual(pixel(1278, 4), 0x21)
        XCTAssertEqual(pixel(1279, 4), 0x21)
        XCTAssertEqual(changedPixelCount, 7)
        // Segments draw both end points; the other form stops before the last.
        try send(345, [0])
        try data([5, 5, 8, 5, 1280, 1024, 1280, 1024, 0, 10, 3, 13])
        try send(301, [0])
        try data([5, 7, 8, 7, 1280, 0, 1280, 0, 9, 9, 9, 6])
        try send(490, [0])
        XCTAssertEqual((4...9).map { pixel($0, 5) }, [0, 0x21, 0x21, 0x21, 0x21, 0])
        XCTAssertEqual((4...8).map { pixel($0, 7) }, [0, 0x21, 0x21, 0x21, 0])
        XCTAssertEqual((0...3).map { pixel($0, 10 + $0) }, [0x21, 0x21, 0x21, 0x21])
        XCTAssertEqual((5...10).map { pixel(9, $0) }, [0, 0, 0x21, 0x21, 0x21, 0])
        XCTAssertEqual(changedPixelCount, 7 + 4 + 3 + 4 + 3)
        // Connected lines draw every joint once and not the final point.
        try send(302, [0])
        try data([20, 20, 23, 20, 23, 23, 1280, 1024, 40, 40, 41, 40])
        try send(490, [0])
        XCTAssertEqual((19...24).map { pixel($0, 20) }, [0, 0x21, 0x21, 0x21, 0x21, 0])
        XCTAssertEqual((21...24).map { pixel(23, $0) }, [0x21, 0x21, 0, 0])
        XCTAssertEqual(pixel(40, 40), 0x21)
        XCTAssertEqual(pixel(41, 40), 0)
        // Points, and the inclusive clip box for lines and points.
        try send(328, [0xa])
        try send(330, [21, 22, 0, 1023])
        try send(353, [0])
        try data([21, 60, 30, 60, 1280, 1024])
        try send(345, [0])
        try data([20, 62, 25, 62])
        try send(490, [0])
        XCTAssertEqual(pixel(21, 60), 0x21)
        XCTAssertEqual(pixel(30, 60), 0)
        XCTAssertEqual((20...25).map { pixel($0, 62) }, [0, 0x21, 0x21, 0, 0, 0])
        // A new start of drawing opens the clip box again.
        try send(300, [0])
        try send(353, [0])
        try data([30, 60])
        try send(490, [0])
        XCTAssertEqual(pixel(30, 60), 0x21)
        XCTAssertTrue(faults.isEmpty)
    }

    func testShortPointListsAndSegmentsOfLargerBoards() throws {
        try select(mode: 0x1009, foreground: 0x21, planeMask: 0xff)
        try send(303, [0])
        try data([7, 8, 9, 10, 1280, 1024])
        try send(355, [0])
        try data([20, 5, 23, 5])
        try send(356, [0])
        try data([20, 6, 23, 6])
        try send(490, [0])
        XCTAssertEqual([pixel(7, 8), pixel(9, 10)], [0x21, 0x21])
        XCTAssertEqual((19...24).map { pixel($0, 5) }, [0, 0x21, 0x21, 0x21, 0, 0])
        XCTAssertEqual((19...24).map { pixel($0, 6) }, [0, 0x21, 0x21, 0x21, 0x21, 0])
        XCTAssertEqual(changedPixelCount, 2 + 3 + 4)
        XCTAssertTrue(faults.isEmpty)
    }

    /// Halfway between two pixels a line steps sideways, in every direction.
    func testLinesStepAtTheHalfwayPoint() throws {
        try select(mode: 0x1009, foreground: 0x21, planeMask: 0xff)
        for (signX, signY) in [(1, 1), (1, -1), (-1, 1), (-1, -1)] as [(Int32, Int32)] {
            try send(300, [0])
            try fillEverything(0)
            try send(345, [0])
            try data([50, 50, 50 + 4 * signX, 50 + 2 * signY, 80, 80, 80 + 2 * signX, 80 + 4 * signY])
            try send(490, [0])
            for (step, side) in [(0, 0), (1, 1), (2, 1), (3, 2), (4, 2)] {
                XCTAssertEqual(pixel(50 + step * Int(signX), 50 + side * Int(signY)), 0x21)
                XCTAssertEqual(pixel(80 + side * Int(signX), 80 + step * Int(signY)), 0x21)
            }
            XCTAssertEqual(changedPixelCount, 10)
        }
    }

    private func fillEverything(_ color: UInt32) throws {
        try select(mode: 0x1009, foreground: color, planeMask: 0xff)
        try fill([[0, 0, 1280, 1024]])
        try select(mode: 0x1009, foreground: 0x21, planeMask: 0xff)
    }

    /// The driver cuts a line at the edge of a window and sends the rest with
    /// the error term there, reckoned as in its expSegmentSS. Together the
    /// pieces are the whole line.
    func testAClippedLineIsTheRestOfTheWholeOne() throws {
        for (dx, dy) in [(37, 14), (-37, 14), (14, -37), (-20, -10), (30, 30), (25, 0), (0, -25), (40, 1)] {
            let longer = max(abs(dx), abs(dy)), shorter = min(abs(dx), abs(dy)), isWide = abs(dx) > abs(dy)
            try fillEverything(0)
            try send(345, [0])
            try data([200, 300, Int32(200 + dx), Int32(300 + dy)])
            try send(490, [0])
            let whole = graphics.frameBuffer.pixelWords
            for cut in [1, 2, 9, longer / 2, longer] {
                let side = (2 * cut * shorter + longer) / (2 * longer)
                let x = 200 + (isWide ? cut : side) * dx.signum(), y = 300 + (isWide ? side : cut) * dy.signum()
                let error = longer + side * 2 * longer - cut * 2 * shorter
                try fillEverything(0)
                try send(307, [0])
                try data([200, 300, longer, dx, dy, cut, x, y, error, dx, dy, longer + 1 - cut, 0, 0, 0, 0, 0, 0].map { Int32($0) })
                try send(490, [0])
                XCTAssertEqual(graphics.frameBuffer.pixelWords, whole, "\(dx), \(dy) cut at \(cut)")
            }
        }
        XCTAssertTrue(faults.isEmpty)
    }

    func testDashesStartInTheLowestBitAndStopBeforeTheLastPoint() throws {
        try select(mode: 0x1009, foreground: 0x21, planeMask: 0xff)
        try send(354, [0])
        // To the right, upwards, and at a slant over the end of the pattern.
        try data([0x0007, 100, 10, 120, 10, 0x000d, 200, 50, 200, 46, 0x8001, 300, 100, 318, 109, 0xffff, 0, 0, 0, 0])
        try send(490, [0])
        XCTAssertEqual((0...20).filter { pixel(100 + $0, 10) != 0 }, [0, 1, 2, 16, 17, 18])
        XCTAssertEqual((0...4).filter { pixel(200, 50 - $0) != 0 }, [0, 2, 3])
        XCTAssertEqual([pixel(300, 100), pixel(315, 108), pixel(316, 108)], [0x21, 0x21, 0x21])
        XCTAssertEqual(changedPixelCount, 6 + 3 + 3)
        XCTAssertTrue(faults.isEmpty)
    }

    func testBitmapsDrawSetBitsInTheSetBitColour() throws {
        try select(mode: 0x1009, foreground: 0x55, planeMask: 0xff)
        try send(312, [7])
        // Up to sixteen pixels wide: two rows a word, the first in the high half.
        try send(349, [100, 50, 8, 3, 0x8100_4200, 0xff00_0000, 0, 0])
        let expectedColumns: [Int: Set<Int>] = [50: [100, 107], 51: [101, 106], 52: Set(100...107)]
        for y in 49...53 {
            for x in 98...109 {
                XCTAssertEqual(pixel(x, y), expectedColumns[y]?.contains(x) == true ? 7 : 0, "(\(x), \(y))")
            }
        }
        // Up to thirty-two: a row a word. Bits beyond the width are not drawn.
        try send(323, [200, 50, 20, 2, 0x8000_1fff, 0x0000_1000, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(pixel(200, 50), 7)
        XCTAssertEqual(pixel(219, 50), 7)
        XCTAssertEqual(pixel(220, 50), 0)
        XCTAssertEqual((200...220).map { pixel($0, 51) }.filter { $0 != 0 }.count, 1)
        XCTAssertEqual(pixel(219, 51), 7)
        // Wider: two words a row.
        try send(351, [300, 50, 40, 1, 0x8000_0001, 0x0100_00ff] + [UInt32](repeating: 0, count: 14))
        XCTAssertEqual((300...345).filter { pixel($0, 50) != 0 }, [300, 331, 339])
        XCTAssertTrue(faults.isEmpty)
        // More rows than the block holds, or wider than sixty-four pixels.
        try send(349, [0, 0, 8, 9, 0xffff_ffff, 0xffff_ffff, 0xffff_ffff, 0xffff_ffff])
        try send(349, [0, 0, 65, 1, 0xffff_ffff, 0xffff_ffff, 0xffff_ffff, 0xffff_ffff])
        XCTAssertEqual(faults.count, 2)
        XCTAssertEqual(pixel(0, 0), 0)
    }

    func testTilesStipplesAndStippledSpansRepeatFromTheirOrigin() throws {
        try select(mode: 0x1009, foreground: 0, planeMask: 0xff)
        // A 2 x 2 tile of eight-bit pixels: one word a row.
        try send(314, [0x40, 2, 2, 2, 0xd022])
        try send(318, [0x0102_0000, 0x0304_0000, 0, 0, 0, 0, 0, 0])
        try send(321, [0, 0, 10, 0, 10, 14, 13])
        XCTAssertEqual((10...14).map { pixel($0, 10) }, [1, 2, 1, 2, 0])
        XCTAssertEqual((10...13).map { pixel($0, 11) }, [3, 4, 3, 4])
        XCTAssertEqual((10...13).map { pixel($0, 12) }, [1, 2, 1, 2])
        XCTAssertEqual(pixel(10, 13), 0)
        // The origin shifts the pattern, also from the right of the box.
        try send(322, [0, 1, 20, 1, 10, 22, 11])
        XCTAssertEqual((20...21).map { pixel($0, 10) }, [4, 3])
        try send(321, [0, 25, 20, 17, 12, 22, 13])
        XCTAssertEqual((20...21).map { pixel($0, 12) }, [4, 3])
        // Every write to a tile data word adds a tile word.
        try send(314, [0x40, 2, 1, 2, 0xd022])
        try bus.writeWord(0x1f04_0000 + 318 * 4, 0x0908_0000)
        try send(321, [0, 0, 30, 0, 10, 32, 11])
        XCTAssertEqual((30...31).map { pixel($0, 10) }, [9, 8])
        // A one-bit stipple, 4 x 2: set bits in one colour, clear bits in the
        // other only when the opaque flag is set.
        try send(314, [8, 4, 2, 3, 0xd022])
        try send(318, [0xa000_0000, 0x5000_0000, 0, 0, 0, 0, 0, 0])
        try send(312, [9])
        try send(311, [2])
        try send(313, [1])
        try send(320, [0, 0, 50, 0, 60, 54, 62])
        XCTAssertEqual((50...54).map { pixel($0, 60) }, [9, 2, 9, 2, 0])
        XCTAssertEqual((50...53).map { pixel($0, 61) }, [2, 9, 2, 9])
        try send(313, [0])
        try send(348, [0, 0, 60, 0, 60, 64, 61])
        XCTAssertEqual((60...63).map { pixel($0, 60) }, [9, 0, 9, 0])
        try send(321, [0, 0, 70, 0, 60, 72, 61])
        XCTAssertEqual((70...71).map { pixel($0, 60) }, [9, 0])
        // Stippled spans: the pattern starts at the span and repeats.
        try send(346, [0])
        try data([200, 5, 40, Int32(bitPattern: 0x8000_0001)])
        try send(313, [1])
        try send(347, [0])
        try data([200, 6, 3, Int32(bitPattern: 0x4000_0000)])
        try send(490, [0])
        XCTAssertEqual((199...241).filter { pixel($0, 5) != 0 }, [200, 231, 232])
        XCTAssertEqual((199...203).map { pixel($0, 6) }, [0, 2, 9, 2, 0])
        XCTAssertTrue(faults.isEmpty)
        // A stippled box needs a stipple; a tile needs a size.
        try send(314, [0x40, 2, 2, 2, 0xd022])
        try send(320, [0, 0, 0, 0, 0, 5, 5])
        try send(314, [0x40, 0, 2, 2, 0xd022])
        try send(314, [0x40, 2, 2, 4, 0xd022])
        XCTAssertEqual(faults.count, 3)
        XCTAssertEqual(pixel(0, 0), 0)
    }

    func testImagesFromFIFOWordsWithSkipFormatAndPadding() throws {
        try select(mode: 0x1009, foreground: 0, planeMask: 0xff)
        // Left x; top y, width, rows, words a row, format 2 (four pixels a
        // word), one pixel skipped; two rows; padding.
        try send(342, [300, 10, 5, 2, 2, 2, 1,
                       0xaa01_0203, 0x0405_bb00, 0xcc0a_0b0c, 0x0d0e_dd00, 0xdead_beef, 0xdead_beef])
        try send(490, [0])
        XCTAssertEqual((299...305).map { pixel($0, 10) }, [0, 1, 2, 3, 4, 5, 0])
        XCTAssertEqual((300...304).map { pixel($0, 11) }, [0x0a, 0x0b, 0x0c, 0x0d, 0x0e])
        XCTAssertEqual(changedPixelCount, 10)
        // One pixel a word into all twenty-four planes; sixteen-bit pixels.
        try select(mode: 0x1004, foreground: 0, planeMask: 0xffffff)
        try send(343, [400, 10, 2, 1, 2, 0, 0, 0x0011_2233, 0xff44_5566])
        try send(342, [410, 10, 3, 1, 2, 1, 0, 0x1234_5678, 0x9abc_0000])
        try send(490, [0])
        XCTAssertEqual((400...401).map { pixel($0, 10) }, [0x112233, 0x445566])
        XCTAssertEqual((410...412).map { pixel($0, 10) }, [0x1234, 0x5678, 0x9abc])
        // Twelve-bit windows take the high half of every component.
        try select(mode: 0x1002, foreground: 0, planeMask: 0xfff)
        try send(342, [420, 10, 1, 1, 1, 0, 0, 0x00c0_b0a0])
        try send(490, [0])
        XCTAssertEqual(pixel(420, 10), 0xcba)
        XCTAssertTrue(faults.isEmpty)
        // A malformed header draws nothing, and its words are refused.
        try send(342, [0, 0, 5, 1, 0, 2, 0])
        try bus.writeWord(0x1f04_077c, 0xffff_ffff)
        try send(342, [0, 0, 2000, 1, 1, 2, 0])
        try send(342, [0, 0, 5, 1, 2, 3, 0])
        XCTAssertEqual(faults.count, 4)
        XCTAssertEqual(pixel(0, 0), 0)
    }

    func testRectangleCopyMovesTheSelectedPlanesAndSurvivesOverlap() throws {
        try select(mode: 0x1004, foreground: 0, planeMask: 0xffffff)
        try send(342, [50, 10, 3, 2, 3, 0, 0, 0x110001, 0x220002, 0x330003, 0x440004, 0x550005, 0x660006])
        try send(490, [0])
        // Pitch; chunk, source x and y, width, height, destination x and y.
        try send(340, [1, 0x1300, 50, 10, 3, 2, 51, 11])
        XCTAssertEqual((51...53).map { pixel($0, 11) }, [0x110001, 0x220002, 0x330003])
        XCTAssertEqual((51...53).map { pixel($0, 12) }, [0x440004, 0x550005, 0x660006])
        XCTAssertEqual(pixel(50, 10), 0x110001)
        // Only the planes of the mask move.
        try select(mode: 0x1004, foreground: 0, planeMask: 0x0000ff)
        try send(340, [1, 0x1300, 51, 12, 3, 1, 50, 10])
        XCTAssertEqual((50...52).map { pixel($0, 10) }, [0x110004, 0x220005, 0x330006])
        XCTAssertTrue(faults.isEmpty)
        try send(340, [1, 0x1300, 0, 0, 1281, 1, 0, 0])
        XCTAssertEqual(faults.count, 1)
    }

    func testImageReadbackGoesToSharedMemoryAndRaisesFinishFlagThree() throws {
        try select(mode: 0x1009, foreground: 0, planeMask: 0xff)
        try send(342, [300, 10, 5, 2, 2, 2, 0, 0x0102_0304, 0x0500_0000, 0x0a0b_0c0d, 0x0e00_0000])
        try send(490, [0])
        // Eight-bit pixels, the first of each row in slot 1.
        try send(337, [2, 1])
        try bus.writeWord(0x1f06_b000, 0)
        XCTAssertEqual(try bus.readWord(0x1f06_a040) & 1, 0)
        try send(344, [2, 300, 10, 5, 2])
        XCTAssertEqual(try bus.readWord(0x1f06_a040) & 1, 1)
        XCTAssertEqual(try (0..<4).map { try bus.readWord(0x1f01_b000 + UInt32($0) * 4) },
                       [0x0001_0203, 0x0405_0000, 0x000a_0b0c, 0x0d0e_0000])
        // The overlay planes read back as their own small values.
        try select(mode: 8, auxiliaryMask: 0xf, foreground: 0xd, planeMask: 0)
        try fill([[300, 10, 301, 11]])
        try send(337, [0, 0])
        try send(344, [2, 300, 10, 2, 1])
        XCTAssertEqual(try bus.readWord(0x1f01_b000), 0xd)
        XCTAssertEqual(try bus.readWord(0x1f01_b004), 0)
        // The synchronisation request raises the same flag.
        try bus.writeWord(0x1f06_b000, 0)
        try send(341, [0])
        XCTAssertEqual(try bus.readWord(0x1f06_a040) & 1, 1)
        XCTAssertTrue(faults.isEmpty)
        // More than the staging area holds; undocumented formats.
        try send(344, [1280, 0, 0, 1280, 1024])
        try send(337, [3, 0])
        try send(337, [2, 4])
        XCTAssertEqual(faults.count, 3)
    }

    func testPixelTransfersThroughTheDMADataPortRaiseFinishFlagTwo() throws {
        func finishFlagTwoIsSet() throws -> Bool { try bus.readWord(0x1f06_a040) & 2 != 0 }
        try select(mode: 0x1004, foreground: 0, planeMask: 0xffffff)
        // No transfer announced: the port takes and gives nothing.
        try bus.writeWord(0x1f06_a068, 1)
        XCTAssertThrowsError(try bus.readWord(0x1f06_a068))
        XCTAssertEqual(faults.count, 2)
        faults.removeAll()
        // The kernel's write: left x at the command, then top y, width, rows,
        // words a row, flag and 0 at FIFO word 0; the rows through the port.
        try bus.writeWord(0x1f06_a04c, 0)
        try bus.writeWord(0x1f04_0000 + 327 * 4, 400)
        for word: UInt32 in [100, 3, 2, 3, 0, 0] { try bus.writeWord(0x1f04_0000, word) }
        for word: UInt32 in [0x111111, 0x222222, 0x333333, 0x444444, 0x555555] {
            try bus.writeWord(0x1f06_a068, word)
            XCTAssertFalse(try finishFlagTwoIsSet())
        }
        // Until the last row is in, the FIFO takes neither data nor commands.
        try bus.writeWord(0x1f04_077c, 0)
        try send(331, [8])
        XCTAssertEqual(faults.count, 2)
        faults.removeAll()
        try bus.writeWord(0x1f06_a068, 0x666666)
        XCTAssertTrue(try finishFlagTwoIsSet())
        XCTAssertEqual((400...402).map { pixel($0, 100) }, [0x111111, 0x222222, 0x333333])
        XCTAssertEqual((400...402).map { pixel($0, 101) }, [0x444444, 0x555555, 0x666666])
        try bus.writeWord(0x1f06_a068, 0)
        XCTAssertEqual(faults.count, 1)
        faults.removeAll()
        // Eight pixels in two words are eight-bit pixels.
        try bus.writeWord(0x1f06_a04c, 0)
        try bus.writeWord(0x1f04_0000 + 327 * 4, 500)
        for word: UInt32 in [100, 8, 1, 2, 0, 0] { try bus.writeWord(0x1f04_0000, word) }
        try bus.writeWord(0x1f06_a068, 0x0102_0304)
        try bus.writeWord(0x1f06_a068, 0x0506_0708)
        XCTAssertTrue(try finishFlagTwoIsSet())
        XCTAssertEqual((500...507).map { pixel($0, 100) }, [1, 2, 3, 4, 5, 6, 7, 8])
        // A transfer of no rows completes at once.
        try bus.writeWord(0x1f06_a04c, 0)
        try bus.writeWord(0x1f04_0000 + 327 * 4, 0)
        for word: UInt32 in [0, 4, 0, 4, 0, 0] { try bus.writeWord(0x1f04_0000, word) }
        XCTAssertTrue(try finishFlagTwoIsSet())
        // The read: the same header, then the rows come out of the port.
        try send(337, [0, 0])
        try bus.writeWord(0x1f06_a04c, 0)
        try bus.writeWord(0x1f04_0000 + 338 * 4, 400)
        for word: UInt32 in [100, 3, 2, 3, 0, 0] { try bus.writeWord(0x1f04_0000, word) }
        XCTAssertFalse(try finishFlagTwoIsSet())
        XCTAssertEqual(try (0..<5).map { _ in try bus.readWord(0x1f06_a068) },
                       [0x111111, 0x222222, 0x333333, 0x444444, 0x555555])
        XCTAssertFalse(try finishFlagTwoIsSet())
        XCTAssertEqual(try bus.readWord(0x1f06_a068), 0x666666)
        XCTAssertTrue(try finishFlagTwoIsSet())
        XCTAssertTrue(faults.isEmpty)
        XCTAssertThrowsError(try bus.readWord(0x1f06_a068))
    }

    func testCommandSequencingAcrossInterpretersAndUndocumentedValues() throws {
        try select(mode: 0x1009, foreground: 3, planeMask: 0xff)
        // A fixed command must have its arguments before the next command.
        try bus.writeWord(0x1f04_0000 + 332 * 4, 4)
        try send(331, [8])
        XCTAssertEqual(faults.count, 1)
        for word: UInt32 in [0xff, 3, 0] { try bus.writeWord(0x1f04_077c, word) }
        XCTAssertEqual(graphics.windowSystemCommandInterpreter.foregroundPixel, 4)
        XCTAssertEqual(graphics.windowSystemCommandInterpreter.planeGroupMode, 0x1009)
        // An undocumented raster operation number.
        try send(332, [1, 0xff, 16, 0])
        XCTAssertEqual(faults.count, 2)
        XCTAssertEqual(graphics.windowSystemCommandInterpreter.foregroundPixel, 4)
        faults.removeAll()
        // A kernel request ends a record stream: later data is no box.
        try send(304, [0])
        try data([0, 0, 2, 1])
        try bus.writeWord(0x1f06_a04c, 0)
        try send(486, [1])
        XCTAssertEqual(try bus.readWord(0x1f06_a040) & 2, 2)
        try data([5, 5, 7, 6])
        XCTAssertEqual(faults.count, 4)
        XCTAssertEqual(changedPixelCount, 2)
        faults.removeAll()
        // So does a text console command; both command sets stay usable.
        try send(304, [0])
        try send(402, [9])
        try send(405, [0, 0, 0, 0])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 0, y: 0), 9)
        try data([5, 5, 7, 6])
        XCTAssertEqual(faults.count, 4)
        faults.removeAll()
        // The dashed line without length the X server sends at its start.
        let pixelsBefore = graphics.frameBuffer.pixelWords
        try send(354, [0, 0xffff, 0, 0, 0, 0])
        XCTAssertEqual(graphics.frameBuffer.pixelWords, pixelsBefore)
        // Unassigned command words.
        for command: UInt32 in [306, 310, 329, 333, 339, 358] { try send(command, [0]) }
        XCTAssertEqual(faults.count, 6)
    }

    func testWindowSystemPixelsReachTheScreenThroughTheirDisplayMode() throws {
        // Video on, identity ramps, read masks open.
        try bus.writeByte(0x1f06_c004, 1)
        try bus.writeByte(0x1f06_c058, 0x0c)
        for channel: UInt32 in [0x1f06_c0a0, 0x1f06_c0c0, 0x1f06_c0e0] {
            try bus.writeByte(channel, 0)
            for level in 0...255 { try bus.writeByte(channel + 4, UInt8(level)) }
            try bus.writeByte(channel, 4)
            try bus.writeByte(channel + 8, 0xff)
        }
        // Display ID 0: all twenty-four planes as red, green and blue.
        try bus.writeByte(0x1f06_c1b4, 0)
        try bus.writeByte(0x1f06_c1b0, 0)
        try bus.writeWord(0x1f06_c1a4, 0x07f1_0800)
        // Red is the low byte of a pixel, blue the high one.
        try select(mode: 0x1004, foreground: 0x0000ff, planeMask: 0xffffff)
        try fill([[0, 0, 1280, 1]])
        try select(mode: 0x1004, foreground: 0x804020, planeMask: 0xffffff)
        try fill([[0, 1, 1280, 2]])
        let pixels = graphics.renderTrueColorPixels()
        XCTAssertEqual(pixels[0], 0xffff_0000)
        XCTAssertEqual(pixels[1279], 0xffff_0000)
        XCTAssertEqual(pixels[1280], 0xff20_4080)
        XCTAssertEqual(pixels[2 * 1280], 0xff00_0000)
        XCTAssertTrue(faults.isEmpty)
    }
}
