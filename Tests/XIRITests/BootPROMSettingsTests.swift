import XCTest
@testable import XIRI

final class BootPROMSettingsTests: XCTestCase {
    /// What revision 005 writes into an empty NVRAM, but for text it never uses.
    private func memoryOfThePROM() -> [UInt8] {
        var memory = [UInt8](repeating: 0, count: 256)
        memory[1] = 6
        memory.replaceSubrange(2..<4, with: [0x67, 0])
        memory.replaceSubrange(0x74..<0x7a, with: Array("9600".utf8) + [0, 0x30])
        memory[0] = DisklessFileTree.checksum(ofNonvolatileMemory: memory)
        return memory
    }

    func testConsoleMovesAndNothingElseChanges() {
        let before = memoryOfThePROM()
        XCTAssertEqual(BootPROMSettings.usesSerialConsole(before), false)
        let moved = BootPROMSettings.settingConsole(toSerialPort: true, in: before)
        XCTAssertEqual(BootPROMSettings.usesSerialConsole(moved), true)
        XCTAssertEqual((1..<256).filter { moved[$0] != before[$0] }, [2])
        XCTAssertEqual(BootPROMSettings.settingConsole(toSerialPort: false, in: moved), before)
    }

    func testDamagedOrMissingMemoryIsNoAnswer() {
        var memory = memoryOfThePROM()
        memory[0x80] ^= 1
        XCTAssertNil(BootPROMSettings.usesSerialConsole(memory))
        XCTAssertNil(BootPROMSettings.usesSerialConsole([]))
    }

    func testNewMachineStartsFromItsDisk() {
        let memory = BootPROMSettings.withSerialConsole
        XCTAssertEqual(BootPROMSettings.usesSerialConsole(memory), true)
        XCTAssertFalse(DisklessFileTree.startsDiskless(nonvolatileMemory: memory))
        XCTAssertEqual(Array(memory[0xbb...0xbe]), [192, 0, 2, 1])
        XCTAssertTrue(memory[4..<0x74].allSatisfy { $0 == 0 })
    }
}
