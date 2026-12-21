import XCTest
@testable import XIRI

final class VC1VideoEnableTests: XCTestCase {
    // NetBSD sys/arch/sgimips/gio/lightreg.h: VC1_SYSCTL_VIDEO_ON = 0x04.
    // light.c WSDISPLAYIO_SVIDEO clears/sets this bit independently of cursor bits.
    // Blanking preserves emulated storage; physical VRAM decay is not modelled.
    func control(_ graphics: LightEntryGraphics, _ value: UInt64, go: Bool = true) {
        _ = graphics.writeRegister(offset: 0x003f_47ec, byteCount: 4, value: 6)
        _ = graphics.writeRegister(offset: go ? 0x003f_4ff0 : 0x003f_47f0, byteCount: 4, value: value)
    }

    func testVideoDisableOverridesPaletteOverlayAndCursor() {
        let graphics = LightEntryGraphics()
        graphics.palette[0] = 0x123456
        graphics.palette[1] = 0xabcdef
        graphics.palette[5] = 0xff0000
        graphics.overlayBuffer[1] = 1
        graphics.videoControllerElements[0][0x23] = 140
        graphics.videoControllerElements[0][0x25] = 39
        graphics.videoControllerElements[0][0x26] = 1
        graphics.videoControllerElements[2][0] = 0x80
        graphics.colorMapControlRegisters[0x82] = 3
        control(graphics, 0x34)
        let visible = graphics.renderTrueColorPixels()
        XCTAssertEqual(Array(visible.prefix(3)), [0xffff0000, 0xffabcdef, 0xff123456])
        let framebuffer = graphics.frameBuffer
        let overlay = graphics.overlayBuffer
        let palette = graphics.palette
        let vc = graphics.videoControllerElements
        for value: UInt64 in [0, 0x10, 0x20, 0x30, 0xfb] {
            let generation = graphics.frameBufferGeneration
            control(graphics, value)
            XCTAssertGreaterThan(graphics.frameBufferGeneration, generation)
            XCTAssertTrue(graphics.renderTrueColorPixels().allSatisfy { $0 == 0xff000000 })
            XCTAssertEqual(graphics.frameBuffer, framebuffer)
            XCTAssertEqual(graphics.overlayBuffer, overlay)
            XCTAssertEqual(graphics.palette, palette)
            XCTAssertEqual(graphics.videoControllerElements, vc)
            control(graphics, 0x34)
            XCTAssertEqual(graphics.renderTrueColorPixels(), visible)
        }
    }

    func testSetWindowOnlyLatchesAndGoTransfersInvalidateScanout() {
        let graphics = LightEntryGraphics()
        graphics.palette[0] = 0x123456
        let generation = graphics.frameBufferGeneration
        control(graphics, 0, go: false)
        XCTAssertEqual(graphics.frameBufferGeneration, generation)
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff123456)
        control(graphics, 0)
        XCTAssertGreaterThan(graphics.frameBufferGeneration, generation)
        XCTAssertEqual(graphics.readRegister(offset: 0x003f_4ff0, byteCount: 4), 0)
        let blankGeneration = graphics.frameBufferGeneration
        control(graphics, 4, go: false)
        XCTAssertEqual(graphics.frameBufferGeneration, blankGeneration)
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff000000)
        control(graphics, 4)
        XCTAssertGreaterThan(graphics.frameBufferGeneration, blankGeneration)
        XCTAssertEqual(graphics.readRegister(offset: 0x003f_4ff0, byteCount: 4), 4)
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff123456)
    }

    func testDrawingWhileBlankedAppearsWhenVideoIsEnabled() {
        let graphics = LightEntryGraphics()
        control(graphics, 0)
        _ = graphics.writeRegister(offset: 0x003f_0038, byteCount: 4, value: 7)
        _ = graphics.writeRegister(offset: 0x003f_0084, byteCount: 4, value: 1)
        _ = graphics.writeRegister(offset: 0x003f_0800, byteCount: 4, value: 0x3000_0121)
        XCTAssertEqual(Array(graphics.frameBuffer.prefix(3)), [7, 7, 0])
        XCTAssertTrue(graphics.renderTrueColorPixels().allSatisfy { $0 == 0xff000000 })
        control(graphics, 4)
        XCTAssertEqual(Array(graphics.renderTrueColorPixels().prefix(3)), [0xffffffff, 0xffffffff, 0xff000000])
    }
}
