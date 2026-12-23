import XCTest
@testable import XIRI

/// Changing the disc of the CD-ROM drive while the machine runs.
final class CompactDiscChangeTests: XCTestCase {
    var folder = ""

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "xiri-cd-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: folder) }

    func makeDisc(_ name: String, filledWith byte: UInt8, blocks: Int = 8) -> String {
        let path = folder + "/" + name
        FileManager.default.createFile(atPath: path, contents: Data(repeating: byte, count: blocks * 512))
        return path
    }

    func makeDrive(_ path: String?) throws -> SCSIStorageDevice { try SCSIStorageDevice(imagePath: path, deviceKind: .compactDiscReader) }

    /// Sense key and code of a command that must fail.
    func failure(_ drive: SCSIStorageDevice, _ command: [UInt8], file: StaticString = #filePath, line: UInt = #line) -> [UInt8] {
        XCTAssertEqual(drive.executeCommand(command, dataFromInitiator: []).statusByte, 0x02, file: file, line: line)
        let sense = drive.executeCommand([0x03, 0, 0, 0, 18, 0], dataFromInitiator: []).dataForInitiator
        return [sense[2], sense[12]]
    }

    func succeeds(_ drive: SCSIStorageDevice, _ command: [UInt8]) -> Bool {
        drive.executeCommand(command, dataFromInitiator: []).statusByte == 0
    }

    let testUnitReady: [UInt8] = [0, 0, 0, 0, 0, 0]
    let readFirstBlock: [UInt8] = [0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0]
    let readCapacity: [UInt8] = [0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    let lockDoor: [UInt8] = [0x1e, 0, 0, 0, 1, 0], unlockDoor: [UInt8] = [0x1e, 0, 0, 0, 0, 0]
    let eject: [UInt8] = [0x1b, 0, 0, 0, 2, 0]

    func testEmptyDriveIdentifiesItselfButHasNoMedium() throws {
        let drive = try makeDrive(nil)
        XCTAssertEqual(drive.executeCommand([0x12, 0, 0, 0, 36, 0], dataFromInitiator: []).dataForInitiator[0], 0x05)
        for command in [testUnitReady, readFirstBlock, readCapacity, [0x1b, 0, 0, 0, 1, 0]] {
            XCTAssertEqual(failure(drive, command), [0x02, 0x3a])
        }
        XCTAssertTrue(succeeds(drive, eject))
        XCTAssertTrue(succeeds(drive, lockDoor))
    }

    func testDiscPresentFromTheStartIsNotReportedAsNew() throws {
        XCTAssertTrue(succeeds(try makeDrive(makeDisc("a", filledWith: 1)), testUnitReady))
    }

    func testNewDiscIsReportedOnceAndThenRead() throws {
        let drive = try makeDrive(makeDisc("a", filledWith: 0xaa))
        XCTAssertEqual(drive.executeCommand(readFirstBlock, dataFromInitiator: []).dataForInitiator.first, 0xaa)
        try drive.insertDisc(imagePath: makeDisc("b", filledWith: 0xbb, blocks: 20))
        XCTAssertTrue(succeeds(drive, [0x12, 0, 0, 0, 36, 0]), "INQUIRY leaves the report for the next command")
        XCTAssertEqual(failure(drive, readFirstBlock), [0x06, 0x28])
        XCTAssertEqual(drive.executeCommand(readFirstBlock, dataFromInitiator: []).dataForInitiator, [UInt8](repeating: 0xbb, count: 512))
        XCTAssertEqual(drive.executeCommand(readCapacity, dataFromInitiator: []).dataForInitiator[3], 19)
    }

    func testLockedDiscStaysUnlessForced() throws {
        let first = makeDisc("a", filledWith: 1), second = makeDisc("b", filledWith: 2)
        let drive = try makeDrive(first)
        XCTAssertTrue(succeeds(drive, lockDoor))
        XCTAssertTrue(drive.isDiscLocked)
        XCTAssertEqual(failure(drive, eject), [0x05, 0x53])
        XCTAssertThrowsError(try drive.ejectDisc())
        XCTAssertThrowsError(try drive.insertDisc(imagePath: second))
        XCTAssertEqual(drive.imagePath, first)
        XCTAssertTrue(succeeds(drive, testUnitReady), "a refused change goes unnoticed")
        try drive.insertDisc(imagePath: second, force: true)
        XCTAssertEqual(drive.imagePath, second)
        XCTAssertFalse(drive.isDiscLocked)
    }

    func testGuestEjectsWithStandardAndToshibaCommands() throws {
        let path = makeDisc("a", filledWith: 1)
        for command in [eject, [0xc4, 1, 0, 0, 0, 0, 0, 0, 0, 0]] {
            let drive = try makeDrive(path)
            var ejected: [String] = []
            drive.guestEjectedDiscHandler = { [unowned drive] in ejected.append($0); XCTAssertNil(drive.imagePath) }
            XCTAssertTrue(succeeds(drive, lockDoor) && succeeds(drive, unlockDoor))
            XCTAssertTrue(succeeds(drive, command))
            XCTAssertEqual(ejected, [path])
            XCTAssertEqual(failure(drive, testUnitReady), [0x02, 0x3a])
            XCTAssertTrue(succeeds(drive, command))
            XCTAssertEqual(ejected.count, 1, "an empty drive has nothing to eject")
        }
    }

    func testUnreadableImageLeavesTheOldDisc() throws {
        let path = makeDisc("a", filledWith: 1)
        let drive = try makeDrive(path)
        XCTAssertThrowsError(try drive.insertDisc(imagePath: folder + "/missing"))
        XCTAssertThrowsError(try drive.insertDisc(imagePath: folder), "a folder is no disc")
        XCTAssertEqual(drive.imagePath, path)
        XCTAssertTrue(succeeds(drive, testUnitReady))
    }

    func testBusResetUnlocksTheDoor() throws {
        let controller = WesternDigitalSCSIController(physicalAddressSpace: PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20))
        let drive = try makeDrive(makeDisc("a", filledWith: 1))
        controller.targets[4] = drive
        XCTAssertTrue(succeeds(drive, lockDoor))
        controller.writeDMARegister(offset: 0x94, value: 0x01)
        XCTAssertFalse(drive.isDiscLocked)
    }

    func testHardDiskIgnoresEjectAndLock() throws {
        let drive = try SCSIStorageDevice(imagePath: makeDisc("disk", filledWith: 7), deviceKind: .hardDisk)
        XCTAssertTrue(succeeds(drive, lockDoor) && succeeds(drive, eject) && succeeds(drive, testUnitReady))
        XCTAssertFalse(drive.isDiscLocked)
    }
}
