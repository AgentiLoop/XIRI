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
}
