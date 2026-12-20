import XCTest
@testable import XIRI

final class GraphicsAndKeyboardTests: XCTestCase {
    func write(_ graphics: LightEntryGraphics, _ offset: UInt32, _ value: UInt32) {
        _ = graphics.writeRegister(offset: LightEntryGraphics.registerWindowOffsetInSlot + offset, byteCount: 4, value: UInt64(value))
    }

    func read(_ graphics: LightEntryGraphics, _ offset: UInt32) -> UInt64? {
        graphics.readRegister(offset: LightEntryGraphics.registerWindowOffsetInSlot + offset, byteCount: 4)
    }

    func testRestOfGraphicsSlotAnswersWithoutBusError() {
        let graphics = LightEntryGraphics()
        XCTAssertEqual(graphics.readRegister(offset: 0x6a07c, byteCount: 4), 0, "no GR2 HQ2 magic, but no bus error")
    }

    func testProbeRegisterAndBlockFill() {
        let graphics = LightEntryGraphics()
        XCTAssertEqual(read(graphics, 0x4790 + 0x6c), 0x0800_0800)
        write(graphics, 0x1c, 10); write(graphics, 0x88, 11)     // y 10...11
        write(graphics, 0x0c, 20); write(graphics, 0x84, 23)     // x 20...23
        write(graphics, 0x38, 7)
        write(graphics, 0x00, 0x1 | 0x3000_0000 | 0x20 | 0x8 | 0x300)
        _ = read(graphics, 0x800)   // go
        XCTAssertEqual(graphics.frameBuffer[10 * 1024 + 20], 7)
        XCTAssertEqual(graphics.frameBuffer[11 * 1024 + 23], 7)
        XCTAssertEqual(graphics.frameBuffer[12 * 1024 + 20], 0)
        XCTAssertEqual(graphics.frameBuffer[10 * 1024 + 24], 0)
    }

    func testGlyphPatternRowsUseForegroundAndBackground() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x1c, 0); write(graphics, 0x88, 1)
        write(graphics, 0x0c, 0); write(graphics, 0x84, 7)
        write(graphics, 0x38, 7); write(graphics, 0x5c, 4)
        write(graphics, 0x00, 0x1 | 0x400 | 0x20 | 0x80 | 0x100 | 0x8 | 0x10 | 0x800000)
        write(graphics, 0x800 + 0x60, 0x8100_0000)   // row 0: pixels 0 and 7
        write(graphics, 0x800 + 0x60, 0x0000_0000)   // row 1: background
        XCTAssertEqual(Array(graphics.frameBuffer[0..<8]), [7, 4, 4, 4, 4, 4, 4, 7])
        XCTAssertEqual(Array(graphics.frameBuffer[1024..<1032]), [UInt8](repeating: 4, count: 8))
        XCTAssertEqual(graphics.frameBuffer[8], 0, "stops at x end")
    }

    func testKeyboardAnswersConfigurationRequestAndTypesShiftedKeys() {
        let controller = SerialCommunicationsController()
        let keyboard = SiliconGraphicsKeyboard(serialChannel: controller.channelA)
        keyboard.receiveControlByte(0x10)
        keyboard.typeCharacter(UInt8(ascii: "A"))
        controller.channelA.hostInputLock.lock()
        let queued = controller.channelA.hostInputQueue
        controller.channelA.hostInputLock.unlock()
        XCTAssertEqual(queued, [0x6e, 0x00, 0x05, 0x0a, 0x8a, 0x85])
    }
}
