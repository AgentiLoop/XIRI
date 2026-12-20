import XCTest
@testable import XIRI

final class SCSIControllerTests: XCTestCase {
    var temporaryImagePath = ""

    override func setUp() {
        temporaryImagePath = NSTemporaryDirectory() + "xiri-scsi-test-\(UUID().uuidString).img"
        var contents = [UInt8](repeating: 0, count: 1024 * 1024)
        for (index, byte) in Array("SECTOR-ONE".utf8).enumerated() { contents[512 + index] = byte }
        FileManager.default.createFile(atPath: temporaryImagePath, contents: Data(contents))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: temporaryImagePath)
    }

    func makeController() throws -> (WesternDigitalSCSIController, PhysicalAddressSpace) {
        let space = PhysicalAddressSpace(mainMemorySizeInBytes: 4 * 1024 * 1024)
        let controller = WesternDigitalSCSIController(physicalAddressSpace: space)
        controller.targets[1] = try SCSIStorageDevice(imagePath: temporaryImagePath, deviceKind: .hardDisk)
        return (controller, space)
    }

    func writeRegister(_ controller: WesternDigitalSCSIController, _ index: UInt8, _ value: UInt8) {
        controller.writeChipRegister(isDataRegister: false, value: index)
        controller.writeChipRegister(isDataRegister: true, value: value)
    }

    func readRegister(_ controller: WesternDigitalSCSIController, _ index: UInt8) -> UInt8 {
        controller.writeChipRegister(isDataRegister: false, value: index)
        return controller.readChipRegister(isDataRegister: true)
    }

    func testResetWithAdvancedFeaturesReportsStatusOne() throws {
        let (controller, _) = try makeController()
        writeRegister(controller, 0x00, 0x08)       // own ID with EAF
        writeRegister(controller, 0x18, 0x00)       // RESET
        XCTAssertEqual(controller.readChipRegister(isDataRegister: false) & 0x80, 0x80)
        XCTAssertEqual(readRegister(controller, 0x17), 0x01)
        XCTAssertEqual(controller.readChipRegister(isDataRegister: false) & 0x80, 0)
    }

    func testSelectionOfMissingTargetTimesOut() throws {
        let (controller, _) = try makeController()
        writeRegister(controller, 0x15, 3)
        writeRegister(controller, 0x18, 0x06)
        XCTAssertEqual(readRegister(controller, 0x17), 0x42)
    }

    func testSelectAndTransferReadsSectorByDMA() throws {
        let (controller, space) = try makeController()
        // One HPC1 descriptor at 0x08001000: 512 bytes into 0x08002000, end of chain.
        // Upper bits of both words carry leftovers, as the IP20 PROM leaves them.
        try space.writeWord(0x0800_1000, 0xbfc4_0200)
        try space.writeWord(0x0800_1004, 0xb800_2000)
        try space.writeWord(0x0800_1008, 0)
        controller.writeDMARegister(offset: 0x90, value: 0x0800_1000)
        controller.writeDMARegister(offset: 0x94, value: 0x80 | 0x10)   // active, device to memory
        let readTen: [UInt8] = [0x28, 0, 0, 0, 0, 1, 0, 0, 1, 0]
        for (index, byte) in readTen.enumerated() { writeRegister(controller, UInt8(0x03 + index), byte) }
        writeRegister(controller, 0x01, 0x20)       // burst DMA mode
        writeRegister(controller, 0x0f, 0x00)       // LUN 0
        writeRegister(controller, 0x10, 0x00)       // command phase: start
        writeRegister(controller, 0x12, 0x00); writeRegister(controller, 0x13, 0x02); writeRegister(controller, 0x14, 0x00)
        writeRegister(controller, 0x15, 1)
        writeRegister(controller, 0x18, 0x08)       // SELECT WITH ATN AND TRANSFER
        XCTAssertEqual(readRegister(controller, 0x17), 0x16)
        XCTAssertEqual(readRegister(controller, 0x10), 0x60)
        XCTAssertEqual(readRegister(controller, 0x0f), 0x00, "GOOD status")
        XCTAssertEqual(space.copyFromPhysicalMemory(physicalAddress: 0x0800_2000, byteCount: 10), Array("SECTOR-ONE".utf8))
        XCTAssertEqual(controller.readDMARegister(offset: 0x94) & 0x80, 0, "DMA finished")
    }

ChainedDMAWritesAndReadsWithoutChangingAdjacentSectors() throws {
        let (controller, space) = try makeController()
        let expected = (0..<1536).map { UInt8(truncatingIfNeeded: ($0 * 37) ^ ($0 >> 8)) }
        let segments: [(UInt32, Int)] = [(0x0800_2ff3, 13), (0x0800_4000, 1000), (0x0800_6007, 523)]
        var position = 0
        for (index, segment) in segments.enumerated() {
            let descriptor = UInt32(0x0800_1000 + index * 12)
            try space.writeWord(descriptor, UInt32(segment.1))
            try space.writeWord(descriptor + 4, segment.0 | (index == segments.count - 1 ? 0x8000_0000 : 0))
            try space.writeWord(descriptor + 8, index == segments.count - 1 ? 0 : descriptor + 12)
            space.copyIntoPhysicalMemory(Array(expected[position..<position + segment.1]), physicalAddress: segment.0)
            position += segment.1
        }
        for operation: UInt8 in [0x2a, 0x28] {
            if operation == 0x28 {
                for segment in segments {
                    space.copyIntoPhysicalMemory([UInt8](repeating: 0xcc, count: segment.1), physicalAddress: segment.0)
                }
            }
            controller.writeDMARegister(offset: 0x90, value: 0x0800_1000)
            controller.writeDMARegister(offset: 0x94, value: operation == 0x28 ? 0x90 : 0x80)
            let command: [UInt8] = [operation, 0, 0, 0, 0, 4, 0, 0, 3, 0]
            for (index, byte) in command.enumerated() { writeRegister(controller, UInt8(0x03 + index), byte) }
            writeRegister(controller, 0x01, 0x20)
            writeRegister(controller, 0x0f, 0)
            writeRegister(controller, 0x10, 0)
            writeRegister(controller, 0x12, 0)
            writeRegister(controller, 0x13, 6)
            writeRegister(controller, 0x14, 0)
            writeRegister(controller, 0x15, 1)
            writeRegister(controller, 0x18, 0x08)
            XCTAssertEqual(readRegister(controller, 0x17), 0x16)
            XCTAssertEqual(readRegister(controller, 0x0f), 0)
            XCTAssertEqual(controller.transferCount, 0)
            XCTAssertEqual(controller.readDMARegister(offset: 0x94) & 0x80, 0)
        }
        let actual = segments.flatMap { space.copyFromPhysicalMemory(physicalAddress: $0.0, byteCount: $0.1) }
        XCTAssertEqual(actual, expected)
        let disk = try Data(contentsOf: URL(fileURLWithPath: temporaryImagePath))
        XCTAssertEqual(Array(disk[2048..<3584]), expected)
        XCTAssertEqual(Array(disk[1536..<2048]), [UInt8](repeating: 0, count: 512))
        XCTAssertEqual(Array(disk[3584..<4096]), [UInt8](repeating: 0, count: 512))
        XCTAssertEqual(Array(disk[512..<522]), Array("SECTOR-ONE".utf8))
    }

    func test

    func testPhaseByPhaseInquiryWithProgrammedIO() throws {
        let (controller, _) = try makeController()
        writeRegister(controller, 0x15, 1)
        writeRegister(controller, 0x18, 0x06)                       // SELECT WITH ATN
        XCTAssertEqual(readRegister(controller, 0x17), 0x8e)        // message out requested
        writeRegister(controller, 0x18, 0xa0)                       // TRANSFER INFO, single byte
        controller.writeChipRegister(isDataRegister: false, value: 0x19)
        controller.writeChipRegister(isDataRegister: true, value: 0x80) // IDENTIFY
        XCTAssertEqual(readRegister(controller, 0x17), 0x1a)        // now in command phase
        writeRegister(controller, 0x12, 0); writeRegister(controller, 0x13, 0); writeRegister(controller, 0x14, 6)
        writeRegister(controller, 0x18, 0x20)
        controller.writeChipRegister(isDataRegister: false, value: 0x19)
        for byte: UInt8 in [0x12, 0, 0, 0, 36, 0] { controller.writeChipRegister(isDataRegister: true, value: byte) }
        XCTAssertEqual(readRegister(controller, 0x17), 0x19)        // data in
        writeRegister(controller, 0x12, 0); writeRegister(controller, 0x13, 0); writeRegister(controller, 0x14, 36)
        writeRegister(controller, 0x18, 0x20)
        controller.writeChipRegister(isDataRegister: false, value: 0x19)
        var inquiry: [UInt8] = []
        while controller.readChipRegister(isDataRegister: false) & 0x01 != 0 {
            inquiry.append(controller.readChipRegister(isDataRegister: true))
        }
        XCTAssertEqual(inquiry.count, 36)
        XCTAssertEqual(String(decoding: inquiry[8..<16], as: UTF8.self), "SEAGATE ")
        XCTAssertEqual(readRegister(controller, 0x17), 0x1b)        // status phase
        writeRegister(controller, 0x18, 0xa0)
        controller.writeChipRegister(isDataRegister: false, value: 0x19)
        XCTAssertEqual(controller.readChipRegister(isDataRegister: true), 0x00)
        XCTAssertEqual(readRegister(controller, 0x17), 0x1f)        // message in
        writeRegister(controller, 0x18, 0xa0)
        controller.writeChipRegister(isDataRegister: false, value: 0x19)
        XCTAssertEqual(controller.readChipRegister(isDataRegister: true), 0x00) // COMMAND COMPLETE
        XCTAssertEqual(readRegister(controller, 0x17), 0x20)
        writeRegister(controller, 0x18, 0x03)                       // NEGATE ACK
        XCTAssertEqual(readRegister(controller, 0x17), 0x85)        // bus free
    }
}
