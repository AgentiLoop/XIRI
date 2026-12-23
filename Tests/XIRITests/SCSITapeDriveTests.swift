import XCTest
@testable import XIRI

final class SCSITapeDriveTests: XCTestCase {
    private var folder = "", drive: SCSITapeDrive!
    private var path: String { folder + "/a.tap" }

    override func setUpWithError() throws {
        folder = SavedMachine.absolute(NSTemporaryDirectory() + "xiri-tape-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        drive = try SCSITapeDrive(tapePath: path)
    }
    override func tearDown() { drive = nil; try? FileManager.default.removeItem(atPath: folder) }

    private struct Answer: Equatable {
        var data = [UInt8](), key: UInt8 = 0, code: UInt8 = 0, qualifier: UInt8 = 0, flags: UInt8 = 0, information: Int32?
        var isGood = true
    }

    /// Sends a command and, if it fails, asks why, as every driver does.
    @discardableResult private func send(_ command: [UInt8], _ data: [UInt8] = []) -> Answer {
        XCTAssertEqual(drive.dataOutLength(for: command), data.count)
        let outcome = drive.executeCommand(command, dataFromInitiator: data)
        guard outcome.statusByte != 0 else { return Answer(data: outcome.dataForInitiator) }
        let sense = drive.executeCommand([3, 0, 0, 0, 18, 0], dataFromInitiator: []).dataForInitiator
        let number = sense[3...6].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return Answer(data: outcome.dataForInitiator, key: sense[2] & 15, code: sense[12], qualifier: sense[13], flags: sense[2] & 0xf0,
                      information: sense[0] & 0x80 != 0 ? Int32(bitPattern: number) : nil, isGood: false)
    }
    private func six(_ code: UInt8, _ flags: UInt8, _ count: Int) -> [UInt8] {
        [code, flags, UInt8(truncatingIfNeeded: count >> 16), UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count), 0]
    }
    @discardableResult private func write(_ data: [UInt8]) -> Answer { send(six(0x0a, 0, data.count), data) }
    private func read(_ count: Int, sili: Bool = false) -> Answer { send(six(0x08, sili ? 2 : 0, count)) }
    @discardableResult private func space(_ code: UInt8, _ count: Int) -> Answer { send(six(0x11, code, count)) }
    @discardableResult private func mark(_ count: Int = 1, set: Bool = false) -> Answer { send(six(0x10, set ? 2 : 0, count)) }
    private func rewind() { XCTAssertTrue(send(six(1, 1, 0)).isGood) }
    private var position: Int { send([0x34, 1, 0, 0, 0, 0, 0, 0, 0, 0]).data[4...7].reduce(0) { $0 << 8 | Int($1) } }
    private func setBlockLength(_ length: Int) {
        XCTAssertTrue(send([0x15, 0x10, 0, 0, 12, 0], [0, 0, 0x10, 8, 0, 0, 0, 0, 0, UInt8(length >> 16), UInt8(length >> 8 & 255), UInt8(length & 255)]).isGood)
    }
    private func bytes(_ count: Int, _ seed: Int = 0) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ seed) } }

    func testRecordsKeepTheirLengthsAndTheFileIsATapImage() throws {
        write([1, 2, 3])
        write(bytes(1000))
        mark()
        XCTAssertEqual([UInt8](try Data(contentsOf: URL(fileURLWithPath: path)).prefix(16)), [3, 0, 0, 0, 1, 2, 3, 0, 3, 0, 0, 0, 0xe8, 3, 0, 0])
        rewind()
        // Shorter and longer than asked for.
        XCTAssertEqual(read(8), Answer(data: [1, 2, 3], flags: 0x20, information: 5, isGood: false))
        XCTAssertEqual(read(600), Answer(data: Array(bytes(1000).prefix(600)), flags: 0x20, information: -400, isGood: false))
        XCTAssertEqual(read(10), Answer(qualifier: 1, flags: 0x80, information: 10, isGood: false))
        XCTAssertEqual(read(10), Answer(key: 8, qualifier: 5, information: 10, isGood: false))
        rewind()
        XCTAssertEqual(read(8, sili: true), Answer(data: [1, 2, 3]))
        setBlockLength(0)
        XCTAssertEqual(read(600, sili: true).isGood, true)
        XCTAssertEqual(position, 2)
    }

    func testFixedBlocks() {
        setBlockLength(4)
        XCTAssertTrue(send(six(0x0a, 1, 3), bytes(12)).isGood)
        mark()
        write(bytes(6))
        rewind()
        XCTAssertEqual(send(six(8, 1, 2)).data, Array(bytes(12).prefix(8)))
        XCTAssertEqual(send(six(8, 1, 5)), Answer(data: Array(bytes(12).suffix(4)), qualifier: 1, flags: 0x80, information: 4, isGood: false))
        XCTAssertEqual(send(six(8, 1, 2)), Answer(flags: 0x20, information: 2, isGood: false))
        XCTAssertEqual(send(six(8, 1, 2)), Answer(key: 8, qualifier: 5, information: 2, isGood: false))
        XCTAssertEqual(send(six(8, 3, 2)).key, 5)
    }

    func testSpacing() {
        for number in 0..<3 { write([UInt8(number)]); write([UInt8(number + 10)]); mark() }
        rewind()
        XCTAssertTrue(space(1, 2).isGood)
        XCTAssertEqual(position, 6)
        XCTAssertEqual(read(1).data, [2])
        XCTAssertEqual(space(0, 5), Answer(qualifier: 1, flags: 0x80, information: 4, isGood: false))
        // Backwards over a mark: before it.
        XCTAssertTrue(space(1, -2).isGood)
        XCTAssertEqual(position, 5)
        XCTAssertEqual(space(0, -1), Answer())
        XCTAssertEqual(read(1).data, [11])
        XCTAssertEqual(space(1, -9), Answer(qualifier: 4, flags: 0x40, information: 8, isGood: false))
        XCTAssertEqual(position, 0)
        XCTAssertTrue(space(3, 0).isGood)
        XCTAssertEqual(position, 9)
        XCTAssertEqual(space(1, 1), Answer(key: 8, qualifier: 5, information: 1, isGood: false))
        XCTAssertEqual(space(2, 1).key, 5)
    }

    func testLocateBothWays() {
        for number in 0..<50 { write([UInt8](repeating: UInt8(number), count: number + 1)) }
        for target in [40, 30, 3, 0, 49] {
            XCTAssertTrue(send([0x2b, 2, 0, 0, 0, 0, UInt8(target), 0, 0, 0]).isGood)
            XCTAssertEqual(position, target)
            XCTAssertEqual(read(100, sili: true).data.first, UInt8(target))
        }
        XCTAssertEqual(send([0x2b, 0, 0, 0, 0, 0, 99, 0, 0, 0]).key, 8)
    }

    func testWritingEndsWhatFollows() {
        for number in 0..<5 { write([UInt8(number)]); mark() }
        rewind()
        space(1, 2)
        write([99])
        XCTAssertEqual(read(1).key, 8)
        XCTAssertEqual(position, 5)
        space(1, -1)
        XCTAssertTrue(send(six(0x19, 1, 0)).isGood)
        XCTAssertEqual(read(1).key, 8)
        XCTAssertEqual(position, 3)
    }

    func testSetmarksStopOnlyBlocksAndFiles() {
        write([1]); mark(2, set: true); write([2]); mark()
        rewind()
        XCTAssertEqual(read(1).data, [1])
        XCTAssertEqual(read(1).data, [2])
        rewind()
        XCTAssertEqual(space(1, 1), Answer(qualifier: 3, flags: 0x80, information: 1, isGood: false))
        rewind()
        XCTAssertTrue(space(4, 2).isGood)
        XCTAssertEqual(position, 3)
        XCTAssertEqual(read(1).data, [2])
    }

    func testAFullTapeWarnsFirst() {
        drive.capacity = SCSITapeDrive.warningLength + 1000
        XCTAssertTrue(write(bytes(900)).isGood)
        XCTAssertEqual(write(bytes(100)), Answer(qualifier: 2, flags: 0x40, information: 0, isGood: false))
        XCTAssertEqual(mark().flags, 0x40)
        XCTAssertEqual(position, 3, "both were written")
        for _ in 0..<3 { XCTAssertEqual(write(bytes(1 << 20)).key, 0) }
        XCTAssertEqual(write(bytes(1 << 20)), Answer(key: 13, qualifier: 2, flags: 0x40, information: 1 << 20, isGood: false))
        XCTAssertEqual(position, 6)
    }

    func testAnyOtherFileCanOnlyBeRead() throws {
        let content = bytes(25_000), other = folder + "/a.tar"
        try Data(content).write(to: URL(fileURLWithPath: other))
        try drive.insertTape(path: other)
        XCTAssertEqual(send(six(0, 0, 0)).key, 6)
        XCTAssertEqual(send([0x1a, 0, 0, 0, 12, 0]).data[2], 0x90, "write-protected")
        XCTAssertEqual((0..<3).flatMap { _ in read(10_240, sili: true).data }, content)
        XCTAssertEqual(read(10_240).flags, 0x80)
        XCTAssertEqual(read(10_240).key, 8)
        XCTAssertTrue(space(1, -1).isGood)
        XCTAssertTrue(space(0, -1).isGood)
        XCTAssertEqual(read(10_240, sili: true).data, Array(content.suffix(4520)))
        XCTAssertEqual(write([1]).key, 7)
        XCTAssertEqual(mark().key, 7)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: other)), Data(content))
    }

    func testChangingTapes() throws {
        write([5])
        XCTAssertTrue(send(six(0x1e, 0, 1)).isGood)
        XCTAssertThrowsError(try drive.ejectTape())
        XCTAssertEqual(send(six(0x1b, 0, 0)).code, 0x53)
        send(six(0x1e, 0, 0))
        var ejected = [String]()
        drive.guestEjectedTapeHandler = { ejected.append($0) }
        XCTAssertTrue(send(six(0x1b, 0, 0)).isGood)
        XCTAssertEqual(ejected, [path])
        XCTAssertEqual(send(six(0, 0, 0)), Answer(key: 2, code: 0x3a, isGood: false))
        try drive.insertTape(path: path)
        XCTAssertEqual(send(six(0, 0, 0)).code, 0x28)
        XCTAssertEqual(read(1).data, [5])
        try drive.insertTape(path: path)
        XCTAssertThrowsError(try SCSITapeDrive(tapePath: path), "the first has it")
        XCTAssertThrowsError(try drive.insertTape(path: folder))
        XCTAssertEqual(drive.tapePath, path, "a tape that cannot be read changes nothing")
    }

    func testResetRewindsAndSaysSo() {
        drive.busWasReset()
        XCTAssertTrue(send(six(0, 0, 0)).isGood)
        write([1])
        drive.busWasReset()
        XCTAssertEqual(send(six(0, 0, 0)).code, 0x29)
        XCTAssertEqual(position, 0)
    }

    func testDamagedAndCutImages() throws {
        write([1]); write([2]); write([3])
        drive = nil
        var image = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
        // Each takes 10 bytes; the top byte of the length says "read with an error".
        (image[10 + 3], image[10 + 9]) = (0x80, 0x80)
        image.removeLast(3)
        try Data(image).write(to: URL(fileURLWithPath: path))
        drive = try SCSITapeDrive(tapePath: path)
        XCTAssertEqual(read(1).data, [1])
        XCTAssertEqual(read(1).key, 3)
        XCTAssertEqual(read(1).key, 8, "a record without its end is none")
        XCTAssertTrue(write([4]).isGood)
        space(0, -1)
        XCTAssertEqual(read(1).data, [4])
    }

    func testModesAndIdentity() {
        XCTAssertEqual(String(decoding: send([0x12, 0, 0, 0, 36, 0]).data[8..<22], as: UTF8.self), "ARCHIVE Python")
        XCTAssertEqual(send(six(5, 0, 0)).data, [0, 255, 255, 255, 0, 1])
        setBlockLength(1024)
        XCTAssertEqual(Array(send([0x1a, 0, 0x11, 0, 22, 0]).data[4...]), [0x13, 0, 0, 0, 0, 0, 4, 0, 0x11, 6, 1, 0, 0, 3, 0, 0].map { UInt8($0) })
        XCTAssertEqual(send([0x15, 0x10, 0, 0, 12, 0], [0, 0, 0x10, 8, 0x80, 0, 0, 0, 0, 0, 2, 0]).code, 0x26)
        XCTAssertEqual(send([0x4d] + [UInt8](repeating: 0, count: 9)).code, 0x20)
    }

    func testStateGoesOnInTheMiddle() throws {
        write([1]); write([2]); write([3]); rewind(); _ = read(1)
        XCTAssertEqual(position, 1)
        let saved = MachineState()
        drive.transferState(saved)
        XCTAssertNil(saved.problem)
        let names = Set(Mirror(reflecting: drive!).children.compactMap(\.label)), known = Set(saved.entries.keys)
        XCTAssertEqual(names.subtracting(known), ["capacity", "lock", "guestEjectedTapeHandler"])
        drive = nil
        drive = try SCSITapeDrive(tapePath: nil)
        var loading = MachineState(loading: saved.entries)
        drive.transferState(loading)
        XCTAssertEqual(loading.notes, [])
        XCTAssertEqual(read(1).data, [2])
        // The backup went on a little after it was saved: the same tape.
        write([9]); write([9])
        loading = MachineState(loading: saved.entries)
        drive.transferState(loading)
        XCTAssertEqual(loading.notes, [])
        XCTAssertEqual(position, 1)
        XCTAssertEqual(read(1).data, [2])
        // Written from the beginning since: IRIX is told of another tape.
        rewind(); write([7]); write([8]); write([9])
        loading = MachineState(loading: saved.entries)
        drive.transferState(loading)
        XCTAssertEqual(loading.notes.count, 1)
        XCTAssertEqual(send(six(0, 0, 0)).code, 0x28)
        XCTAssertEqual(position, 0)
        drive = nil
        try FileManager.default.removeItem(atPath: path)
        drive = try SCSITapeDrive(tapePath: nil)
        loading = MachineState(loading: saved.entries)
        drive.transferState(loading)
        XCTAssertNil(drive.tapePath)
        XCTAssertEqual(loading.notes.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }
}
