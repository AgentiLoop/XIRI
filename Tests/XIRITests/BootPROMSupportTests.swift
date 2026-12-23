import XCTest
@testable import XIRI

/// Behaviour the real IP20 boot PROM depends on.
final class BootPROMSupportTests: XCTestCase {
    func testByteReversedPROMDumpIsRestoredToBigEndian() {
        let reversedJump: [UInt8] = [0xf0, 0x00, 0xf0, 0x0b, 0x00, 0x00, 0x00, 0x00]
        XCTAssertEqual(IndigoMachine.bigEndianBootPROMImage(reversedJump), [0x0b, 0xf0, 0x00, 0xf0, 0, 0, 0, 0])
        let alreadyBigEndian: [UInt8] = [0x0b, 0xf0, 0x00, 0xf0]
        XCTAssertEqual(IndigoMachine.bigEndianBootPROMImage(alreadyBigEndian), alreadyBigEndian)
    }

    func testMemoryBankDescriptorsDecodeSizeAliasingAndEmptySubbank() throws {
        let space = PhysicalAddressSpace(mainMemorySizeInBytes: 64 << 20) // four 16 MB banks
        // Bank 0 declared as 128 MB at 0x08000000, single subbank: wraps every 16 MB.
        space.configureMemoryBanks(descriptors: [0x3f20, 0, 0, 0])
        try space.writeWord(0x0800_0000, 0x1111_1111)
        XCTAssertEqual(try space.readWord(0x0900_0000), 0x1111_1111, "16 MB SIMMs alias inside the declared size")
        // Declared with two subbanks: the second half (from 64 MB) reads zero, no bus error.
        space.configureMemoryBanks(descriptors: [0x7f20, 0, 0, 0])
        XCTAssertEqual(try space.readWord(0x0c00_0000), 0)
        // No valid bank: bus error.
        space.configureMemoryBanks(descriptors: [0, 0, 0, 0])
        XCTAssertThrowsError(try space.readWord(0x0800_0000))
        // The layout the PROM settles on: four 16 MB banks, back to back, distinct memory.
        space.configureMemoryBanks(descriptors: [0x2320, 0x2324, 0x2328, 0x232c])
        try space.writeWord(0x0900_0000, 0x2222_2222)
        XCTAssertEqual(try space.readWord(0x0800_0000), 0x1111_1111)
        XCTAssertEqual(try space.readWord(0x0900_0000), 0x2222_2222)
    }

    func testDoubleSidedBanksHaveTheirSecondHalfInTheSecondSubbank() throws {
        let space = PhysicalAddressSpace(mainMemorySizeInBytes: 32 << 20) // four 8 MB banks
        // Declared as 128 MB with two subbanks: each side wraps every 4 MB.
        space.configureMemoryBanks(descriptors: [0x7f20, 0, 0, 0])
        try space.writeWord(0x0800_0000, 0x1111_1111)
        try space.writeWord(0x0c00_0000, 0x2222_2222)
        XCTAssertEqual([try space.readWord(0x0840_0000), try space.readWord(0x0c40_0000)], [0x1111_1111, 0x2222_2222])
        // As a machine without a PROM starts: 32 MB in one piece, every megabyte its own.
        space.configureMemoryBanks(descriptors: MemoryController(mainMemorySizeInBytes: 32 << 20).memoryBankDescriptors)
        for megabyte in 0..<32 as Range<UInt32> { try space.writeWord(0x0800_0000 + megabyte << 20, megabyte) }
        for megabyte in 0..<32 as Range<UInt32> { XCTAssertEqual(try space.readWord(0x0800_0000 + megabyte << 20), megabyte) }
    }

    /// Clocks one Microwire bit into the EEPROM through the HPC aux register pins.
    func clock(_ eeprom: MicrowireSerialEEPROM, _ bit: Bool) {
        eeprom.updatePins(chipSelect: true, serialClock: false, dataInput: bit)
        eeprom.updatePins(chipSelect: true, serialClock: true, dataInput: bit)
    }

    func send(_ eeprom: MicrowireSerialEEPROM, bits: [Bool]) {
        for bit in bits { clock(eeprom, bit) }
    }

    func bits(_ value: Int, count: Int) -> [Bool] { (0..<count).map { (value >> (count - 1 - $0)) & 1 == 1 } }

    func testSerialEEPROMFactoryEthernetIdentity() {
        let eeprom = MicrowireSerialEEPROM()
        XCTAssertEqual(Array(eeprom.contentsAsBigEndianBytes.suffix(6)), [0x08, 0x00, 0x69, 0x12, 0x34, 0x56])
        XCTAssertTrue(eeprom.storedWords.prefix(125).allSatisfy { $0 == 0xffff })
        for (address, expected) in [(125, 0x0800), (126, 0x6912), (127, 0x3456)] {
            send(eeprom, bits: [true] + bits(2, count: 2) + bits(address, count: 8))
            XCTAssertFalse(eeprom.dataOutputLevel)
            var value = 0
            for _ in 0..<16 { clock(eeprom, false); value = value << 1 | (eeprom.dataOutputLevel ? 1 : 0) }
            XCTAssertEqual(value, expected)
            eeprom.updatePins(chipSelect: false, serialClock: false, dataInput: false)
        }
    }

    func testSerialEEPROMLoadPreservesExistingIdentity() {
        let eeprom = MicrowireSerialEEPROM()
        var image = [UInt8](repeating: 0xa5, count: 256)
        image.replaceSubrange(250..<256, with: [0x08, 0x00, 0x69, 0xab, 0xcd, 0xef])
        eeprom.loadContents(bigEndianBytes: image)
        XCTAssertEqual(eeprom.contentsAsBigEndianBytes, image)
    }

    func testSerialEEPROMWriteEnableWriteAndReadBack() {
        let eeprom = MicrowireSerialEEPROM()
        var savedWords: [UInt16]?
        eeprom.contentsChangedHandler = { savedWords = $0 }
        send(eeprom, bits: [true] + bits(0, count: 2) + bits(0xc0, count: 8))      // EWEN
        eeprom.updatePins(chipSelect: false, serialClock: false, dataInput: false)
        send(eeprom, bits: [true] + bits(1, count: 2) + bits(5, count: 8) + bits(0x0123, count: 16)) // WRITE 5
        eeprom.updatePins(chipSelect: false, serialClock: false, dataInput: false)
        XCTAssertEqual(savedWords?[5], 0x0123)
        send(eeprom, bits: [true] + bits(2, count: 2) + bits(5, count: 8))          // READ 5
        XCTAssertFalse(eeprom.dataOutputLevel, "dummy zero")
        var readValue = 0
        for _ in 0..<16 { clock(eeprom, false); readValue = readValue << 1 | (eeprom.dataOutputLevel ? 1 : 0) }
        XCTAssertEqual(readValue, 0x0123)
    }

    /// A burst from the host arrives at line speed: a driver that empties the
    /// receiver in one interrupt takes one character, not all of them.
    func testHostInputReachesTheReceiverAtLineSpeed() {
        let controller = SerialCommunicationsController()
        controller.channelB.receiveCharacterInterval = 100
        controller.channelB.enqueueHostInput([1, 2, 3])
        func take() -> [UInt64] {
            var taken = [UInt64]()
            while (controller.readRegister(offset: 0x3, byteCount: 1) ?? 0) & 1 != 0 {
                taken.append(controller.readRegister(offset: 0x7, byteCount: 1) ?? 0)
            }
            return taken
        }
        controller.advanceEmulatedTime(toInstructionCount: 10)
        XCTAssertEqual(take(), [1])
        controller.advanceEmulatedTime(toInstructionCount: 109)
        XCTAssertEqual(take(), [])
        controller.advanceEmulatedTime(toInstructionCount: 110)
        XCTAssertEqual(take(), [2])
        controller.advanceEmulatedTime(toInstructionCount: 500)
        XCTAssertEqual(take(), [3])
    }

    func testSerialControllerExtendedReadBack() {
        let controller = SerialCommunicationsController()
        func writeControl(_ register: UInt8, _ value: UInt8) {
            _ = controller.writeRegister(offset: 0xb, byteCount: 1, value: UInt64(register))
            _ = controller.writeRegister(offset: 0xb, byteCount: 1, value: UInt64(value))
        }
        func readControl(_ register: UInt8) -> UInt64? {
            _ = controller.writeRegister(offset: 0xb, byteCount: 1, value: UInt64(register))
            return controller.readRegister(offset: 0xb, byteCount: 1)
        }
        writeControl(15, 0x01)   // WR7' access
        writeControl(7, 0x40)    // extended read enable
        writeControl(5, 0x68)
        XCTAssertEqual(readControl(14), 0x40)
        XCTAssertEqual(readControl(5), 0x68)
    }

    func testSerialLocalLoopbackReturnsTransmittedByte() {
        let controller = SerialCommunicationsController()
        _ = controller.writeRegister(offset: 0x3, byteCount: 1, value: 14)
        _ = controller.writeRegister(offset: 0x3, byteCount: 1, value: 0x10)    // WR14 local loopback
        _ = controller.writeRegister(offset: 0x3, byteCount: 1, value: 3)
        _ = controller.writeRegister(offset: 0x3, byteCount: 1, value: 0xc1)    // WR3 receiver enable
        _ = controller.writeRegister(offset: 0x7, byteCount: 1, value: 0x55)
        XCTAssertEqual(controller.readRegister(offset: 0x7, byteCount: 1), 0x55)
    }
}
