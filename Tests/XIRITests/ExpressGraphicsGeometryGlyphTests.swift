import XCTest
@testable import XIRI

final class ExpressGraphicsGeometryGlyphTests: XCTestCase {
    private func startedGraphics() -> ExpressGraphics {
        let graphics = ExpressGraphics()
        XCTAssertTrue(graphics.writeRegister(offset: 0x6a078, byteCount: 4, value: 0))
        XCTAssertTrue(graphics.writeRegister(offset: 0x4077c, byteCount: 4, value: 1))
        return graphics
    }

    private func send(_ graphics: ExpressGraphics, _ command: UInt32, _ words: [UInt32]) {
        for (index, word) in words.enumerated() {
            XCTAssertTrue(graphics.writeRegister(offset: index == 0 ? 0x40000 + command * 4 : 0x40000,
                                                 byteCount: 4, value: UInt64(word)))
        }
    }

    // First F06e glyph captured from IRIX 5.3 Showcase mainmenu.sc31.
    private let capturedGlyph: [UInt32] = [
        0x00150019, 0xffff0000, 0x00170000, 1,
        0x01fe0000, 0x07ff8000, 0x0fffc000, 0x1fffe000, 0x3f87f000,
        0x3e01f000, 0x7c01f800, 0x7c00f800, 0x7c00f800, 0xf8000000,
        0xf8000000, 0xf8000000, 0xf8000000, 0xf8000000, 0xf8000000,
        0xf8000000, 0x7c00f800, 0x7e01f800, 0x3e01f000, 0x3f87f000,
        0x1fffe000, 0x0fffc000, 0x07ff8000, 0x01fe0000, 0,
        0, 0, 0, 0, 0, 0, 0, 0
    ]

    func testCapturedWideGlyphWaitsForAllWordsAndPreservesBackground() {
        let graphics = startedGraphics()
        send(graphics, 0x6913, [0x123456])
        send(graphics, 0x09e, [0])
        send(graphics, 0x6913, [0xffffff])
        send(graphics, 0x0d0, [100, 100, 0])
        XCTAssertEqual(capturedGlyph.count, 37)
        for word in capturedGlyph.dropLast() {
            XCTAssertTrue(graphics.writeRegister(offset: 0x401b8, byteCount: 4, value: UInt64(word)))
        }
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 108, y: 124), 0x123456)
        XCTAssertTrue(graphics.writeRegister(offset: 0x401b8, byteCount: 4, value: UInt64(capturedGlyph.last!)))
        for row in 0..<25 {
            for column in 0..<21 {
                let set = capturedGlyph[4 + row] & (0x80000000 >> UInt32(column)) != 0
                XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 101 + column, y: 124 - row),
                               set ? 0xffffff : 0x123456, "row \(row), column \(column)")
            }
        }
        // Consecutive glyphs advance by 23 pixels, without a new raster position.
        for word in capturedGlyph {
            XCTAssertTrue(graphics.writeRegister(offset: 0x401b8, byteCount: 4, value: UInt64(word)))
        }
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 131, y: 124), 0xffffff)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 124, y: 124), 0x123456)
    }

    func testWideGlyphHonorsWindowScissorAndWriteMask() {
        let graphics = startedGraphics()
        send(graphics, 0x6913, [0x123456])
        send(graphics, 0x09e, [0])
        send(graphics, 0x1e5, [10, 20, 64, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        send(graphics, 0x03c, [8, 0, 8, 63])
        send(graphics, 0x005, [0xff])
        send(graphics, 0x6913, [0xffffff])
        send(graphics, 0x0d0, [10, 20, 0])
        for word in capturedGlyph {
            XCTAssertTrue(graphics.writeRegister(offset: 0x401b8, byteCount: 4, value: UInt64(word)))
        }
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 18, y: 44), 0x1234ff)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 19, y: 44), 0x123456)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 18, y: 20), 0x123456)
    }
    func testDirectionalLightingUsesMaterialAndNormalInsteadOfCurrentWhite() {
        let graphics = startedGraphics()
        func port(_ command: UInt32, _ values: [Float]) {
            for value in values {
                XCTAssertTrue(graphics.writeRegister(offset: 0x40000 + command * 4, byteCount: 4,
                                                     value: UInt64(value.bitPattern)))
            }
        }
        send(graphics, 0x0db, [0, 1])
        port(0x075, [0.2, 0.2, 0.2])
        port(0x078, [0.5, 0.5, 0.5])
        port(0x07a, [0.8, 0.2, 0.1, 1])
        port(0x080, [5, 0])
        port(0x07e, [1, 1, 1])
        port(0x07f, [0, 0, 1, 0])
        port(0x080, [6, -1])
        port(0x080, [4, 0])
        port(0x080, [10, 1])
        port(0x035, [0, 0, 1])
        send(graphics, 0x523, [0])
        port(0xa63, [0, 0, 0])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 640, y: 512), 0x334ce6)
        port(0x035, [0, 0, -1])
        port(0xa63, [0.5, 0, 0])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 960, y: 512), 0x191919)
        // glNormal3i: integers, of which the largest is 1.
        for value: Int32 in [0, 0, .max] {
            XCTAssertTrue(graphics.writeRegister(offset: 0x40000 + 0x410d * 4, byteCount: 4, value: UInt64(UInt32(bitPattern: value))))
        }
        port(0xa63, [0, 0.5, 0])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 640, y: 768), 0x334ce6)
        send(graphics, 0x0db, [0, 0])
        port(0xa63, [-0.5, 0, 0])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 320, y: 512), 0xffffff)
    }
}

