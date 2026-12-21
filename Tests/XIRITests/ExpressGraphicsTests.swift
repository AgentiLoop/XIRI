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
        // FIFO, HQ2 FIN1 and the LG1 REX window are not implemented here.
        for offset: UInt32 in [0x40644, 0x6a048, 0x3f0000] {
            XCTAssertNil(graphics.readRegister(offset: offset, byteCount: 4))
            XCTAssertFalse(graphics.writeRegister(offset: offset, byteCount: 4, value: 1))
            XCTAssertThrowsError(try bus.readWord(0x1f00_0000 + offset))
            try bus.writeWord(0x1f00_0000 + offset, 1)
        }
        XCTAssertEqual(faults.count, 6)
        XCTAssertEqual(faults.filter { $0.wasWrite }.count, 3)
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

    func testUnsupportedRevisionWritesPreserveIdentityAndReportBusFaults() throws {
        let graphics = ExpressGraphics()
        let bus = makeBus(graphics)
        var faults = [PhysicalBusFault]()
        bus.busFaultObserver = { faults.append($0) }
        for (offset, expected): (UInt32, UInt64) in [(0x6c000, 0x0b), (0x6c004, 0x12)] {
            for width in [1, 2, 4, 8] {
                XCTAssertFalse(graphics.writeRegister(offset: offset, byteCount: width, value: .max))
            }
            try bus.writeByte(0x1f00_0000 + offset, 0x47)
            try bus.writeWord(0x1f00_0000 + offset, 0)
            XCTAssertEqual(graphics.readRegister(offset: offset, byteCount: 1), expected)
            XCTAssertEqual(graphics.readRegister(offset: offset, byteCount: 4), expected)
        }
        XCTAssertEqual(faults.count, 4)
        XCTAssertTrue(faults.allSatisfy { $0.wasWrite })
    }



    func testInstancesDoNotShareMemory() {
        let first = ExpressGraphics(), second = ExpressGraphics()
        XCTAssertTrue(first.writeRegister(offset: 0, byteCount: 4, value: 0xffff_ffff))
        XCTAssertEqual(first.readRegister(offset: 0, byteCount: 4), 0xffff_ffff)
        XCTAssertEqual(second.readRegister(offset: 0, byteCount: 4), 0)
    }
}
