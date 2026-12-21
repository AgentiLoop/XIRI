import XCTest
@testable import XIRI

final class AudioInterfaceTests: XCTestCase {
    func testDSPInterfaceRegisterWidthsAndIndependentStorage() throws {
        // BSD-3-Clause MAME src/mame/sgi/hpc1.cpp, DSP register table.
        let machine = try IndigoMachine(configuration: .init())
        let hpc = machine.peripheralController
        let registers: [(UInt32, UInt32)] = [
            (0x180, 0xffff), (0x184, 0xffff), (0x188, 0xffff),
            (0x18c, 0xffff), (0x190, 3), (0x198, 0xffff),
            (0x19c, 0xffff), (0x1a0, 7), (0x1a4, 7),
            (0x1b0, 0xff), (0x1b4, 0xffff)
        ]
        for (offset, mask) in registers {
            for value: UInt64 in [0xffff_ffff, 0xaaaa_aaaa, 0x5555_5555, 0] {
                XCTAssertTrue(hpc.writeRegister(offset: offset, byteCount: 4, value: value))
                XCTAssertEqual(hpc.readRegister(offset: offset, byteCount: 4), value & UInt64(mask),
                               "register \(String(offset, radix: 16))")
            }
        }
        for (index, register) in registers.enumerated() {
            XCTAssertTrue(hpc.writeRegister(offset: register.0, byteCount: 4, value: UInt64(index + 1)))
        }
        for (index, register) in registers.enumerated() {
            XCTAssertEqual(hpc.readRegister(offset: register.0, byteCount: 4),
                           UInt64(index + 1) & UInt64(register.1))
        }
    }

    func testDSPCounterIgnoresHostWritesWithoutClearingItsValue() throws {
        let machine = try IndigoMachine(configuration: .init())
        let hpc = machine.peripheralController
        // Seed internal state: this test does not imply the counter is ticking.
        hpc.audioProcessorRegisters[(0x194 - 0x180) >> 2] = 0x123456
        for value: UInt64 in [0, 0xffff_ffff, 0xabcdef] {
            XCTAssertTrue(hpc.writeRegister(offset: 0x194, byteCount: 4, value: value))
            XCTAssertEqual(hpc.readRegister(offset: 0x194, byteCount: 4), 0x123456)
        }
    }

    func testDSPStaticMemoryStoresIndependentTwentyFourBitWords() throws {
        let machine = try IndigoMachine(configuration: .init())
        let hpc = machine.peripheralController
        for (offset, value): (UInt32, UInt64) in [
            (0x60000, 0xff12_3456), (0x60004, 0xaa65_4321), (0x7fffc, 0xffff_ffff)
        ] {
            XCTAssertTrue(hpc.writeRegister(offset: offset, byteCount: 4, value: value))
            XCTAssertEqual(hpc.readRegister(offset: offset, byteCount: 4), value & 0x00ff_ffff)
        }
        XCTAssertEqual(hpc.readRegister(offset: 0x60000, byteCount: 4), 0x123456)
        XCTAssertEqual(hpc.readRegister(offset: 0x60004, byteCount: 4), 0x654321)
        XCTAssertEqual(hpc.readRegister(offset: 0x60008, byteCount: 4), 0)
        XCTAssertNil(hpc.readRegister(offset: 0x80000, byteCount: 4))
        XCTAssertFalse(hpc.writeRegister(offset: 0x80000, byteCount: 4, value: 1))
    }
    func testDSPStaticMemoryByteLanesThroughPhysicalBus() throws {
        let machine = try IndigoMachine(configuration: .init())
        let bus = machine.physicalAddressSpace
        let base: UInt32 = 0x1fbe0000
        for lane in 0..<4 {
            for byte in UInt32(0)...255 {
                try bus.writeWord(base, 0x00123456)
                try bus.writeWord(base + 4, 0x00654321)
                try bus.writeByte(base + UInt32(lane), UInt8(byte))
                let shift = (3 - lane) * 8
                let expected: UInt32 = ((0x00123456 & ~(0xff << shift)) | (byte << shift)) & 0x00ffffff
                XCTAssertEqual(try bus.readWord(base), expected)
                for readLane in 0..<4 {
                    XCTAssertEqual(try bus.readByte(base + UInt32(readLane)),
                                   UInt8(truncatingIfNeeded: expected >> ((3 - readLane) * 8)))
                }
                XCTAssertEqual(try bus.readWord(base + 4), 0x00654321)
            }
        }
    }

    func testDSPStaticMemoryHalfwordsDoublewordsAndBulkCopies() throws {
        let machine = try IndigoMachine(configuration: .init())
        let bus = machine.physicalAddressSpace
        let base: UInt32 = 0x1fbe0000
        try bus.writeWord(base, 0x00123456)
        XCTAssertEqual(try bus.readHalfword(base), 0x0012)
        XCTAssertEqual(try bus.readHalfword(base + 2), 0x3456)
        try bus.writeHalfword(base, 0xffab)
        XCTAssertEqual(try bus.readWord(base), 0x00ab3456)
        try bus.writeHalfword(base + 2, 0xcdef)
        XCTAssertEqual(try bus.readWord(base), 0x00abcdef)
        try bus.writeDoubleword(base, 0xff123456aa789abc)
        XCTAssertEqual(try bus.readDoubleword(base), 0x0012345600789abc)
        let bytes: [UInt8] = [0xff, 0x65, 0x43, 0x21, 0xff, 0xab, 0xcd, 0xef]
        bus.copyIntoPhysicalMemory(bytes, physicalAddress: base)
        XCTAssertEqual(bus.copyFromPhysicalMemory(physicalAddress: base, byteCount: bytes.count),
                       [0, 0x65, 0x43, 0x21, 0, 0xab, 0xcd, 0xef])
        XCTAssertEqual(try bus.readDoubleword(base), 0x0065432100abcdef)
    }

    func testDSPStaticMemoryAccessBoundsAndDirectDoublewords() throws {
        let machine = try IndigoMachine(configuration: .init())
        let hpc = machine.peripheralController
        XCTAssertTrue(hpc.writeRegister(offset: 0x7fff8, byteCount: 8, value: 0xff123456aa789abc))
        XCTAssertEqual(hpc.readRegister(offset: 0x7fff8, byteCount: 8), 0x0012345600789abc)
        XCTAssertTrue(hpc.writeRegister(offset: 0x7ffff, byteCount: 1, value: 0xef))
        XCTAssertEqual(hpc.readRegister(offset: 0x7ffff, byteCount: 1), 0xef)
        XCTAssertEqual(hpc.readRegister(offset: 0x7fffe, byteCount: 2), 0x9aef)
        for (offset, size): (UInt32, Int) in [(0x7ffff, 2), (0x7fffe, 4), (0x7fffc, 8),
                                              (0x60000, 0), (0x60000, -1), (0x60000, 3), (0x60000, 16)] {
            XCTAssertNil(hpc.readRegister(offset: offset, byteCount: size))
            XCTAssertFalse(hpc.writeRegister(offset: offset, byteCount: size, value: .max))
        }
        XCTAssertEqual(hpc.readRegister(offset: 0x7fff8, byteCount: 8), 0x0012345600789aef)
    }
}
