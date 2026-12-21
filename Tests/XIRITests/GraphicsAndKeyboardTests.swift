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
        write(graphics, 0x00, 0x3000_0000 | 0x1 | 0x400 | 0x20 | 0x80 | 0x100 | 0x8 | 0x10 | 0x800000)
        write(graphics, 0x800 + 0x60, 0x8100_0000)   // row 0: pixels 0 and 7
        write(graphics, 0x800 + 0x60, 0x0000_0000)   // row 1: background
        XCTAssertEqual(Array(graphics.frameBuffer[0..<8]), [7, 4, 4, 4, 4, 4, 4, 7])
        XCTAssertEqual(Array(graphics.frameBuffer[1024..<1032]), [UInt8](repeating: 4, count: 8))
        XCTAssertEqual(graphics.frameBuffer[8], 0, "stops at x end")
    }
    func testFixedPointCoordinateAliasesShareState() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x10, (20 << 11) | 0x345)
        write(graphics, 0x20, (10 << 11) | 0x678)
        XCTAssertEqual(read(graphics, 0x0c), 20)
        XCTAssertEqual(read(graphics, 0x1c), 10)
        XCTAssertEqual(read(graphics, 0x14), ((20 << 11) | 0x345) << 4)
        XCTAssertEqual(read(graphics, 0x24), ((10 << 11) | 0x678) << 4)
        XCTAssertEqual(graphics.patternColumnX, 20)
        XCTAssertEqual(graphics.patternRowY, 10)

        write(graphics, 0x14, 0xffff_ffff)
        write(graphics, 0x24, 0xffff_ffff)
        XCTAssertEqual(read(graphics, 0x14), 0x07ff_ffff)
        XCTAssertEqual(read(graphics, 0x24), 0x07ff_ffff)
        XCTAssertEqual(read(graphics, 0x10), 0x007f_ffff)
        XCTAssertEqual(read(graphics, 0x20), 0x007f_ffff)
        XCTAssertEqual(read(graphics, 0x0c), 0xfff)
        XCTAssertEqual(read(graphics, 0x1c), 0xfff)

        write(graphics, 0x0c, 3)
        write(graphics, 0x1c, 4)
        XCTAssertEqual(read(graphics, 0x10), 3 << 11)
        XCTAssertEqual(read(graphics, 0x20), 4 << 11)
        XCTAssertEqual(read(graphics, 0x14), 3 << 15)
        XCTAssertEqual(read(graphics, 0x24), 4 << 15)
    }

    func testFixedPointEndpointsAndColorDriveBlockFill() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x10, 20 << 11)
        write(graphics, 0x20, 10 << 11)
        write(graphics, 0x18, (23 << 11) | 0x7ff)
        write(graphics, 0x28, (11 << 11) | 0x7ff)
        write(graphics, 0x3c, (9 << 11) | 0x456)
        XCTAssertEqual(read(graphics, 0x84), 23)
        XCTAssertEqual(read(graphics, 0x88), 11)
        XCTAssertEqual(read(graphics, 0x18), 23 << 11)
        XCTAssertEqual(read(graphics, 0x28), 11 << 11)
        XCTAssertEqual(read(graphics, 0x38), 9)
        XCTAssertEqual(read(graphics, 0x3c), (9 << 11) | 0x456)
        XCTAssertEqual(graphics.frameBufferGeneration, 0)
        write(graphics, 0x800, 0x3000_0329)
        XCTAssertEqual(graphics.frameBuffer[10 * 1024 + 20], 9)
        XCTAssertEqual(graphics.frameBuffer[11 * 1024 + 23], 9)
        XCTAssertEqual(graphics.frameBuffer[12 * 1024 + 20], 0)
        XCTAssertEqual(graphics.frameBuffer[10 * 1024 + 24], 0)
        write(graphics, 0x84, 7)
        write(graphics, 0x88, 8)
        write(graphics, 0x38, 5)
        XCTAssertEqual(read(graphics, 0x18), 7 << 11)
        XCTAssertEqual(read(graphics, 0x28), 8 << 11)
        XCTAssertEqual(read(graphics, 0x3c), 5 << 11)
    }



    func testHostPixelQuadWriteAndPipelinedReadback() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x0c, 0); write(graphics, 0x1c, 0)
        write(graphics, 0x84, 3); write(graphics, 0x88, 0)
        write(graphics, 0x78, 0xffff)
        write(graphics, 0x47a8, 0x2000_0000)
        write(graphics, 0x38, 7)
        write(graphics, 0x00, 0x3020_0021)
        write(graphics, 0x870, 0x0108_1020)
        XCTAssertEqual(Array(graphics.frameBuffer[0..<5]), [1, 8, 16, 32, 0])

        write(graphics, 0x70, 0xdead_beef)
        write(graphics, 0x00, 0x3020_0023)
        let beforeRead = graphics.frameBuffer
        let generation = graphics.frameBufferGeneration
        XCTAssertEqual(read(graphics, 0x870), 0xdead_beef, "first read returns the previous host latch")
        XCTAssertEqual(read(graphics, 0x70), 0x0108_1020, "set window reads the fetched latch without advancing")
        XCTAssertEqual(read(graphics, 0x870), 0x0108_1020)
        XCTAssertEqual(graphics.frameBuffer, beforeRead, "LDPIXEL must not draw")
        XCTAssertEqual(graphics.frameBufferGeneration, generation)
    }

    func testHostPixelQuadsContinueAcrossPartialRows() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x0c, 20); write(graphics, 0x1c, 10)
        write(graphics, 0x84, 25); write(graphics, 0x88, 11)
        write(graphics, 0x78, 0xffff)
        write(graphics, 0x47a8, 0x2000_0000)
        write(graphics, 0x00, 0x3020_00a9)
        for word: UInt32 in [0x0102_0304, 0x0506_aabb, 0x0708_090a, 0x0b0c_ccdd] {
            write(graphics, 0x870, word)
        }
        XCTAssertEqual(Array(graphics.frameBuffer[10 * 1024 + 20..<10 * 1024 + 27]), [1, 2, 3, 4, 5, 6, 0])
        XCTAssertEqual(Array(graphics.frameBuffer[11 * 1024 + 20..<11 * 1024 + 27]), [7, 8, 9, 10, 11, 12, 0])
        write(graphics, 0x0c, 20); write(graphics, 0x1c, 10)
        write(graphics, 0x00, 0x0020_00ab)
        let beforeRead = graphics.frameBuffer
        let generation = graphics.frameBufferGeneration
        _ = read(graphics, 0x870)
        for word: UInt64 in [0x0102_0304, 0x0506_0000, 0x0708_090a, 0x0b0c_0000] {
            XCTAssertEqual(read(graphics, 0x870), word)
        }
        XCTAssertEqual(graphics.frameBuffer, beforeRead)
        XCTAssertEqual(graphics.frameBufferGeneration, generation)
    }

    func testLineStippleRowsDoNotFillTheWholeRectangle() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x0c, 336); write(graphics, 0x1c, 578)
        write(graphics, 0x84, 341); write(graphics, 0x88, 580)
        write(graphics, 0x38, 7); write(graphics, 0x5c, 4)
        write(graphics, 0x68, 0x0007_0000)
        write(graphics, 0x00, 0x3000_09a9)
        write(graphics, 0x864, 0xffff_ffff)
        XCTAssertEqual(Array(graphics.frameBuffer[578 * 1024 + 336..<578 * 1024 + 342]), [7, 7, 7, 7, 7, 7])
        XCTAssertEqual(graphics.frameBuffer[579 * 1024 + 336], 0, "one stipple write draws only one row")
        write(graphics, 0x864, 0x30c3_0c30)
        XCTAssertEqual(Array(graphics.frameBuffer[579 * 1024 + 336..<579 * 1024 + 342]), [0, 0, 7, 7, 0, 0])
        write(graphics, 0x00, 0x3040_09a9)
        write(graphics, 0x864, 0x30c3_0c30)
        XCTAssertEqual(Array(graphics.frameBuffer[580 * 1024 + 336..<580 * 1024 + 342]), [4, 4, 7, 7, 4, 4])
        XCTAssertEqual(graphics.frameBuffer[580 * 1024 + 342], 0)
    }

    func testNonBlockSolidSpanDoesNotUseStaleYEnd() {
        for staleYEnd: UInt32 in [0, 100] {
            let graphics = LightEntryGraphics()
            write(graphics, 0x38, 0x3f)
            write(graphics, 0x0c, 197); write(graphics, 0x84, 831)
            write(graphics, 0x1c, 69); write(graphics, 0x88, staleYEnd)
            write(graphics, 0x800, 0x3000_0121)
            XCTAssertEqual(Array(graphics.frameBuffer[69 * 1024 + 197...69 * 1024 + 831]), [UInt8](repeating: 0x3f, count: 635))
            XCTAssertEqual(graphics.frameBuffer.filter { $0 != 0 }.count, 635, "a non-block span must not fill other rows")
        }
    }

    func testXStateColorAliasesDriveSolidSpanAndOpaqueGlyph() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x08, 0x00ff_043f)
        XCTAssertEqual(read(graphics, 0x38), 0x3f)
        write(graphics, 0x0c, 197); write(graphics, 0x84, 831)
        write(graphics, 0x1c, 69)
        write(graphics, 0x800, 0x3000_0121)
        XCTAssertEqual(Array(graphics.frameBuffer[69 * 1024 + 197...69 * 1024 + 831]), [UInt8](repeating: 0x3f, count: 635))
        write(graphics, 0x0c, 0); write(graphics, 0x84, 1)
        write(graphics, 0x1c, 0); write(graphics, 0x88, 0)
        write(graphics, 0x00, 0x3080_0521)
        write(graphics, 0x860, 0x8000_0000)
        XCTAssertEqual(Array(graphics.frameBuffer[0..<2]), [0x3f, 4])
    }

    func testDescendingCopyCoversEveryColumnWithoutOverlapSmearing() {
        let graphics = LightEntryGraphics()
        for x in 0..<40 { graphics.plot(x, 10, UInt8(x + 1)) }
        write(graphics, 0x0c, 31); write(graphics, 0x84, 16)
        write(graphics, 0x1c, 10); write(graphics, 0x88, 10)
        write(graphics, 0x00, 0x3008_0329)
        write(graphics, 0x834, 0xfff0_0000)
        XCTAssertEqual(Array(graphics.frameBuffer[10 * 1024 + 16...10 * 1024 + 31]), Array(UInt8(1)...UInt8(16)))
        XCTAssertEqual(graphics.pixel(15, 10), 16)
        XCTAssertEqual(graphics.pixel(32, 10), 33)
    }

    func testNonBlockCopyDoesNotCopyStaleRows() {
        let graphics = LightEntryGraphics()
        for y in 0..<20 { for x in 0..<8 { graphics.plot(x, y, UInt8(y + 1)) } }
        write(graphics, 0x0c, 8); write(graphics, 0x84, 15)
        write(graphics, 0x1c, 10); write(graphics, 0x88, 19)
        write(graphics, 0x00, 0x3008_0121)
        write(graphics, 0x834, 0xfff8_0000)
        XCTAssertEqual(Array(graphics.frameBuffer[10 * 1024 + 8...10 * 1024 + 15]), [UInt8](repeating: 11, count: 8))
        XCTAssertEqual(graphics.pixel(8, 11), 0)
        XCTAssertEqual(graphics.pixel(8, 19), 0)
    }
    func testOverlayDrawingAndClearingPreserveUnderlyingDesktop() {
        let graphics = LightEntryGraphics()
        for x in 0..<40 { graphics.plot(x, 10, UInt8(x + 64)) }
        let desktop = graphics.frameBuffer
        // Captured IRIX depth-2 menu traffic selects aux2 bit 30; depth-8 uses bit 29.
        write(graphics, 0x47a8, 0x4000_0000)
        write(graphics, 0x08, 0x0303_0001)
        write(graphics, 0x0c, 0); write(graphics, 0x84, 31)
        write(graphics, 0x1c, 10); write(graphics, 0x88, 10)
        write(graphics, 0x800, 0x329)
        XCTAssertEqual(graphics.frameBuffer, desktop)
        write(graphics, 0x00, 0x3020_00a9)
        write(graphics, 0x870, 0x0001_0203)
        write(graphics, 0x0c, 3); write(graphics, 0x84, 0)
        write(graphics, 0x08, 0x2303_0000)
        write(graphics, 0x00, 0x3008_0329)
        write(graphics, 0x834, 0x0000_0000)
        write(graphics, 0x0c, 0); write(graphics, 0x84, 3)
        write(graphics, 0x00, 0x3020_0023)
        _ = read(graphics, 0x870)
        XCTAssertEqual(read(graphics, 0x70), 0x0001_0203)
        XCTAssertEqual(graphics.frameBuffer, desktop)
        write(graphics, 0x0c, 19); write(graphics, 0x84, 16)
        write(graphics, 0x00, 0x3008_0329)
        write(graphics, 0x834, 0xfff0_0000)
        write(graphics, 0x0c, 16); write(graphics, 0x84, 19)
        write(graphics, 0x00, 0x3020_0023)
        _ = read(graphics, 0x870)
        XCTAssertEqual(read(graphics, 0x70), 0x0001_0203)
        write(graphics, 0x08, 0x0303_0000)
        write(graphics, 0x0c, 0); write(graphics, 0x84, 31)
        write(graphics, 0x800, 0x329)
        XCTAssertEqual(graphics.frameBuffer, desktop, "clearing an overlay must reveal, not erase, the desktop")
        write(graphics, 0x47a8, 0x2000_0000)
        write(graphics, 0x84, 3)
        write(graphics, 0x00, 0x3020_0023)
        _ = read(graphics, 0x870)
        XCTAssertEqual(read(graphics, 0x70), 0x4041_4243)
    }

    func testOverlayScanoutUsesAuxiliaryVideoMapAndZeroIsTransparent() {
        let graphics = LightEntryGraphics()
        for x in 0..<4 { graphics.plot(x, 0, 7) }
        // Captured VC1 AUXVIDEO_MAP=0x31, with menu colors at LUT1 0x311...0x313.
        graphics.videoControllerElements[0][0x62] = 0x31
        graphics.palette[0x311] = 0xd9d9d9
        graphics.palette[0x312] = 0
        graphics.palette[0x313] = 0xffffff
        write(graphics, 0x47a8, 0x4000_0000)
        write(graphics, 0x0c, 0); write(graphics, 0x84, 3)
        write(graphics, 0x1c, 0); write(graphics, 0x88, 0)
        write(graphics, 0x00, 0x3020_0021)
        write(graphics, 0x870, 0x0001_0203)
        XCTAssertEqual(Array(graphics.renderTrueColorPixels()[0..<4]),
            [0xffffffff, 0xffd9d9d9, 0xff000000, 0xffffffff])
        XCTAssertEqual(Array(graphics.frameBuffer[0..<4]), [7, 7, 7, 7])
    }



    func testMousePacketsEncodeAllButtonCombinations() {
        for pressed in 0..<8 {
            let controller = SerialCommunicationsController()
            controller.channelB.enqueueMouseMovement(deltaX: 0, deltaY: 0,
                left: pressed & 4 != 0, middle: pressed & 2 != 0, right: pressed & 1 != 0)
            XCTAssertEqual(controller.channelB.hostInputQueue, [UInt8(0x87 ^ pressed), 0, 0, 0, 0])
            XCTAssertTrue(controller.channelA.hostInputQueue.isEmpty)
        }
    }

    func testMouseSplitsLargeSignedMovementWithoutLosingDistance() {
        let controller = SerialCommunicationsController()
        controller.channelB.enqueueMouseMovement(deltaX: 300, deltaY: -260, left: true, middle: false, right: true)
        XCTAssertEqual(controller.channelB.hostInputQueue,
            [0x82, 127, 136, 0, 0, 0x82, 127, 136, 0, 0, 0x82, 46, 236, 0, 0])
        controller.channelB.enqueueMouseMovement(deltaX: -128, deltaY: 128, left: false, middle: false, right: false)
        XCTAssertEqual(Array(controller.channelB.hostInputQueue.suffix(10)),
            [0x87, 136, 127, 0, 0, 0x87, 248, 1, 0, 0])
    }

    func testMouseMotionNeverEncodesPacketHeadersAsData() {
        // IRIX mouse(7): sync is 10000LMR. A payload in 0x80...0x87
        // resynchronizes the receiver instead of delivering signed motion.
        for delta in -512...512 {
            for pressed in 0..<8 {
                let controller = SerialCommunicationsController()
                controller.channelB.enqueueMouseMovement(deltaX: delta, deltaY: -delta,
                    left: pressed & 4 != 0, middle: pressed & 2 != 0, right: pressed & 1 != 0)
                let bytes = controller.channelB.hostInputQueue
                XCTAssertEqual(bytes.count % 5, 0)
                var x = 0, y = 0
                for start in stride(from: 0, to: bytes.count, by: 5) {
                    XCTAssertEqual(bytes[start], UInt8(0x87 ^ pressed))
                    for index in 1...4 { XCTAssertNotEqual(bytes[start + index] & 0xf8, 0x80) }
                    x += Int(Int8(bitPattern: bytes[start + 1])) + Int(Int8(bitPattern: bytes[start + 3]))
                    y += Int(Int8(bitPattern: bytes[start + 2])) + Int(Int8(bitPattern: bytes[start + 4]))
                }
                XCTAssertEqual(x, delta)
                XCTAssertEqual(y, -delta)
            }
        }
    }

    func testMousePacketArrivesThroughChannelBWithReceiveInterrupts() {
        let controller = SerialCommunicationsController()
        _ = controller.writeRegister(offset: 3, byteCount: 1, value: 1)
        _ = controller.writeRegister(offset: 3, byteCount: 1, value: 0x10)
        _ = controller.writeRegister(offset: 3, byteCount: 1, value: 9)
        _ = controller.writeRegister(offset: 3, byteCount: 1, value: 8)
        controller.channelB.enqueueMouseMovement(deltaX: -5, deltaY: 7, left: false, middle: true, right: false)
        controller.advanceEmulatedTime(toInstructionCount: 1000)
        for byte: UInt64 in [0x85, 251, 7, 0, 0] {
            XCTAssertTrue(controller.isInterruptAsserted)
            _ = controller.writeRegister(offset: 0xb, byteCount: 1, value: 3)
            XCTAssertEqual(controller.readRegister(offset: 0xb, byteCount: 1), 4)
            XCTAssertEqual(controller.readRegister(offset: 7, byteCount: 1), byte)
        }
        XCTAssertFalse(controller.isInterruptAsserted)
        XCTAssertEqual((controller.readRegister(offset: 3, byteCount: 1) ?? 0) & 1, 0)
        XCTAssertTrue(controller.channelA.receiveQueue.isEmpty)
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

final class EntryGraphicsConfigurationTests: XCTestCase {
    let setWindow: UInt32 = LightEntryGraphics.registerWindowOffsetInSlot + 0x4790
    let goWindow: UInt32 = LightEntryGraphics.registerWindowOffsetInSlot + 0x4f90

    func select(_ graphics: LightEntryGraphics, _ function: UInt32) {
        _ = graphics.writeRegister(offset: setWindow + 0x5c, byteCount: 4, value: UInt64(function))
    }

    func testColorMapWritesPaletteThroughGoWindow() {
        let graphics = LightEntryGraphics()
        select(graphics, 0); _ = graphics.writeRegister(offset: goWindow + 0x58, byteCount: 4, value: 9)
        select(graphics, 1)
        for component: UInt64 in [0x12, 0x34, 0x56] { _ = graphics.writeRegister(offset: goWindow + 0x58, byteCount: 4, value: component) }
        XCTAssertEqual(graphics.palette[9], 0x123456)
    }

    func testPaletteBanksRemainIndependentAndReadBackThroughDAC() {
        let graphics = LightEntryGraphics()
        func dac(_ function: UInt32, _ value: UInt64) {
            select(graphics, function)
            _ = graphics.writeRegister(offset: goWindow + 0x58, byteCount: 4, value: value)
        }
        for bank in 0..<4 {
            dac(0, 0x82); dac(6, UInt64(bank << 4 | 15))
            dac(0, 9)
            for component in [bank + 1, bank + 17, bank + 33] { dac(1, UInt64(component)) }
        }
        for bank in 0..<4 {
            let expected = UInt32(bank + 1) << 16 | UInt32(bank + 17) << 8 | UInt32(bank + 33)
            XCTAssertEqual(graphics.palette[bank * 256 + 9], expected)
            dac(0, 0x82); dac(6, UInt64(bank << 4 | 15))
            dac(3, 9); select(graphics, 1)
            for component in [bank + 1, bank + 17, bank + 33] {
                XCTAssertEqual(graphics.readRegister(offset: goWindow + 0x58, byteCount: 4), UInt64(component))
            }
        }
        graphics.plot(0, 0, 9)
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff01_1121, "host bank selection must not switch the video palette")
    }
    func testDisplayIDRunsSelectPaletteBanksAtExactBoundaries() {
        let graphics = LightEntryGraphics()
        func word(_ element: Int, _ address: Int, _ value: Int) {
            graphics.videoControllerElements[element][address] = UInt8(truncatingIfNeeded: value >> 8)
            graphics.videoControllerElements[element][address + 1] = UInt8(truncatingIfNeeded: value)
        }
        word(0, 0x40, 0x900); word(0, 0x42, 0x904)
        word(2, 0x900, 0x2000); word(2, 0x902, 0x2010)
        word(2, 0x2000, 3)
        word(2, 0x2002, 4)
        word(2, 0x2004, (198 << 5) | 5)
        word(2, 0x2006, (812 << 5) | 4)
        word(2, 0x2010, 1); word(2, 0x2012, 6)
        word(1, 8, 0x0304); word(1, 10, 0x0308); word(1, 12, 0x030c)
        for bank in 0..<4 { graphics.palette[bank * 256] = UInt32(bank + 1) * 0x112233 }
        let pixels = graphics.renderTrueColorPixels()
        for x in [0, 197, 812, 1023] { XCTAssertEqual(pixels[x], 0xff22_4466) }
        for x in [198, 811] { XCTAssertEqual(pixels[x], 0xff33_6699) }
        XCTAssertEqual(pixels[1024], 0xff44_88cc)
        XCTAssertEqual(pixels[2047], 0xff44_88cc)
        XCTAssertEqual(pixels[2048], 0xff11_2233, "past the DID table end, use bank zero")
    }

    func testModeAndPixelMaskWritesRefreshUnchangedFramebuffer() {
        let graphics = LightEntryGraphics()
        func port(_ register: UInt32, _ function: UInt32, _ value: UInt64) {
            select(graphics, function)
            _ = graphics.writeRegister(offset: goWindow + register, byteCount: 4, value: value)
        }
        func vc(_ address: Int, _ element: UInt32, _ bytes: [UInt8]) {
            port(0x60, 5, UInt64(address >> 8)); port(0x60, 4, UInt64(address & 255))
            for byte in bytes { port(0x60, element, UInt64(byte)) }
        }
        graphics.plot(0, 0, 0x81)
        graphics.palette[0x181] = 0x123456
        graphics.palette[0x281] = 0xabcdef
        graphics.palette[0x201] = 0x654321
        vc(0x40, 0, [9, 0, 9, 2])
        vc(0x900, 2, [0x20, 0])
        vc(0x2000, 2, [0, 1, 0, 4])
        vc(8, 1, [3, 4])
        let original = graphics.frameBuffer
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff12_3456)
        var generation = graphics.frameBufferGeneration
        vc(9, 1, [8])
        XCTAssertGreaterThan(graphics.frameBufferGeneration, generation)
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xffab_cdef)
        generation = graphics.frameBufferGeneration
        port(0x58, 2, 0x7f)
        XCTAssertGreaterThan(graphics.frameBufferGeneration, generation)
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff65_4321)
        XCTAssertEqual(graphics.frameBuffer, original)
    }



    func testControlRegisterTransfersAdvanceAddress() {
        let graphics = LightEntryGraphics()
        select(graphics, 0)
        _ = graphics.writeRegister(offset: goWindow + 0x58, byteCount: 4, value: 0x82)
        select(graphics, 6)
        for value: UInt64 in [0x1f, 0x0a, 0, 0] {
            _ = graphics.writeRegister(offset: goWindow + 0x58, byteCount: 4, value: value)
        }
        XCTAssertEqual(Array(graphics.colorMapControlRegisters[0x82...0x85]), [0x1f, 0x0a, 0, 0])
        select(graphics, 0)
        XCTAssertEqual(graphics.readRegister(offset: goWindow + 0x58, byteCount: 4), 0x86)
        select(graphics, 3)
        _ = graphics.writeRegister(offset: goWindow + 0x58, byteCount: 4, value: 0x82)
        select(graphics, 6)
        for value: UInt64 in [0x1f, 0x0a, 0, 0] {
            XCTAssertEqual(graphics.readRegister(offset: goWindow + 0x58, byteCount: 4), value)
        }
    }
    func testOverlayPaletteTransfersWrapAndDoNotChangeFramebufferPalette() {
        let graphics = LightEntryGraphics()
        let palette = graphics.palette
        func dac(_ function: UInt32, _ value: UInt64) {
            select(graphics, function)
            _ = graphics.writeRegister(offset: goWindow + 0x58, byteCount: 4, value: value)
        }
        dac(4, 0xff)
        for component: UInt64 in [0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc] { dac(5, component) }
        XCTAssertEqual(graphics.overlayPalette[15], 0x123456)
        XCTAssertEqual(graphics.overlayPalette[0], 0x789abc)
        XCTAssertEqual(graphics.palette, palette)
        dac(7, 0x2f); select(graphics, 5)
        for component: UInt64 in [0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc] {
            XCTAssertEqual(graphics.readRegister(offset: goWindow + 0x58, byteCount: 4), component)
        }
    }

    func testCursorPlanesMoveWithoutChangingFramebufferAndHonorEnableAndMask() {
        let graphics = LightEntryGraphics()
        func port(_ register: UInt32, _ function: UInt32, _ value: UInt64) {
            select(graphics, function)
            _ = graphics.writeRegister(offset: goWindow + register, byteCount: 4, value: value)
        }
        func vc(_ address: Int, _ element: UInt32, _ bytes: [UInt8]) {
            port(0x60, 5, UInt64(address >> 8)); port(0x60, 4, UInt64(address & 255))
            for byte in bytes { port(0x60, element, UInt64(byte)) }
        }
        port(0x58, 0, 0x82); port(0x58, 6, 0x3f)
        port(0x58, 0, 33)
        for byte: UInt64 in [255, 0, 0, 0, 255, 0, 255, 255, 255] { port(0x58, 1, byte) }
        port(0x58, 0, 0x82); port(0x58, 6, 0x1f)
        vc(0x20, 0, [0x10, 0, 0, 150, 0, 59, 0xc8])
        vc(0x9000, 2, [0xa0]) // SRAM aliases at 32 KB.
        vc(0x1080, 2, [0x60])
        port(0x60, 6, 0x34)
        let original = graphics.frameBuffer
        let pixels = graphics.renderTrueColorPixels()
        let start = 20 * 1024 + 10
        XCTAssertEqual(Array(pixels[start..<start + 4]), [0xffff0000, 0xff00ff00, 0xffffffff, 0xff000000])
        let generation = graphics.frameBufferGeneration
        vc(0x23, 0, [151])
        XCTAssertGreaterThan(graphics.frameBufferGeneration, generation)
        let moved = graphics.renderTrueColorPixels()
        XCTAssertEqual(moved[start], 0xff000000)
        XCTAssertEqual(moved[start + 1], 0xffff0000)
        XCTAssertEqual(graphics.frameBuffer, original)
        port(0x58, 0, 0x82); port(0x58, 6, 2)
        let masked = graphics.renderTrueColorPixels()
        XCTAssertEqual(masked[start + 1], 0xff000000)
        XCTAssertEqual(masked[start + 3], 0xff00ff00)
        for control: UInt64 in [0, 0x10, 0x20] {
            port(0x60, 6, control)
            XCTAssertEqual(graphics.renderTrueColorPixels()[start + 2], 0xff000000)
        }
        vc(0x1000, 2, [])
        select(graphics, 2)
        XCTAssertEqual(graphics.readRegister(offset: goWindow + 0x60, byteCount: 4), 0xa0)
        port(0x60, 6, 0x34)
        vc(0x22, 0, [0, 139, 0, 39]) // clip one column off the left edge
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff00ff00)
        vc(0x22, 0, [7, 255, 15, 255]) // fully off screen
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff000000)
    }



    func testVideoControllerRegisterReadBackIsMaskedAndLatched() {
        let graphics = LightEntryGraphics()
        select(graphics, 5); _ = graphics.writeRegister(offset: goWindow + 0x60, byteCount: 4, value: 0)
        select(graphics, 4); _ = graphics.writeRegister(offset: goWindow + 0x60, byteCount: 4, value: 0x22)
        select(graphics, 0); _ = graphics.writeRegister(offset: goWindow + 0x60, byteCount: 4, value: 0xff)
        select(graphics, 4); _ = graphics.writeRegister(offset: goWindow + 0x60, byteCount: 4, value: 0x22)
        select(graphics, 0)
        _ = graphics.readRegister(offset: goWindow + 0x60, byteCount: 4)          // fetch into latch
        XCTAssertEqual(graphics.readRegister(offset: setWindow + 0x60, byteCount: 4), 0x07, "11-bit register high byte")
    }
}

final class EntryGraphicsPatternTests: XCTestCase {
    func write(_ graphics: LightEntryGraphics, _ offset: UInt32, _ value: UInt32) {
        _ = graphics.writeRegister(offset: LightEntryGraphics.registerWindowOffsetInSlot + offset, byteCount: 4, value: UInt64(value))
    }

    /// The PROM draws a 22-pixel-wide row as a 16-pixel word without the block
    /// bit followed by a 6-pixel word with it; both land on the same row.
    func testWideRowSpansTwoWordsOnOneRowThenAdvances() {
        let graphics = LightEntryGraphics()
        write(graphics, 0x38, 7)
        write(graphics, 0x0c, 0); write(graphics, 0x1c, 10); write(graphics, 0x88, 20)
        for _ in 0..<2 {
            write(graphics, 0x84, 15)
            write(graphics, 0x00, 0x3000_05a1)                 // continue along the row
            write(graphics, 0x800 + 0x60, 0x8000_0000)         // pixel 0
            write(graphics, 0x84, 21)
            write(graphics, 0x00, 0x3000_05a9)                 // block: ends the row
            write(graphics, 0x800 + 0x60, 0x0400_0000)         // pixel 16 + 5 = 21
        }
        for row in [10, 11] {
            XCTAssertEqual(graphics.frameBuffer[row * 1024 + 0], 7)
            XCTAssertEqual(graphics.frameBuffer[row * 1024 + 21], 7)
        }
        XCTAssertEqual(graphics.frameBuffer[12 * 1024 + 0], 0)
    }
}
