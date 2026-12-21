import XCTest
@testable import XIRI

/// What IRIS GL (libgl.so for the LG1) asks of the REX, replaying register
/// traffic of the "bongo" demo: biased floats in the fixed-point registers,
/// shaded and dithered RGB spans, z pattern masks and double buffering.
final class REXShadingTests: XCTestCase {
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

    /// The GL stores `value + 4096` (colours: + 4608) as an IEEE float; the
    /// mantissa is then the fixed-point number the register keeps.
    func biased(_ value: Float, bias: Float = 4096) -> UInt32 {
        (value < 0 ? value - bias : value + bias).bitPattern
    }

    func testBiasedFloatsLandAsFixedPoint() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x3c, 0x4597_f800)
        XCTAssertEqual(read(graphics, 0x3c), 0x7f800)
        XCTAssertEqual(read(graphics, 0x38), 255)
        write(graphics, 0x44, biased(26.5625, bias: 4608))
        XCTAssertEqual(read(graphics, 0x44), 0x0d480)
        write(graphics, 0x10, 0x45c0_0000)
        XCTAssertEqual(read(graphics, 0x0c), 0x800)
        write(graphics, 0x28, 0x45c3_1800)
        XCTAssertEqual(read(graphics, 0x88), 0x863)
        write(graphics, 0x54, 0xc581_5400)
        XCTAssertEqual(read(graphics, 0x54), 0x1e_ac00, "a negative slope is stored in two's complement")
        write(graphics, 0x58, 0x4580_6a40)
        XCTAssertEqual(read(graphics, 0x58), 0x6a40)
    }

    /// The window clear: coordinates carry a 0x800 bias, xywin the window
    /// origin, a screen mask the window rectangle.
    func testWindowClearThroughBiasedCoordinatesAndWindowOrigin() {
        let graphics = LightEntryGraphics()
        for index in 0..<(width * 768) where index % 7 == 0 { graphics.plot(index % width, index / width, 0x55) }
        _ = graphics.writeRegister(offset: 0x003f_47fc, byteCount: 4, value: 0x0019_0019)
        write(graphics, 0x7c, 0x007c_0019); write(graphics, 0x80, 0x007c_0019)
        _ = graphics.writeRegister(offset: 0x003f_47a8, byteCount: 4, value: 0x2000_0ff1)
        write(graphics, 0x04, 0x2c2)
        for register: UInt32 in [0x3c, 0x44, 0x4c] { write(graphics, register, 0x4590_0000) }
        write(graphics, 0x20, 0x45c0_0000); write(graphics, 0x28, 0x45c3_1800)
        write(graphics, 0x10, 0x45c0_0000); write(graphics, 0x18, 0x45c3_1800)
        write(graphics, 0x800, 0x3004_c329)
        for y in 0..<150 {
            for x in 0..<150 {
                let inside = (25...124).contains(x) && (25...124).contains(y)
                let expected: UInt8 = inside ? 0 : ((y * width + x) % 7 == 0 ? 0x55 : 0)
                if graphics.pixel(x, y) != expected { return XCTFail("pixel \(x),\(y) is \(graphics.pixel(x, y))") }
            }
        }
    }

    /// SHADE adds the slope registers after every pixel.
    func testShadedColourIndexSpan() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x3c, biased(10, bias: 4608))
        write(graphics, 0x50, biased(1.5))
        write(graphics, 0x0c, 0); write(graphics, 0x84, 7); write(graphics, 0x1c, 0)
        write(graphics, 0x800, 0x3002_0121)
        XCTAssertEqual(row(graphics, 0, 0...8), [10, 11, 13, 14, 16, 17, 19, 20, 0])
        XCTAssertEqual(read(graphics, 0x38), 10, "the colour register itself is not consumed")
        // Downwards, continuing where the last span stopped with SHADECONTINUE.
        write(graphics, 0x50, biased(-2))
        write(graphics, 0x1c, 1)
        write(graphics, 0x800, 0x3012_0121)
        XCTAssertEqual(row(graphics, 1, 0...7), [22, 20, 18, 16, 14, 12, 10, 8])
    }
    /// Captured tour spans: the rounded left edge is beyond the right edge.
    /// LRQPOLY must not turn these empty spans into right-to-left writes.
    func testTourEmptyPolygonSpansPreservePixels() {
        let graphics = LightEntryGraphics()
        graphics.frameBufferStorage = [UInt8](repeating: 0x55, count: width * 768)
        write(graphics, 0x47fc, 0)
        for register: UInt32 in [0x3c, 0x44, 0x4c] { write(graphics, register, 0x4590_f800) }
        write(graphics, 0x00, 0x3204_c121)
        let spans: [(UInt32, UInt32, UInt32)] = [
            (0xa4f, 0x45db_03d9, 0xb61),
            (0xa50, 0x45da_ffb3, 0xb60),
            (0xa51, 0x45da_fb8d, 0xb60)
        ]
        for (y, right, left) in spans {
            write(graphics, 0x1c, y)
            write(graphics, 0x18, right)
            write(graphics, 0x80c, left)
        }
        XCTAssertEqual(graphics.frameBufferStorage.filter { $0 != 0x55 }.count, 0)
    }

    func testPolygonSpansDrawForwardIncludingSinglePixelButOrdinarySpansCanReverse() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x38, 10); write(graphics, 0x50, biased(1))
        write(graphics, 0x0c, 2); write(graphics, 0x18, biased(4.75))
        write(graphics, 0x800, 0x3202_0121)
        XCTAssertEqual(row(graphics, 0, 0...6), [0, 0, 10, 11, 12, 0, 0])
        write(graphics, 0x1c, 1); write(graphics, 0x0c, 4)
        write(graphics, 0x800, 0x3202_0121)
        XCTAssertEqual(row(graphics, 1, 0...6), [0, 0, 0, 0, 10, 0, 0])
        write(graphics, 0x1c, 2); write(graphics, 0x84, 2)
        write(graphics, 0x800, 0x3002_0121)
        XCTAssertEqual(row(graphics, 2, 0...6), [0, 0, 12, 11, 10, 0, 0])
    }

    func testEmptyPolygonContinuationDoesNotConsumePatternOrShade() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x38, 10); write(graphics, 0x50, biased(1))
        write(graphics, 0x0c, 4); write(graphics, 0x18, biased(3.75))
        write(graphics, 0x60, 0xa000_0000)
        write(graphics, 0x800, 0x3202_0531)
        XCTAssertEqual(row(graphics, 0, 0...8), [UInt8](repeating: 0, count: 9))
        XCTAssertEqual(graphics.currentXFixedPoint, 4 << 15)
        XCTAssertEqual(graphics.currentColorFixedPoint[0], 10 << 11)
        XCTAssertEqual(graphics.zPatternBitIndex, 0)
        write(graphics, 0x84, 6)
        write(graphics, 0x800, 0x3312_05b1)
        XCTAssertEqual(row(graphics, 0, 0...8), [0, 0, 0, 0, 10, 0, 12, 0, 0])
        XCTAssertEqual(graphics.currentXFixedPoint, 7 << 15)
        XCTAssertEqual(graphics.zPatternBitIndex, 3)
    }



    /// Shading past the ends of the range clamps instead of wrapping.
    func testShadedComponentsClamp() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x3c, biased(200, bias: 4608)); write(graphics, 0x50, biased(40))
        write(graphics, 0x44, biased(60, bias: 4608)); write(graphics, 0x54, biased(-40))
        write(graphics, 0x4c, biased(0, bias: 4608)); write(graphics, 0x58, biased(0))
        write(graphics, 0x0c, 0); write(graphics, 0x84, 3); write(graphics, 0x1c, 0)
        write(graphics, 0x800, 0x3002_4121)
        // red 200 240 280 320, green 60 20 -20 -60
        XCTAssertEqual(row(graphics, 0, 0...3), [0xa2, 0xe1, 0xe0, 0xe0])
    }

    /// RGB pixels: red in bits 5-7, blue in 3-4, green in 0-2, as the GL's
    /// colour map expects; without dithering each component rounds. aux1
    /// 0x2c2 is what a single-buffered RGB window (ipaste) runs with.
    func testRGBPackingEightBit() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x04, 0x2c2)
        let cases: [(Float, Float, Float, UInt8)] = [
            (255, 0, 0, 0xe0), (0, 255, 0, 0x07), (0, 0, 255, 0x18), (255, 255, 255, 0xff), (0, 0, 0, 0),
            (36, 73, 85, 0x2a), (300, 0, 0, 0xe0)
        ]
        for (index, entry) in cases.enumerated() {
            write(graphics, 0x3c, biased(entry.0, bias: 4608))
            write(graphics, 0x44, biased(entry.1, bias: 4608))
            write(graphics, 0x4c, biased(entry.2, bias: 4608))
            write(graphics, 0x0c, UInt32(index)); write(graphics, 0x84, UInt32(index)); write(graphics, 0x1c, 0)
            write(graphics, 0x800, 0x3000_4121)
            XCTAssertEqual(graphics.pixel(index, 0), entry.3, "\(entry)")
        }
    }

    /// A double-buffered window has four-bit pixels: red, two bits of green,
    /// blue. Dithering spreads the in-between levels over a 4 x 4 cell.
    func testFourBitRGBAndOrderedDither() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x04, 0x2e6)
        func fill(_ red: Float, _ green: Float, _ blue: Float, command: UInt32) {
            write(graphics, 0x3c, biased(red, bias: 4608))
            write(graphics, 0x44, biased(green, bias: 4608))
            write(graphics, 0x4c, biased(blue, bias: 4608))
            write(graphics, 0x0c, 0); write(graphics, 0x84, 3); write(graphics, 0x1c, 0); write(graphics, 0x88, 3)
            write(graphics, 0x800, command)
        }
        fill(255, 0, 0, command: 0x3000_4329)
        XCTAssertEqual(row(graphics, 0, 0...3), [8, 8, 8, 8])
        fill(0, 170, 255, command: 0x3000_4329)
        XCTAssertEqual(row(graphics, 0, 0...3), [5, 5, 5, 5])
        // Half red: eight of the sixteen pixels of a cell get the red bit.
        fill(127.5, 0, 0, command: 0x3000_c329)
        var redPixels = 0
        for y in 0..<4 { redPixels += row(graphics, y, 0...3).filter { $0 == 8 }.count }
        XCTAssertEqual(redPixels, 8)
        XCTAssertEqual(Set((0..<4).flatMap { row(graphics, $0, 0...3) }), [0, 8])
        // A quarter of full green: every pixel is level 0 or 1 of 3, twelve of them 1.
        fill(0, 63.75, 0, command: 0x3000_c329)
        var greenPixels = 0
        for y in 0..<4 { greenPixels += row(graphics, y, 0...3).filter { $0 == 2 }.count }
        XCTAssertEqual(greenPixels, 12)
        XCTAssertEqual(Set((0..<4).flatMap { row(graphics, $0, 0...3) }), [0, 2])
        // Full intensity does not dither.
        fill(255, 255, 255, command: 0x3000_c329)
        XCTAssertEqual(Set((0..<4).flatMap { row(graphics, $0, 0...3) }), [15])
    }

    /// lrectwrite by programmed I/O: one packed pixel per word, red in the
    /// low byte, converted like a shaded pixel.
    func testPackedHostPixelsInRGBMode() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x04, 0x2c2)
        write(graphics, 0x0c, 0); write(graphics, 0x1c, 0); write(graphics, 0x84, 1); write(graphics, 0x88, 1)
        write(graphics, 0x800, 0)
        write(graphics, 0x00, 0x3024_4089)
        for word: UInt32 in [0x0000_00ff, 0x0000_ff00, 0x00ff_0000, 0x00ff_ffff] { write(graphics, 0x870, word) }
        XCTAssertEqual(row(graphics, 0, 0...2), [0xe0, 0x07, 0])
        XCTAssertEqual(row(graphics, 1, 0...2), [0x18, 0xff, 0])
    }

    /// Z-buffered spans: the GL compares depths itself and hands the REX a
    /// mask of the pixels that passed, repeating every 32 along the span.
    func testZPatternMasksShadedSpan() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x3c, biased(1, bias: 4608))
        write(graphics, 0x50, biased(1))
        write(graphics, 0x00, 0x3002_0521)
        write(graphics, 0x0c, 0); write(graphics, 0x18, biased(39.7))
        write(graphics, 0x1c, 3)
        write(graphics, 0x860, 0x2222_2222)
        let pixels = row(graphics, 3, 0...40)
        for x in 0...39 { XCTAssertEqual(pixels[x], x % 4 == 2 ? UInt8(x + 1) : 0, "column \(x)") }
        XCTAssertEqual(pixels[40], 0)
    }

    /// Double buffering as bongo runs it: aux1 0x2fa draws buffer 1 while
    /// display mode 0x034d shows buffer 0, then 0x2e6 and 0x034f.
    func testDoubleBufferDrawsOneNibbleAndDisplayModeShowsTheOther() {
        let graphics = LightEntryGraphics()
        func configure(_ register: UInt32, _ value: UInt32) {
            _ = graphics.writeRegister(offset: 0x003f_4f90 + register, byteCount: 4, value: UInt64(value))
        }
        func setMode(_ lowByte: UInt32) {   // lightSetDisplayMode(1, 0x0300 | lowByte)
            configure(0x5c, 5); configure(0x60, 0); configure(0x5c, 4); configure(0x60, 2)
            configure(0x5c, 1); configure(0x60, 3); configure(0x60, lowByte)
        }
        // One line table for the whole frame: mode 1 from x = 0.
        configure(0x5c, 5); configure(0x60, 0x20); configure(0x5c, 4); configure(0x60, 0)
        configure(0x5c, 2); for byte: UInt32 in [0, 1, 0, 1] { configure(0x60, byte) }
        configure(0x5c, 5); configure(0x60, 0x09); configure(0x5c, 4); configure(0x60, 0)
        configure(0x5c, 2); for _ in 0..<768 { configure(0x60, 0x20); configure(0x60, 0x00) }
        configure(0x5c, 5); configure(0x60, 0); configure(0x5c, 4); configure(0x60, 0x40)
        configure(0x5c, 0); for byte: UInt32 in [0x09, 0x00, 0x0f, 0x00] { configure(0x60, byte) }
        for index in 0..<16 { graphics.palette[0x340 + index] = UInt32(index) * 0x111111 }

        func fill(_ aux1: UInt32, _ color: UInt32) {
            write(graphics, 0x04, aux1)
            write(graphics, 0x38, color)
            write(graphics, 0x0c, 0); write(graphics, 0x84, 1); write(graphics, 0x1c, 0)
            write(graphics, 0x800, 0x3000_0121)
        }
        fill(0x2fa, 0x9)
        XCTAssertEqual(row(graphics, 0, 0...2), [0x90, 0x90, 0])
        setMode(0x4d)
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff00_0000, "buffer 0 is still empty")
        fill(0x2e6, 0x4)
        XCTAssertEqual(row(graphics, 0, 0...2), [0x94, 0x94, 0])
        setMode(0x4f)
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff99_9999)
        setMode(0x4d)
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff44_4444)
        // Both destinations at once (frontbuffer and backbuffer).
        fill(0x2ee, 0xf)
        XCTAssertEqual(row(graphics, 0, 0...2), [0xff, 0xff, 0])
        // Reading follows DBLSRC.
        fill(0x2e6, 0x3)
        write(graphics, 0x800, 0)
        write(graphics, 0x00, 0x3020_0023)
        _ = read(graphics, 0x870)
        XCTAssertEqual(read(graphics, 0x70), 0x0303_0000)
        write(graphics, 0x04, 0x2fa)
        _ = read(graphics, 0x870)
        XCTAssertEqual(read(graphics, 0x70), 0x0f0f_0000)
    }

    /// The X server blanks the screen by clearing the Bt479 pixel mask;
    /// that also takes the cursor and overlay colours away.
    func testPixelMaskBlanksPixelsOverlayAndCursor() {
        let graphics = LightEntryGraphics()
        graphics.palette[0x45] = 0x123456
        graphics.palette[0x311] = 0xabcdef
        graphics.plot(0, 0, 0x45)
        graphics.videoControllerElements[0][0x62] = 0x31
        graphics.overlayBuffer[1] = 1
        XCTAssertEqual(Array(graphics.renderTrueColorPixels().prefix(2)), [0xff12_3456, 0xffab_cdef])
        _ = graphics.writeRegister(offset: 0x003f_4fec, byteCount: 4, value: 2)
        _ = graphics.writeRegister(offset: 0x003f_4fe8, byteCount: 4, value: 0)
        XCTAssertEqual(Array(graphics.renderTrueColorPixels().prefix(2)), [0xff00_0000, 0xff00_0000])
    }
}
