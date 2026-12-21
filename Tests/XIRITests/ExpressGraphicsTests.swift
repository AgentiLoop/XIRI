import XCTest
@testable import XIRI

final class ExpressGraphicsTests: XCTestCase {
    private func makeBus(_ graphics: ExpressGraphics) -> PhysicalAddressSpace {
        let bus = PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20)
        bus.attachDevice(graphics, physicalStart: ExpressGraphics.physicalAddress,
                         length: ExpressGraphics.graphicsSlotLength, name: "GR2 bring-up")
        return bus
    }

    func testHQ2IdentificationThroughPhysicalBus() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        // Independent literals from NetBSD grtworeg.h's HQ2_MYSTERY.
        XCTAssertEqual(try bus.readWord(0x1f06_a07c), 0xdead_beef)
        XCTAssertFalse(graphics.writeRegister(offset: 0x6a07c, byteCount: 4, value: 0))
        XCTAssertEqual(try bus.readWord(0x1f06_a07c), 0xdead_beef)
        XCTAssertNil(graphics.readRegister(offset: 0x6a07c, byteCount: 1))
        XCTAssertNil(graphics.readRegister(offset: 0x6a07c, byteCount: 8))
    }

    func testSharedMemoryBigEndianLanesThroughPhysicalBus() throws {
        let bus = makeBus(ExpressGraphics())
        try bus.writeWord(0x1f00_0000, 0x1234_5678)
        XCTAssertEqual(try bus.readByte(0x1f00_0000), 0x12)
        XCTAssertEqual(try bus.readByte(0x1f00_0001), 0x34)
        XCTAssertEqual(try bus.readHalfword(0x1f00_0002), 0x5678)
        try bus.writeByte(0x1f00_0001, 0xab)
        try bus.writeHalfword(0x1f00_0002, 0xcdef)
        XCTAssertEqual(try bus.readWord(0x1f00_0000), 0x12ab_cdef)
        try bus.writeDoubleword(0x1f00_0008, 0x0123_4567_89ab_cdef)
        XCTAssertEqual(try bus.readDoubleword(0x1f00_0008), 0x0123_4567_89ab_cdef)
        XCTAssertEqual(try bus.readWord(0x1f00_0008), 0x0123_4567)
        XCTAssertEqual(try bus.readWord(0x1f00_000c), 0x89ab_cdef)
    }

    func testSharedMemoryEndsAt128KiBWithoutAliasing() throws {
        let bus = makeBus(ExpressGraphics())
        try bus.writeWord(0x1f00_0000, 0x1234_5678)
        try bus.writeWord(0x1f01_fffc, 0xabcd_ef90)
        XCTAssertEqual(try bus.readWord(0x1f00_0000), 0x1234_5678)
        XCTAssertEqual(try bus.readWord(0x1f01_fffc), 0xabcd_ef90)
        XCTAssertEqual(try bus.readByte(0x1f01_ffff), 0x90)
        XCTAssertThrowsError(try bus.readWord(0x1f02_0000))
    }

    func testInvalidAccessDoesNotPartiallyWriteSharedMemory() {
        let graphics = ExpressGraphics()
        XCTAssertTrue(graphics.writeRegister(offset: 0x1fffc, byteCount: 4, value: 0x1234_5678))
        for width in [2, 4, 8] {
            XCTAssertNil(graphics.readRegister(offset: 0x1ffff, byteCount: width))
            XCTAssertFalse(graphics.writeRegister(offset: 0x1ffff, byteCount: width, value: .max))
        }
        for width in [-1, 0, 3, 16, Int.max] {
            XCTAssertNil(graphics.readRegister(offset: 0, byteCount: width))
            XCTAssertFalse(graphics.writeRegister(offset: 0, byteCount: width, value: .max))
        }
        XCTAssertNil(graphics.readRegister(offset: .max, byteCount: 4))
        XCTAssertFalse(graphics.writeRegister(offset: .max, byteCount: 4, value: .max))
        XCTAssertEqual(graphics.readRegister(offset: 0x1fffc, byteCount: 4), 0x1234_5678)
    }

    func testDirectDoublewordAccess() {
        let graphics = ExpressGraphics()
        XCTAssertTrue(graphics.writeRegister(offset: 0x1fff8, byteCount: 8, value: 0xfedc_ba98_7654_3210))
        XCTAssertEqual(graphics.readRegister(offset: 0x1fff8, byteCount: 8), 0xfedc_ba98_7654_3210)
    }

    func testUnimplementedRegistersAreNotReportedAsCompletedCommands() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        // A FIFO command before the microcode runs, the HQ2 DMA data port, and
        // the unused space between the board's registers are not implemented here.
        for offset: UInt32 in [0x40644, 0x6a068, 0x1f0000] {
            XCTAssertNil(graphics.readRegister(offset: offset, byteCount: 4))
            XCTAssertFalse(graphics.writeRegister(offset: offset, byteCount: 4, value: 1))
            XCTAssertThrowsError(try bus.readWord(0x1f00_0000 + offset))
            try bus.writeWord(0x1f00_0000 + offset, 1)
        }
        XCTAssertEqual(faults.count, 6)
        XCTAssertEqual(faults.filter { $0.wasWrite }.count, 3)
    }
    func testSlotAboveTheRegisterAreaAnswersTheEntryGraphicsProbe() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        // The probe the PROM runs with no bus error handler: two stores, a
        // load, then a compare that only an Entry graphics board satisfies.
        try bus.writeWord(0x1f3f_000c, 0x1234_5678)
        try bus.writeWord(0x1f3f_0000, 0)
        XCTAssertEqual(try bus.readWord(0x1f3f_0800), 0)
        XCTAssertNotEqual(try bus.readWord(0x1f3f_0014), 0x033c_0000)
        // The upper 2 MiB of the slot, every width; nothing is stored.
        XCTAssertEqual(try bus.readByte(0x1f20_0000), 0)
        XCTAssertEqual(try bus.readHalfword(0x1f3f_fffe), 0)
        XCTAssertEqual(try bus.readDoubleword(0x1f3f_fff8), 0)
        try bus.writeByte(0x1f3f_ffff, 0xff)
        XCTAssertEqual(try bus.readByte(0x1f3f_ffff), 0)
        XCTAssertTrue(faults.isEmpty)
        // Below it, unused addresses stay unsupported; so do accesses that
        // would run off the end of the slot.
        XCTAssertThrowsError(try bus.readWord(0x1f1f_fffc))
        try bus.writeWord(0x1f1f_fffc, 1)
        XCTAssertNil(graphics.readRegister(offset: 0x3f_fffd, byteCount: 4))
        XCTAssertFalse(graphics.writeRegister(offset: 0x3f_fffd, byteCount: 4, value: 0))
        XCTAssertNil(graphics.readRegister(offset: 0x20_0000, byteCount: 3))
        XCTAssertEqual(faults.count, 2)
    }

    func testRevisionProfileThroughByteAndWordBusReads() throws {
        let bus = makeBus(ExpressGraphics())
        for (address, expected): (UInt32, UInt32) in [(0x1f06_c000, 0x0b), (0x1f06_c004, 0x12)] {
            XCTAssertEqual(try bus.readByte(address), UInt8(expected))
            XCTAssertEqual(try bus.readWord(address), expected)
        }
        let rd0 = try bus.readWord(0x1f06_c000)
        let rd1 = try bus.readWord(0x1f06_c004)
        // Decode the provisional profile with the documented field masks.
        XCTAssertEqual(~rd0 & 0x0f, 4)
        XCTAssertEqual(~rd1 & 0x03, 1)
        XCTAssertEqual(rd1 & 0x10, 0x10)
        XCTAssertEqual(rd1 & 0x20, 0)
        XCTAssertEqual((rd0 >> 4) & 0x0f, 0)
    }

    func testRevisionAccessWidthsAndUnimplementedNeighbors() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        for offset: UInt32 in [0x6c000, 0x6c004] {
            for width in [-1, 0, 2, 3, 8, 16, Int.max] {
                XCTAssertNil(graphics.readRegister(offset: offset, byteCount: width))
            }
            XCTAssertThrowsError(try bus.readHalfword(0x1f00_0000 + offset))
        }
        for offset: UInt32 in [0x6bfff, 0x6c001, 0x6c002, 0x6c003, 0x6c005, 0x6c008, 0x6c00c] {
            XCTAssertNil(graphics.readRegister(offset: offset, byteCount: 1))
            XCTAssertNil(graphics.readRegister(offset: offset, byteCount: 4))
        }
    }

    func testBoardControlWritesKeepIdentityAndRejectUndocumentedValues() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        XCTAssertNil(graphics.boardConfiguration)
        XCTAssertTrue(graphics.videoControllerResetAsserted)
        for (offset, expected): (UInt32, UInt64) in [(0x6c000, 0x0b), (0x6c004, 0x12)] {
            for width in [1, 2, 4, 8] {
                XCTAssertFalse(graphics.writeRegister(offset: offset, byteCount: width, value: .max))
            }
            XCTAssertFalse(graphics.writeRegister(offset: offset, byteCount: 2, value: 1))
            XCTAssertEqual(graphics.readRegister(offset: offset, byteCount: 1), expected)
        }
        // Configuration values 0x47 and 0x07 only; reset control 0 and 1 only.
        try bus.writeByte(0x1f06_c000, 0x47)
        XCTAssertEqual(graphics.boardConfiguration, 0x47)
        try bus.writeWord(0x1f06_c000, 0x07)
        XCTAssertEqual(graphics.boardConfiguration, 0x07)
        try bus.writeByte(0x1f06_c004, 1)
        XCTAssertFalse(graphics.videoControllerResetAsserted)
        try bus.writeWord(0x1f06_c004, 0)
        XCTAssertTrue(graphics.videoControllerResetAsserted)
        XCTAssertTrue(faults.isEmpty)
        for value: UInt8 in [0x00, 0x01, 0x02, 0x46, 0x48, 0xff] { try bus.writeByte(0x1f06_c000, value) }
        for value: UInt8 in [0x02, 0x40, 0x47, 0xff] { try bus.writeByte(0x1f06_c004, value) }
        try bus.writeWord(0x1f06_c000, 0x4700_0000)
        XCTAssertEqual(faults.count, 11)
        XCTAssertTrue(faults.allSatisfy { $0.wasWrite })
        XCTAssertEqual(graphics.boardConfiguration, 0x07)
        XCTAssertTrue(graphics.videoControllerResetAsserted)
        XCTAssertEqual(try bus.readByte(0x1f06_c000), 0x0b)
        XCTAssertEqual(try bus.readWord(0x1f06_c004), 0x12)
    }

    func testClockPortLatchesCompleteFiftySixBitProgramming() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        func send(_ bytes: [UInt8], strobeAt: Int? = nil, word: Bool = false) throws {
            let last = strobeAt ?? bytes.count * 8 - 1
            for bit in 0...last {
                let value = (bytes[bit / 8] >> (bit % 8)) & 1 | (bit == last ? 2 : 0)
                if word { try bus.writeWord(0x1f06_c020, UInt32(value)) }
                else { try bus.writeByte(0x1f06_c020, value) }
            }
        }
        XCTAssertNil(graphics.clockProgram)
        // The 60 Hz and 72 Hz tables named in GR2.h, also what the -005 PROM sends.
        let sixty: [UInt8] = [0x00, 0x10, 0x00, 0x15, 0x18, 0x01, 0x0f]
        let seventyTwo: [UInt8] = [0x00, 0x00, 0x00, 0x04, 0x05, 0x04, 0x06]
        try send(sixty)
        XCTAssertEqual(graphics.clockProgram, sixty)
        try send(seventyTwo, word: true)
        XCTAssertEqual(graphics.clockProgram, seventyTwo)
        // Every bit position reaches its own place.
        for bit in 0..<56 {
            var bytes = [UInt8](repeating: 0, count: 7)
            bytes[bit / 8] = 1 << (bit % 8)
            try send(bytes)
            XCTAssertEqual(graphics.clockProgram, bytes)
        }
        // A strobe at any other length latches nothing and starts a new packet.
        try send(sixty, strobeAt: 54)
        XCTAssertNil(graphics.clockProgram)
        try send(sixty + [0xff], strobeAt: 56)
        XCTAssertNil(graphics.clockProgram)
        try send(sixty)
        XCTAssertEqual(graphics.clockProgram, sixty)
        XCTAssertTrue(faults.isEmpty)
        // Undocumented bits, widths and reads remain unsupported.
        try bus.writeByte(0x1f06_c020, 4)
        try bus.writeHalfword(0x1f06_c020, 1)
        XCTAssertThrowsError(try bus.readByte(0x1f06_c020))
        XCTAssertThrowsError(try bus.readWord(0x1f06_c020))
        XCTAssertEqual(faults.count, 4)
        XCTAssertEqual(graphics.clockProgram, sixty)
        XCTAssertEqual(ExpressGraphics().clockProgram, nil)
    }

    func testThreeColorChannelsFollowTheDocumentedInitializationSequence() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        let channelAddresses: [UInt32] = [0x1f06_c0a0, 0x1f06_c0c0, 0x1f06_c0e0]
        for (channel, base) in channelAddresses.enumerated() {
            // Read mask, blink mask, command (5:1 multiplex, palette, overlay 0), test.
            for (register, value): (UInt8, UInt8) in [(4, 0), (5, 0), (6, 0xc1), (7, 0)] {
                try bus.writeByte(base, register)
                try bus.writeByte(base + 8, value)
            }
            try bus.writeByte(base, 0)
            for level in 0...255 { try bus.writeByte(base + 4, UInt8(level) ^ UInt8(channel)) }
            try bus.writeByte(base, 0)
            for level: UInt8 in 0..<4 { try bus.writeByte(base + 0xc, level &+ UInt8(channel)) }
            // Unblank, as a word write.
            try bus.writeWord(base, 4)
            try bus.writeWord(base + 8, 0xff)
        }
        XCTAssertTrue(faults.isEmpty)
        for (channel, base) in channelAddresses.enumerated() {
            let converter = graphics.colorChannels[channel]
            XCTAssertEqual(converter.readMask, 0xff)
            XCTAssertEqual(converter.blinkMask, 0)
            XCTAssertEqual(converter.commandRegister, 0xc1)
            XCTAssertEqual(converter.testRegister, 0)
            XCTAssertEqual(converter.paletteMemory, (0...255).map { UInt8($0) ^ UInt8(channel) })
            XCTAssertEqual(converter.overlayPalette, (0..<4).map { UInt8($0) &+ UInt8(channel) })
            // Readback through the bus, with the same address stepping.
            XCTAssertEqual(try bus.readByte(base), 4)
            XCTAssertEqual(try bus.readByte(base + 8), 0xff)
            try bus.writeByte(base, 6)
            XCTAssertEqual(try bus.readWord(base + 8), 0xc1)
            try bus.writeByte(base, 0xfe)
            XCTAssertEqual(try bus.readByte(base + 4), 0xfe ^ UInt8(channel))
            XCTAssertEqual(try bus.readByte(base + 4), 0xff ^ UInt8(channel))
            XCTAssertEqual(try bus.readByte(base), 0)
            XCTAssertEqual(try bus.readByte(base + 0xc), UInt8(channel))
            XCTAssertEqual(try bus.readByte(base), 1)
        }
        XCTAssertTrue(faults.isEmpty)
    }

    func testColorChannelRejectsReservedAddressesWidthsAndUnusedWindow() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        // Control registers exist at addresses 4...7 only; overlay at 0...3 only.
        for address: UInt8 in [0, 3, 8, 0xff] {
            try bus.writeByte(0x1f06_c0a0, address)
            try bus.writeByte(0x1f06_c0a8, 0x55)
            XCTAssertThrowsError(try bus.readByte(0x1f06_c0a8))
        }
        for address: UInt8 in [4, 0x80, 0xff] {
            try bus.writeByte(0x1f06_c0a0, address)
            try bus.writeByte(0x1f06_c0ac, 0x55)
            XCTAssertThrowsError(try bus.readByte(0x1f06_c0ac))
            XCTAssertEqual(try bus.readByte(0x1f06_c0a0), address)
        }
        XCTAssertEqual(faults.count, 14)
        faults.removeAll()
        try bus.writeHalfword(0x1f06_c0a0, 4)
        try bus.writeWord(0x1f06_c0a0, 0x100)
        XCTAssertThrowsError(try bus.readHalfword(0x1f06_c0a0))
        for offset: UInt32 in [0x6c0a1, 0x6c0a3, 0x6c0b0, 0x6c0bc, 0x6c0d0, 0x6c0fc, 0x6c060, 0x6c080] {
            XCTAssertNil(graphics.readRegister(offset: offset, byteCount: 1))
            XCTAssertNil(graphics.readRegister(offset: offset, byteCount: 4))
            XCTAssertFalse(graphics.writeRegister(offset: offset, byteCount: 1, value: 0))
            XCTAssertFalse(graphics.writeRegister(offset: offset, byteCount: 4, value: 0))
        }
        XCTAssertEqual(faults.count, 3)
        XCTAssertEqual(graphics.colorChannels[0].addressRegister, 0xff)
        XCTAssertEqual(graphics.colorChannels[0].paletteMemory, [UInt8](repeating: 0, count: 256))
        XCTAssertEqual(graphics.colorChannels[0].overlayPalette, [0, 0, 0, 0])
        XCTAssertEqual(graphics.colorChannels[1].addressRegister, 0)
    }

    func testVideoTimingControllerPortsMoveBytesAndSixteenBitDataWithAddressStepping() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        func setAddress(_ address: UInt16) throws {
            try bus.writeByte(0x1f06_c054, UInt8(address >> 8))
            try bus.writeByte(0x1f06_c050, UInt8(address & 0xff))
        }
        // System control is a plain byte.
        XCTAssertEqual(try bus.readByte(0x1f06_c058), 0)
        try bus.writeByte(0x1f06_c058, 0x01)
        XCTAssertEqual(graphics.videoTimingController.systemControl, 0x01)
        try bus.writeWord(0x1f06_c058, 0x3c)
        XCTAssertEqual(try bus.readByte(0x1f06_c058), 0x3c)
        // Table memory: sixteen bits a transfer, high byte first, address + 2.
        try setAddress(0x0800)
        try bus.writeHalfword(0x1f06_c048, 0x2c64)
        try bus.writeHalfword(0x1f06_c048, 0xcc07)
        XCTAssertEqual(try bus.readByte(0x1f06_c054), 0x08)
        XCTAssertEqual(try bus.readByte(0x1f06_c050), 0x04)
        XCTAssertEqual(Array(graphics.videoTimingController.tableMemory[0x0800..<0x0804]), [0x2c, 0x64, 0xcc, 0x07])
        try setAddress(0x0800)
        XCTAssertEqual(try bus.readHalfword(0x1f06_c048), 0x2c64)
        XCTAssertEqual(try bus.readWord(0x1f06_c048), 0xcc07)
        // 32 KiB of table memory: the last word, then the address wraps into it again.
        try setAddress(0x7ffe)
        try bus.writeHalfword(0x1f06_c048, 0x1234)
        try bus.writeHalfword(0x1f06_c048, 0x5678)
        XCTAssertEqual(graphics.videoTimingController.addressPointer, 0x8002)
        XCTAssertEqual(graphics.videoTimingController.sixteenBitTableMemoryWord(at: 0x7ffe), 0x1234)
        XCTAssertEqual(graphics.videoTimingController.sixteenBitTableMemoryWord(at: 0), 0x5678)
        // Internal registers: display-ID pointers, and the eleven- and
        // twelve-bit cursor position registers keep only their own bits.
        try setAddress(0x40)
        try bus.writeHalfword(0x1f06_c040, 0x0b00)
        try bus.writeHalfword(0x1f06_c040, 0x1300)
        try bus.writeHalfword(0x1f06_c040, 0xff04)
        XCTAssertEqual(graphics.videoTimingController.sixteenBitInternalRegister(at: 0x40), 0x0b00)
        XCTAssertEqual(graphics.videoTimingController.sixteenBitInternalRegister(at: 0x42), 0x1300)
        XCTAssertEqual(graphics.videoTimingController.sixteenBitInternalRegister(at: 0x44), 0xff04)
        try setAddress(0x22)
        try bus.writeHalfword(0x1f06_c040, 0xffff)
        try bus.writeHalfword(0x1f06_c040, 0xffff)
        try setAddress(0x22)
        XCTAssertEqual(try bus.readHalfword(0x1f06_c040), 0x07ff)
        XCTAssertEqual(try bus.readHalfword(0x1f06_c040), 0x0fff)
        XCTAssertEqual(graphics.videoTimingController.addressPointer, 0x26)
        // Revision probe: address 5, then the test register's low three bits.
        try setAddress(5)
        XCTAssertEqual(try bus.readByte(0x1f06_c04c) & 7, 2)
        XCTAssertTrue(faults.isEmpty)
    }

    func testVideoTimingControllerRejectsUndocumentedAccesses() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        // Data ports are sixteen bits wide; byte ports are not halfword ports.
        try bus.writeByte(0x1f06_c048, 0x12)
        try bus.writeByte(0x1f06_c040, 0x12)
        try bus.writeWord(0x1f06_c048, 0x1_0000)
        try bus.writeHalfword(0x1f06_c058, 1)
        try bus.writeHalfword(0x1f06_c050, 1)
        try bus.writeWord(0x1f06_c054, 0x100)
        XCTAssertThrowsError(try bus.readByte(0x1f06_c048))
        XCTAssertThrowsError(try bus.readHalfword(0x1f06_c058))
        // The test register answers the revision probe only and is read-only.
        XCTAssertThrowsError(try bus.readByte(0x1f06_c04c))
        try bus.writeByte(0x1f06_c04c, 0)
        // Display-mode port and the unused word are not modelled.
        try bus.writeByte(0x1f06_c044, 0)
        XCTAssertThrowsError(try bus.readByte(0x1f06_c044))
        try bus.writeByte(0x1f06_c05c, 0)
        XCTAssertThrowsError(try bus.readWord(0x1f06_c05c))
        XCTAssertThrowsError(try bus.readByte(0x1f06_c041))
        // Internal registers end at 0xff.
        try bus.writeByte(0x1f06_c054, 0x01)
        try bus.writeHalfword(0x1f06_c040, 0xffff)
        XCTAssertThrowsError(try bus.readHalfword(0x1f06_c040))
        XCTAssertEqual(faults.count, 17)
        XCTAssertEqual(graphics.videoTimingController.addressPointer, 0x0100)
        XCTAssertEqual(graphics.videoTimingController.systemControl, 0)
        XCTAssertEqual(graphics.videoTimingController.internalRegisters, [UInt8](repeating: 0, count: 0x100))
        XCTAssertEqual(graphics.videoTimingController.tableMemory, [UInt8](repeating: 0, count: 0x8000))
    }

    func testColorMappingControllersTakeBroadcastAndIndividualWrites() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        func setAddress(_ address: UInt16, window: UInt32 = 0x1f06_c1a0) throws {
            try bus.writeByte(window + 0x10, UInt8(address & 0xff))
            try bus.writeByte(window + 0x14, UInt8(address >> 8))
        }
        // The sequence the -005 PROM sends: mode word for display ID 0, then
        // blackout colour, popup page and cursor page.
        try setAddress(0)
        try bus.writeWord(0x1f06_c1a4, 0x8200_0000)
        try setAddress(0)
        for value: UInt8 in [0, 0, 0, 0x0e, 0] { try bus.writeByte(0x1f06_c1a0, value) }
        // Colour table: three bytes an entry, or one packed word.
        try setAddress(0x1ffe)
        for component: UInt8 in [0x11, 0x22, 0x33] { try bus.writeByte(0x1f06_c1a8, component) }
        try bus.writeWord(0x1f06_c1a8, 0x4455_66ff)
        try bus.writeWord(0x1f06_c1a8, 0x7788_9900)
        for controller in graphics.colorMappingControllers {
            XCTAssertEqual(controller.displayModes[0], 0x8200_0000)
            XCTAssertEqual(controller.displayModes[1], 0)
            XCTAssertEqual(controller.miscellaneousRegisters, [0, 0, 0, 0x0e, 0, 0, 0])
            XCTAssertEqual(controller.colorLookupTable[0x1ffe], 0x11_2233)
            XCTAssertEqual(controller.colorLookupTable[0x1fff], 0x44_5566)
            XCTAssertEqual(controller.colorLookupTable[0], 0x77_8899)
            XCTAssertEqual(controller.addressPointer, 1)
        }
        // A new address discards a partly received entry.
        try setAddress(0x100)
        try bus.writeByte(0x1f06_c1a8, 0xaa)
        try bus.writeByte(0x1f06_c1a8, 0xbb)
        try setAddress(0x101)
        for component: UInt8 in [1, 2, 3] { try bus.writeByte(0x1f06_c1a8, component) }
        XCTAssertEqual(graphics.colorMappingControllers[4].colorLookupTable[0x100], 0)
        XCTAssertEqual(graphics.colorMappingControllers[4].colorLookupTable[0x101], 0x01_0203)
        // Each window reaches its own controller only.
        for index in 0..<5 {
            let window = 0x1f06_c100 + UInt32(index) * 0x20
            try setAddress(UInt16(index + 1) * 4, window: window)
            try bus.writeWord(window + 4, 0x0100_0000 * UInt32(index + 1))
            XCTAssertEqual(try bus.readByte(window + 0x10), UInt8(index + 2) * 4)
            XCTAssertEqual(try bus.readWord(window + 0x14), 0)
            XCTAssertEqual(try bus.readByte(window + 0x1c), 0x02)
        }
        for (index, controller) in graphics.colorMappingControllers.enumerated() {
            for displayIdentifier in 1...5 {
                XCTAssertEqual(controller.displayModes[displayIdentifier],
                               displayIdentifier == index + 1 ? 0x0100_0000 * UInt32(index + 1) : 0)
            }
        }
        XCTAssertTrue(faults.isEmpty)
    }

    func testColorMappingControllerRejectsUndocumentedAccesses() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        // Mode words are 32 bits at display ID times four, 32 display IDs.
        try bus.writeByte(0x1f06_c104, 1)
        try bus.writeHalfword(0x1f06_c104, 1)
        try bus.writeByte(0x1f06_c110, 2)
        try bus.writeWord(0x1f06_c104, 1)
        try bus.writeByte(0x1f06_c110, 0x80)
        try bus.writeWord(0x1f06_c104, 1)
        // Seven miscellaneous registers.
        try bus.writeByte(0x1f06_c110, 7)
        try bus.writeByte(0x1f06_c100, 1)
        // Thirteen address bits; colour bytes are bytes.
        try bus.writeByte(0x1f06_c114, 0x20)
        try bus.writeHalfword(0x1f06_c108, 1)
        // Signature, byte counter and status writes, and data readback.
        for port: UInt32 in [0x0c, 0x18, 0x1c] { try bus.writeByte(0x1f06_c100 + port, 0) }
        for port: UInt32 in [0x00, 0x04, 0x08, 0x0c, 0x18] {
            XCTAssertThrowsError(try bus.readWord(0x1f06_c100 + port))
        }
        XCTAssertThrowsError(try bus.readHalfword(0x1f06_c11c))
        XCTAssertEqual(faults.count, 16)
        faults.removeAll()
        // The broadcast window does not answer reads; a broadcast write that
        // only some controllers can take is reported.
        XCTAssertThrowsError(try bus.readByte(0x1f06_c1bc))
        XCTAssertThrowsError(try bus.readByte(0x1f06_c1b0))
        try bus.writeByte(0x1f06_c130, 0)
        try bus.writeByte(0x1f06_c1a0, 0x5a)
        XCTAssertEqual(faults.count, 3)
        XCTAssertEqual(graphics.colorMappingControllers[0].miscellaneousRegisters, [UInt8](repeating: 0, count: 7))
        XCTAssertEqual(graphics.colorMappingControllers[1].miscellaneousRegisters, [0x5a, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(graphics.colorMappingControllers[0].addressPointer, 7)
        XCTAssertEqual(graphics.colorMappingControllers[0].displayModes, [UInt32](repeating: 0, count: 32))
        XCTAssertEqual(graphics.colorMappingControllers[0].colorLookupTable, [UInt32](repeating: 0, count: 0x2000))
    }

    func testHQ2MicrocodeUploadReadbackAndIsolation() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        let second = ExpressGraphics()
        try bus.writeWord(0x1f00_0000, 0x1357_9bdf)
        for index: UInt32 in 0..<8192 {
            let address = 0x1f06_0000 + index * 4
            XCTAssertEqual(try bus.readWord(address), 0)
            try bus.writeWord(address, 0xa500_0000 ^ (index &* 0x0101_0101))
        }
        for index: UInt32 in 0..<8192 {
            XCTAssertEqual(try bus.readWord(0x1f06_0000 + index * 4),
                           0xa500_0000 ^ (index &* 0x0101_0101))
            XCTAssertEqual(second.readRegister(offset: 0x60000 + index * 4, byteCount: 4), 0)
        }
        for bit in 0..<32 {
            let value = UInt32(1) << bit
            try bus.writeWord(0x1f06_7ffc, value)
            XCTAssertEqual(try bus.readWord(0x1f06_7ffc), value)
        }
        XCTAssertTrue(graphics.writeRegister(offset: 0x60000, byteCount: 4,
                                             value: 0xdead_beef_1234_5678))
        XCTAssertEqual(try bus.readWord(0x1f06_0000), 0x1234_5678)
        XCTAssertEqual(try bus.readWord(0x1f00_0000), 0x1357_9bdf)
        XCTAssertEqual(try bus.readWord(0x1f06_a07c), 0xdead_beef)
    }

    func testHQ2MicrocodeRejectsInvalidAccessWithoutMutation() {
        let graphics = ExpressGraphics()
        for offset: UInt32 in [0x60000, 0x60004, 0x67ffc] {
            XCTAssertTrue(graphics.writeRegister(offset: offset, byteCount: 4, value: 0x1234_5678))
            for width in [-1, 0, 1, 2, 3, 8, 16, Int.max] {
                XCTAssertNil(graphics.readRegister(offset: offset, byteCount: width))
                XCTAssertFalse(graphics.writeRegister(offset: offset, byteCount: width, value: .max))
            }
        }
        for offset: UInt32 in [0x5fffc, 0x5ffff, 0x60001, 0x60002, 0x60003,
                               0x67ffd, 0x67ffe, 0x67fff, .max] {
            XCTAssertNil(graphics.readRegister(offset: offset, byteCount: 4))
            XCTAssertFalse(graphics.writeRegister(offset: offset, byteCount: 4, value: .max))
        }
        for offset: UInt32 in [0x60000, 0x60004, 0x67ffc] {
            XCTAssertEqual(graphics.readRegister(offset: offset, byteCount: 4), 0x1234_5678)
        }
    }

    func testHQ2MicrocodeObserverAndUnsupportedControlWrites() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var accesses = [ExpressGraphics.RegisterAccess]()
        var faults = [PhysicalBusFault]()
        graphics.registerAccessHandler = { accesses.append($0) }
        bus.busFaultObserver = { faults.append($0) }
        try bus.writeWord(0x1f06_0000, 0x89ab_cdef)
        XCTAssertEqual(try bus.readWord(0x1f06_0000), 0x89ab_cdef)
        XCTAssertEqual(accesses.count, 2)
        XCTAssertTrue(accesses.allSatisfy { $0.handled && $0.offset == 0x60000 && $0.byteCount == 4 })
        XCTAssertTrue(accesses[0].wasWrite)
        XCTAssertFalse(accesses[1].wasWrite)
        XCTAssertEqual(accesses[1].value, 0x89ab_cdef)
        XCTAssertTrue(faults.isEmpty)
        accesses.removeAll()
        // Upload does not enable execution or fake FIFO completion: the DMA
        // port, the interrupt register and the command FIFO stay unsupported.
        for offset: UInt32 in [0x6a068, 0x6a074, 0x40644] {
            try bus.writeWord(0x1f00_0000 + offset, 1)
            XCTAssertThrowsError(try bus.readWord(0x1f00_0000 + offset))
        }
        XCTAssertEqual(accesses.count, 6)
        XCTAssertTrue(accesses.allSatisfy { !$0.handled })
        XCTAssertEqual(faults.count, 6)
        XCTAssertEqual(try bus.readWord(0x1f06_0000), 0x89ab_cdef)
    }

    func testGeometryEngineCountAndRevisionProbesFindOneEngine() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        let patterns: [(word: UInt32, value: UInt32)] = [(0, 0x1f1f_1f1f), (31, 0x2e2e_2e2e), (63, 0x3d3d_3d3d),
                                                         (95, 0x4c4c_4c4c), (127, 0x5b5b_5b5b)]
        // The count probe: only installed engines keep the five patterns.
        var highestEngineKeepingPatterns = 0
        for engine: UInt32 in 0..<8 {
            let window = 0x1f06_8000 + engine * 0x400
            for pattern in patterns { try bus.writeWord(window + pattern.word * 4, pattern.value) }
            if try patterns.allSatisfy({ try bus.readWord(window + $0.word * 4) == $0.value }) {
                highestEngineKeepingPatterns = Int(engine)
            } else {
                for pattern in patterns { XCTAssertEqual(try bus.readWord(window + pattern.word * 4), 0) }
            }
        }
        XCTAssertEqual(highestEngineKeepingPatterns + 1, 1)
        // The revision probe: clear window word 0xfd, then bits 7...5.
        try bus.writeWord(0x1f06_83f4, 0)
        XCTAssertEqual((try bus.readWord(0x1f06_83f4) & 0xff) >> 5, 1)
        try bus.writeWord(0x1f06_83f4, 0xffff_ffff)
        XCTAssertEqual(try bus.readWord(0x1f06_83f4), 0x3f)
        XCTAssertEqual(try bus.readWord(0x1f06_87f4), 0)
        // Every other word of the first window is plain memory.
        for word: UInt32 in [1, 0x3f, 0xf7, 0xfc, 0xfe, 0xff] {
            try bus.writeWord(0x1f06_8000 + word * 4, 0xa5a5_0000 | word)
            XCTAssertEqual(try bus.readWord(0x1f06_8000 + word * 4), 0xa5a5_0000 | word)
        }
        XCTAssertTrue(faults.isEmpty)
        for width in [1, 2, 8] {
            XCTAssertNil(graphics.readRegister(offset: 0x68000, byteCount: width))
            XCTAssertFalse(graphics.writeRegister(offset: 0x68000, byteCount: width, value: 0))
        }
        XCTAssertNil(graphics.readRegister(offset: 0x68002, byteCount: 4))
        XCTAssertEqual(try bus.readWord(0x1f06_8000), 0x1f1f_1f1f)
    }

    func testCommandEngineConfigurationRegistersAndStatus() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        // What the -005 PROM writes after counting one geometry engine.
        let configuration: [(address: UInt32, value: UInt32)] = [
            (0x1f06_a044, 1), (0x1f06_a080, 0x10), (0x1f06_a054, 0x64),
            (0x1f06_a058, 0x0a), (0x1f06_a05c, 0x28), (0x1f06_a060, 1)]
        for register in configuration { try bus.writeWord(register.address, register.value) }
        for register in configuration { XCTAssertEqual(try bus.readWord(register.address), register.value) }
        for index: UInt32 in 0..<16 { try bus.writeWord(0x1f06_a000 + index * 4, 0x8000_0288 + index) }
        for index: UInt32 in 0..<16 {
            XCTAssertEqual(try bus.readWord(0x1f06_a000 + index * 4), 0x8000_0288 + index)
        }
        XCTAssertEqual(graphics.commandEngine.attributeJumpTable, (0..<16).map { 0x8000_0288 + UInt32($0) })
        // Revision 2 in bits 31...23, command FIFO at its low watermark, no finish flags.
        let version = try bus.readWord(0x1f06_a040)
        XCTAssertEqual(version >> 23, 2)
        XCTAssertEqual(version & 0x007f_ffff, 0x2000)
        XCTAssertEqual(try bus.readWord(0x1f06_a06c), 0x0002_0000)
        XCTAssertFalse(graphics.commandEngine.microcodeReleased)
        try bus.writeWord(0x1f06_a078, 0)
        XCTAssertTrue(graphics.commandEngine.microcodeReleased)
        XCTAssertTrue(faults.isEmpty)
        // Read-only, write-only and narrower accesses.
        try bus.writeWord(0x1f06_a040, 0)
        try bus.writeWord(0x1f06_a06c, 0)
        try bus.writeWord(0x1f06_a070, 0x1_0000)
        try bus.writeByte(0x1f06_a044, 1)
        try bus.writeHalfword(0x1f06_a000, 1)
        XCTAssertThrowsError(try bus.readWord(0x1f06_a078))
        XCTAssertThrowsError(try bus.readByte(0x1f06_a040))
        XCTAssertThrowsError(try bus.readWord(0x1f06_a084))
        XCTAssertEqual(faults.count, 8)
        XCTAssertEqual(try bus.readWord(0x1f06_a040), version)
        XCTAssertEqual(try bus.readWord(0x1f06_a07c), 0xdead_beef)
    }

    func testFinishFlagsAndDMASynchronizationSourceShowInTheVersionRegister() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        let idleVersion: UInt32 = 2 << 23 | 0x2000
        XCTAssertEqual(try bus.readWord(0x1f06_a040), idleVersion)
        // Flag 1 in bit 2, flag 2 in bit 1, flag 3 in bit 0; flag 3's port
        // is 0x1000 above the other registers.
        for (port, versionBit): (UInt32, UInt32) in [(0x1f06_a048, 4), (0x1f06_a04c, 2), (0x1f06_b000, 1)] {
            try bus.writeWord(port, 1)
            XCTAssertEqual(try bus.readWord(port), 1)
            XCTAssertEqual(try bus.readWord(0x1f06_a040), idleVersion | versionBit)
            try bus.writeWord(port, 0)
            XCTAssertEqual(try bus.readWord(port), 0)
            XCTAssertEqual(try bus.readWord(0x1f06_a040), idleVersion)
        }
        // The DMA synchronisation source reads back in version bits 4...3.
        for source: UInt32 in [1, 2, 3, 0] {
            try bus.writeWord(0x1f06_a050, source)
            XCTAssertEqual(try bus.readWord(0x1f06_a050), source)
            XCTAssertEqual(try bus.readWord(0x1f06_a040), idleVersion | source << 3)
        }
        XCTAssertTrue(faults.isEmpty)
        // Other values, widths and neighbours.
        for port: UInt32 in [0x1f06_a048, 0x1f06_a04c, 0x1f06_b000] { try bus.writeWord(port, 2) }
        try bus.writeWord(0x1f06_a050, 4)
        try bus.writeByte(0x1f06_b000, 0)
        try bus.writeWord(0x1f06_b004, 0)
        XCTAssertThrowsError(try bus.readWord(0x1f06_affc))
        XCTAssertThrowsError(try bus.readByte(0x1f06_b000))
        XCTAssertEqual(faults.count, 8)
        XCTAssertEqual(try bus.readWord(0x1f06_a040), idleVersion)
    }

    func testGeometryMicrocodeLoadCommitsAndProgramCounterWriteReadsBack() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        func microword(_ programCounter: UInt32) -> [UInt32] {
            (0..<5).map { 0xf000_0000 | programCounter << 8 | UInt32($0) ^ (programCounter &* 0x0101_0101) }
        }
        let programCounters: [UInt32] = [0, 1, 0x0a, 0x7fff, 0x8000, 0xffff]
        for programCounter in programCounters {
            let words = microword(programCounter)
            try bus.writeWord(0x1f06_a070, programCounter)
            for stagingIndex: UInt32 in 0..<4 {
                try bus.writeWord(0x1f06_83e0 + stagingIndex * 4, words[Int(stagingIndex)])
            }
            try bus.writeWord(0x1f06_a064, words[4])
        }
        // Disturb the staging registers; a program counter write restores them.
        for stagingIndex: UInt32 in 0..<4 { try bus.writeWord(0x1f06_83e0 + stagingIndex * 4, 0) }
        for programCounter in programCounters.reversed() {
            let words = microword(programCounter)
            try bus.writeWord(0x1f06_a070, programCounter)
            XCTAssertEqual(try bus.readWord(0x1f06_a070), programCounter)
            XCTAssertEqual(try bus.readWord(0x1f06_a06c), 0x0002_0000 | programCounter)
            XCTAssertEqual(try bus.readWord(0x1f06_a064), words[4] & 0x03df_ffff)
            for stagingIndex: UInt32 in 0..<4 {
                XCTAssertEqual(try bus.readWord(0x1f06_83e0 + stagingIndex * 4), words[Int(stagingIndex)])
            }
        }
        // A program counter nothing was loaded at reads back zero.
        try bus.writeWord(0x1f06_a070, 2)
        XCTAssertEqual(try bus.readWord(0x1f06_a064), 0)
        for stagingIndex: UInt32 in 0..<4 { XCTAssertEqual(try bus.readWord(0x1f06_83e0 + stagingIndex * 4), 0) }
        XCTAssertTrue(faults.isEmpty)
        // Neither microcode store disturbs the other or the shared memory.
        XCTAssertEqual(try bus.readWord(0x1f06_0000), 0)
        XCTAssertEqual(try bus.readWord(0x1f00_0000), 0)
    }

    // MARK: Command FIFO and text console drawing

    private func sendCommand(_ bus: PhysicalAddressSpace, _ command: UInt32, _ arguments: [Int32],
                             dataWord: UInt32 = 0) throws {
        try bus.writeWord(0x1f04_0000 + command * 4, UInt32(bitPattern: arguments[0]))
        for argument in arguments.dropFirst() {
            try bus.writeWord(0x1f04_0000 + dataWord * 4, UInt32(bitPattern: argument))
        }
    }

    func testTextportCommandsWaitForReleasedMicrocodeThenFillBoxesAndPoints() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        try bus.writeWord(0x1f04_0644, 1)
        XCTAssertEqual(faults.count, 1)
        XCTAssertNil(graphics.textportCommandInterpreter.initializationArgument)
        faults.removeAll()
        try bus.writeWord(0x1f06_a078, 0)
        try sendCommand(bus, 401, [1])
        XCTAssertEqual(graphics.textportCommandInterpreter.initializationArgument, 1)
        // Colour 5, inclusive box (10, 20)...(12, 21); arguments at word 0.
        try sendCommand(bus, 402, [5])
        try sendCommand(bus, 405, [10, 20, 12, 21])
        for y in 18...23 {
            for x in 8...14 {
                XCTAssertEqual(graphics.frameBuffer.pixelWord(x: x, y: y),
                               (10...12).contains(x) && (20...21).contains(y) ? 5 : 0, "(\(x), \(y))")
            }
        }
        // Corners in the other order, arguments at word 479, colour index is eight bits.
        try sendCommand(bus, 402, [0x1a7])
        try sendCommand(bus, 405, [33, 41, 30, 40], dataWord: 479)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 30, y: 40), 0xa7)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 33, y: 41), 0xa7)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 34, y: 41), 0)
        // One point; the four screen corners; boxes are clipped to the screen.
        try sendCommand(bus, 404, [100, 200])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 100, y: 200), 0xa7)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 101, y: 200), 0)
        try sendCommand(bus, 402, [9])
        try sendCommand(bus, 405, [-5, -5, 0, 0])
        try sendCommand(bus, 405, [1279, 1023, 5000, 5000])
        try sendCommand(bus, 404, [1280, 0])
        try sendCommand(bus, 404, [0, 1024])
        try sendCommand(bus, 404, [-1, 5])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 0, y: 0), 9)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 1279, y: 1023), 9)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 1, y: 0), 0)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 1278, y: 1023), 0)
        XCTAssertEqual(graphics.frameBuffer.pixelWords.filter { $0 != 0 }.count, 6 + 8 + 1 + 2)
        // A whole-screen clear, and re-initialization resets colour and position.
        try sendCommand(bus, 405, [0, 0, 1279, 1023])
        XCTAssertTrue(graphics.frameBuffer.pixelWords.allSatisfy { $0 == 9 })
        try sendCommand(bus, 406, [7, 8])
        try sendCommand(bus, 401, [2])
        XCTAssertEqual(graphics.textportCommandInterpreter.currentColorIndex, 0)
        XCTAssertEqual(graphics.textportCommandInterpreter.characterPositionX, 0)
        XCTAssertEqual(graphics.textportCommandInterpreter.characterPositionY, 0)
        XCTAssertEqual(graphics.textportCommandInterpreter.completedCommandCounts[.fillRectangle], 5)
        XCTAssertTrue(faults.isEmpty)
    }

    func testTextportCharactersDrawSetBitsBottomRowFirstAndAdvanceThePosition() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        try bus.writeWord(0x1f06_a078, 0)
        try sendCommand(bus, 401, [1])
        try sendCommand(bus, 402, [7])
        try sendCommand(bus, 406, [100, 200])
        func character(width: Int32, height: Int32, rowFormat: Int32, originX: Int32, originY: Int32,
                       advanceX: Int32, advanceY: Int32, rows: [UInt32]) -> [Int32] {
            [width, height, rowFormat, originX, originY, advanceX, advanceY]
                + (rows + [UInt32](repeating: 0, count: 18 - rows.count)).map { Int32(bitPattern: $0) }
        }
        // Sixteen-bit rows: the most significant bit is the leftmost pixel.
        try sendCommand(bus, 408, character(width: 8, height: 3, rowFormat: 1, originX: 0, originY: 0,
                                            advanceX: 9, advanceY: 0, rows: [0x8100, 0x4200, 0xff00]))
        let expectedColumnsByRow: [Int: Set<Int>] = [200: [100, 107], 201: [101, 106], 202: Set(100...107)]
        for y in 198...204 {
            for x in 98...110 {
                XCTAssertEqual(graphics.frameBuffer.pixelWord(x: x, y: y),
                               expectedColumnsByRow[y]?.contains(x) == true ? 7 : 0, "(\(x), \(y))")
            }
        }
        XCTAssertEqual(graphics.textportCommandInterpreter.characterPositionX, 109)
        XCTAssertEqual(graphics.textportCommandInterpreter.characterPositionY, 200)
        // The origin moves the bitmap left and down; bits beyond the width are not drawn.
        try sendCommand(bus, 402, [3])
        try sendCommand(bus, 408, character(width: 4, height: 1, rowFormat: 1, originX: 9, originY: 50,
                                            advanceX: -109, advanceY: 100, rows: [0xffff]), dataWord: 479)
        for x in 98...106 {
            XCTAssertEqual(graphics.frameBuffer.pixelWord(x: x, y: 150), (100...103).contains(x) ? 3 : 0)
        }
        XCTAssertEqual(graphics.textportCommandInterpreter.characterPositionX, 0)
        XCTAssertEqual(graphics.textportCommandInterpreter.characterPositionY, 300)
        // Thirty-two-bit rows for wide characters; narrow ones are read from the low half.
        try sendCommand(bus, 408, character(width: 20, height: 1, rowFormat: 2, originX: 0, originY: 0,
                                            advanceX: 0, advanceY: 0, rows: [0x8000_1000]))
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 0, y: 300), 3)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 19, y: 300), 3)
        XCTAssertEqual((1...18).map { graphics.frameBuffer.pixelWord(x: $0, y: 300) }, [UInt32](repeating: 0, count: 18))
        try sendCommand(bus, 408, character(width: 8, height: 1, rowFormat: 2, originX: -40, originY: 0,
                                            advanceX: 0, advanceY: 0, rows: [0xffff_0100]))
        XCTAssertEqual((40...48).map { graphics.frameBuffer.pixelWord(x: $0, y: 300) }, [0, 0, 0, 0, 0, 0, 0, 3, 0])
        XCTAssertTrue(faults.isEmpty)
        // Sizes and row formats outside the documented limits draw nothing.
        let pixelsBefore = graphics.frameBuffer.pixelWords
        for (width, height, rowFormat): (Int32, Int32, Int32) in [(33, 1, 1), (8, 19, 1), (8, 1, 0), (8, 1, 3), (-1, 1, 1)] {
            try sendCommand(bus, 408, character(width: width, height: height, rowFormat: rowFormat, originX: 0,
                                                originY: 0, advanceX: 5, advanceY: 5, rows: [0xffff_ffff]))
        }
        XCTAssertEqual(faults.count, 5)
        XCTAssertEqual(graphics.frameBuffer.pixelWords, pixelsBefore)
        XCTAssertEqual(graphics.textportCommandInterpreter.characterPositionX, 0)
        XCTAssertEqual(graphics.textportCommandInterpreter.completedCommandCounts[.drawCharacter], 4)
    }

    func testTextportRectangleCopyCountsFromTheTopAndSurvivesOverlap() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        try bus.writeWord(0x1f06_a078, 0)
        try sendCommand(bus, 401, [1])
        // A 4 x 3 block with a different colour in every pixel; its top edge
        // is 10 lines below the top of the screen (bottom-up rows 1011...1013).
        for row in 0..<3 {
            for column in 0..<4 {
                try sendCommand(bus, 402, [Int32(1 + row * 4 + column)])
                try sendCommand(bus, 404, [Int32(50 + column), Int32(1013 - row)])
            }
        }
        func block(leftX: Int, topDownY: Int) -> [UInt32] {
            (0..<3).flatMap { row in (0..<4).map { graphics.frameBuffer.pixelWord(x: leftX + $0, y: 1023 - topDownY - row) } }
        }
        let original = (1...12).map { UInt32($0) }
        XCTAssertEqual(block(leftX: 50, topDownY: 10), original)
        // Word length and line limit, source x and y, width and height, destination x and y.
        try sendCommand(bus, 409, [1, 4864, 50, 10, 4, 3, 300, 500])
        XCTAssertEqual(block(leftX: 300, topDownY: 500), original)
        XCTAssertEqual(block(leftX: 50, topDownY: 10), original)
        // Overlapping moves: one line down and one pixel right, then back up.
        try sendCommand(bus, 409, [1, 4864, 300, 500, 4, 3, 301, 501], dataWord: 479)
        XCTAssertEqual(block(leftX: 301, topDownY: 501), original)
        try sendCommand(bus, 409, [1, 4864, 301, 501, 4, 3, 300, 500])
        XCTAssertEqual(block(leftX: 300, topDownY: 500), original)
        // Parts off the screen are neither read nor stored.
        try sendCommand(bus, 409, [1, 4864, 50, 10, 4, 3, 1278, 1022])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 1278, y: 1), 1)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 1279, y: 0), 6)
        try sendCommand(bus, 409, [1, 4864, -2, 10, 4, 3, 700, 700])
        XCTAssertEqual((700...703).map { graphics.frameBuffer.pixelWord(x: $0, y: 323) }, [0, 0, 0, 0])
        XCTAssertTrue(faults.isEmpty)
        try sendCommand(bus, 409, [1, 4864, 0, 0, 1281, 1, 0, 0])
        try sendCommand(bus, 409, [1, 4864, 0, 0, 1, -1, 0, 0])
        XCTAssertEqual(faults.count, 2)
        // The planes above the pixel planes are neither copied nor overwritten.
        XCTAssertTrue(graphics.frameBuffer.pixelWords.allSatisfy { $0 <= 12 })
    }

    func testCommandFIFORejectsWordsOutsideADocumentedCommandSequence() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        try bus.writeWord(0x1f06_a078, 0)
        try sendCommand(bus, 401, [1])
        // An argument with no command; finish, line and unassigned word indices.
        try bus.writeWord(0x1f04_0000, 1)
        try bus.writeWord(0x1f04_077c, 1)
        for fifoWordIndex: UInt32 in [1, 400, 403, 407, 410, 478, 485, 0x7fff] {
            try bus.writeWord(0x1f04_0000 + fifoWordIndex * 4, 1)
        }
        XCTAssertEqual(faults.count, 10)
        // A new command before the last one has all its arguments is refused;
        // the arguments still owed are then taken as usual.
        try sendCommand(bus, 402, [4])
        try bus.writeWord(0x1f04_0654, 1)
        try bus.writeWord(0x1f04_0648, 9)
        try bus.writeWord(0x1f04_0654, 2)
        XCTAssertEqual(faults.count, 12)
        XCTAssertEqual(graphics.textportCommandInterpreter.currentColorIndex, 4)
        XCTAssertTrue(graphics.frameBuffer.pixelWords.allSatisfy { $0 == 0 })
        for argument: UInt32 in [1, 3, 2] { try bus.writeWord(0x1f04_0000, argument) }
        XCTAssertEqual(faults.count, 12)
        XCTAssertEqual(graphics.frameBuffer.pixelWords.filter { $0 == 4 }.count, 6)
        // Word accesses only, and the FIFO cannot be read.
        try bus.writeByte(0x1f04_0648, 1)
        try bus.writeHalfword(0x1f04_0648, 1)
        XCTAssertFalse(graphics.writeRegister(offset: 0x40649, byteCount: 4, value: 1))
        XCTAssertThrowsError(try bus.readWord(0x1f04_0648))
        XCTAssertThrowsError(try bus.readWord(0x1f04_0000))
        XCTAssertEqual(faults.count, 16)
        XCTAssertEqual(graphics.textportCommandInterpreter.currentColorIndex, 4)
    }

    func testMicrocodeStartArgumentAndKernelRequestsRaiseFinishFlagTwo() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        func finishFlagTwoIsSet() throws -> Bool { try bus.readWord(0x1f06_a040) & 2 != 0 }
        // The kernel's start: program counter 0, unstall, clear the flag, one
        // argument at the data word, then wait for the flag.
        try bus.writeWord(0x1f06_a070, 0)
        try bus.writeWord(0x1f06_a078, 0)
        try bus.writeWord(0x1f06_a04c, 0)
        XCTAssertFalse(try finishFlagTwoIsSet())
        try bus.writeWord(0x1f04_077c, 1)
        XCTAssertTrue(try finishFlagTwoIsSet())
        XCTAssertEqual(graphics.microcodeStartArgument, 1)
        // Only the first data word after a start is its argument.
        try bus.writeWord(0x1f04_077c, 1)
        XCTAssertEqual(faults.count, 1)
        // Context switch: identifier, state and mode; the mailbox then says
        // there is no context state to save.
        try bus.writeWord(0x1f00_0c08, 0x1234)
        try bus.writeWord(0x1f00_0c10, 0x5678)
        try bus.writeWord(0x1f06_a04c, 0)
        try bus.writeWord(0x1f04_07c0, 0x68)
        try bus.writeWord(0x1f04_077c, 0)
        XCTAssertFalse(try finishFlagTwoIsSet())
        try bus.writeWord(0x1f04_077c, 2)
        XCTAssertTrue(try finishFlagTwoIsSet())
        XCTAssertEqual(graphics.kernelRequestInterpreter.currentContext?.identifier, 0x68)
        XCTAssertEqual(graphics.kernelRequestInterpreter.currentContext?.state, 0)
        XCTAssertEqual(graphics.kernelRequestInterpreter.currentContext?.mode, 2)
        XCTAssertEqual(try bus.readWord(0x1f00_0c08), 0)
        XCTAssertEqual(try bus.readWord(0x1f00_0c10), 0)
        // The two one-word requests that follow a switch.
        for requestAddress: UInt32 in [0x1f04_0780, 0x1f04_0798] {
            try bus.writeWord(0x1f06_a04c, 0)
            try bus.writeWord(requestAddress, 1)
            XCTAssertTrue(try finishFlagTwoIsSet())
        }
        XCTAssertEqual(graphics.kernelRequestInterpreter.completedRequestCounts[.switchRenderingContext], 1)
        XCTAssertEqual(faults.count, 1)
        // A text console start (unstall, then the initialize command) takes
        // no start argument and raises no flag.
        try bus.writeWord(0x1f06_a04c, 0)
        try bus.writeWord(0x1f06_a078, 0)
        try sendCommand(bus, 401, [1])
        try bus.writeWord(0x1f04_077c, 1)
        XCTAssertEqual(faults.count, 2)
        XCTAssertFalse(try finishFlagTwoIsSet())
        XCTAssertEqual(graphics.microcodeStartArgument, 1)
        XCTAssertTrue(graphics.frameBuffer.pixelWords.allSatisfy { $0 == 0 })
    }

    func testColorMapperDataReadsBackTheWayThePowerOnTestChecksIt() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        func setBroadcastAddress(low: UInt8, high: UInt8) throws {
            try bus.writeByte(0x1f06_c1b0, low)
            try bus.writeByte(0x1f06_c1b4, high)
        }
        for pattern: UInt8 in [0x00, 0x55, 0xaa, 0xff] {
            // Address: eight low bits and five high bits.
            try setBroadcastAddress(low: pattern, high: pattern & 0x1f)
            XCTAssertEqual(try bus.readByte(0x1f06_c110), pattern)
            XCTAssertEqual(try bus.readByte(0x1f06_c114), pattern & 0x1f)
            // Mode word of display ID 0, written to all and read from the first.
            try setBroadcastAddress(low: 0, high: 0)
            try bus.writeWord(0x1f06_c1a4, UInt32(pattern))
            try setBroadcastAddress(low: 0, high: 0)
            XCTAssertEqual(try bus.readWord(0x1f06_c104), UInt32(pattern))
            XCTAssertEqual(try bus.readByte(0x1f06_c110), 4)
            // Five miscellaneous registers.
            try setBroadcastAddress(low: 0, high: 0)
            for value in [pattern, pattern, pattern, pattern & 0x0f, pattern & 0x1f] { try bus.writeByte(0x1f06_c1a0, value) }
            try setBroadcastAddress(low: 0, high: 0)
            XCTAssertEqual(try (0..<5).map { _ in try bus.readByte(0x1f06_c100) },
                           [pattern, pattern, pattern, pattern & 0x0f, pattern & 0x1f])
        }
        // The popup and cursor page registers are four and five bits wide.
        try setBroadcastAddress(low: 3, high: 0)
        try bus.writeByte(0x1f06_c1a0, 0xff)
        try bus.writeByte(0x1f06_c1a0, 0xff)
        try setBroadcastAddress(low: 3, high: 0)
        XCTAssertEqual(try bus.readByte(0x1f06_c160), 0x0f)
        XCTAssertEqual(try bus.readByte(0x1f06_c160), 0x1f)
        // Colour table from entry 0x1000: red, green, blue bytes, the address
        // stepping after blue; a new address restarts at red.
        try setBroadcastAddress(low: 0, high: 0x10)
        let components: [UInt8] = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99]
        for component in components { try bus.writeByte(0x1f06_c1a8, component) }
        for window: UInt32 in [0x1f06_c100, 0x1f06_c180] {
            try bus.writeByte(window + 0x14, 0x10)
            try bus.writeByte(window + 0x10, 0)
            XCTAssertEqual(try components.map { _ in try bus.readByte(window + 8) }, components)
            XCTAssertEqual(try bus.readByte(window + 0x10), 3)
            try bus.writeByte(window + 0x10, 1)
            XCTAssertEqual(try bus.readByte(window + 8), 0x44)
            try bus.writeByte(window + 0x10, 2)
            XCTAssertEqual(try bus.readByte(window + 8), 0x77)
        }
        XCTAssertTrue(faults.isEmpty)
        XCTAssertThrowsError(try bus.readWord(0x1f06_c108))
        XCTAssertThrowsError(try bus.readByte(0x1f06_c104))
        XCTAssertThrowsError(try bus.readByte(0x1f06_c1a0))
    }

    // MARK: Vertical timing

    func testVerticalStatusLevelAndRetraceFollowTheVideoControllerState() throws {
        let graphics = ExpressGraphics()
        var levels = [Bool]()
        var retraces = 0
        graphics.verticalStatusLevelHandler = { levels.append($0) }
        graphics.verticalRetraceHandler = { retraces += 1 }
        let frame = ExpressGraphics.instructionsPerFrame
        let blanking = ExpressGraphics.instructionsPerVerticalBlanking
        XCTAssertEqual(blanking, frame * 40 / 1065)
        // Held in reset: no timing.
        graphics.advanceEmulatedTime(toInstructionCount: frame)
        graphics.advanceEmulatedTime(toInstructionCount: frame + blanking)
        XCTAssertTrue(levels.isEmpty)
        // Out of reset, timing generator and interrupt enabled (both bits clear).
        XCTAssertTrue(graphics.writeRegister(offset: 0x6c004, byteCount: 1, value: 1))
        XCTAssertTrue(graphics.writeRegister(offset: 0x6c058, byteCount: 1, value: 0x3c))
        graphics.advanceEmulatedTime(toInstructionCount: 2 * frame - 1)
        XCTAssertTrue(levels.isEmpty)
        graphics.advanceEmulatedTime(toInstructionCount: 2 * frame)
        XCTAssertEqual(levels, [false])
        XCTAssertEqual(retraces, 1)
        graphics.advanceEmulatedTime(toInstructionCount: 2 * frame + blanking - 1)
        XCTAssertEqual(levels, [false])
        graphics.advanceEmulatedTime(toInstructionCount: 2 * frame + blanking)
        XCTAssertEqual(levels, [false, true])
        // Interrupt disabled (bit 0 set): the level still toggles.
        XCTAssertTrue(graphics.writeRegister(offset: 0x6c058, byteCount: 1, value: 0x01))
        graphics.advanceEmulatedTime(toInstructionCount: 3 * frame)
        graphics.advanceEmulatedTime(toInstructionCount: 3 * frame + blanking)
        XCTAssertEqual(levels, [false, true, false, true])
        XCTAssertEqual(retraces, 1)
        // Timing generator stopped (bit 1 set).
        XCTAssertTrue(graphics.writeRegister(offset: 0x6c058, byteCount: 1, value: 0x02))
        graphics.advanceEmulatedTime(toInstructionCount: 4 * frame)
        graphics.advanceEmulatedTime(toInstructionCount: 4 * frame + blanking)
        XCTAssertEqual(levels.count, 4)
        // A long gap gives one blanking interval, not a burst.
        XCTAssertTrue(graphics.writeRegister(offset: 0x6c058, byteCount: 1, value: 0x00))
        graphics.advanceEmulatedTime(toInstructionCount: 50 * frame + 5)
        graphics.advanceEmulatedTime(toInstructionCount: 50 * frame + 5 + blanking)
        graphics.advanceEmulatedTime(toInstructionCount: 50 * frame + 6 + blanking)
        XCTAssertEqual(levels, [false, true, false, true, false, true])
        XCTAssertEqual(retraces, 2)
        XCTAssertEqual(graphics.verticalRetraceCount, 2)
    }

    func testInstancesDoNotShareMemory() {
        let first = ExpressGraphics(), second = ExpressGraphics()
        XCTAssertTrue(first.writeRegister(offset: 0, byteCount: 4, value: 0xffff_ffff))
        XCTAssertEqual(first.readRegister(offset: 0, byteCount: 4), 0xffff_ffff)
        XCTAssertEqual(second.readRegister(offset: 0, byteCount: 4), 0)
    }
}
