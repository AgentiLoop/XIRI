// SCSITapeDrive.swift — a DAT drive, the ARCHIVE Python that IRIX 5.3 knows
// (master.d/scsi), on the SCSI bus. Commands and sense data follow the ANSI
// SCSI-2 standard (X3.131-1994), chapter 10; which of them matter was read
// from IRIX's driver tpsc and its header sys/tpsc.h. One partition; no audio.
// Not compared with a real drive.

import Foundation

public final class SCSITapeDrive: SCSITarget {
    public var deviceKind: SCSIStorageDevice.DeviceKind { .tapeDrive }
    /// A 90 m DDS tape. The drive warns when little is left.
    static let standardCapacity = 2_000_000_000, warningLength = 4 << 20

    private var tape: TapeCartridge?
    var capacity = standardCapacity
    /// Records and marks before the tape's present place.
    private var position = 0
    /// Fixed block length, or 0 for blocks as long as each command says.
    private var blockLength = 512
    private var sense = Sense()
    /// What the next command is told instead: a new tape, or a reset.
    private var unitAttentionCode: UInt8 = 0
    private var preventsRemoval = false
    /// The host changes tapes from its own threads while the guest sends commands.
    private let lock = NSLock()
    /// Called on the emulation thread after the guest has ejected the tape, with the file's path.
    public var guestEjectedTapeHandler: ((String) -> Void)?

    private struct Sense: Codable, Equatable {
        var key: UInt8 = 0, code: UInt8 = 0, qualifier: UInt8 = 0
        /// Filemark 0x80, end of medium 0x40, incorrect length 0x20.
        var flags: UInt8 = 0
        var information: Int?
    }

    /// Without a path the drive is empty.
    public init(tapePath: String?) throws { tape = try tapePath.map { try TapeCartridge(path: $0) } }

    // MARK: The host

    public var tapePath: String? { lock.withLock { tape?.path } }
    public var isTapeReadOnly: Bool { lock.withLock { tape?.isReadOnly ?? false } }

    public func insertTape(path: String, force: Bool = false) throws {
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        try lock.withLock {
            if preventsRemoval, tape != nil, !force { throw SCSIStorageDevice.DiscChangeError.discIsLocked }
            let isSame = tape?.path == path
            if isSame { removeTape() }      // Its lock on the file would stand in the way.
            let new = try TapeCartridge(path: path)
            removeTape()
            tape = new
            unitAttentionCode = 0x28
        }
    }

    public func ejectTape(force: Bool = false) throws {
        try lock.withLock {
            if preventsRemoval, tape != nil, !force { throw SCSIStorageDevice.DiscChangeError.discIsLocked }
            removeTape()
        }
    }

    private func removeTape() { (tape, position, preventsRemoval, unitAttentionCode) = (nil, 0, false, 0) }

    public func busWasReset() {
        lock.withLock {
            preventsRemoval = false
            blockLength = 512
            guard let tape, position != 0 else { return }
            tape.rewind()
            position = 0
            unitAttentionCode = 0x29
        }
    }

    // MARK: Commands

    public func dataOutLength(for commandBlock: [UInt8]) -> Int {
        switch commandBlock[0] {
        case 0x0a:
            let count = Self.number(commandBlock, 2...4)
            if commandBlock[1] & 1 == 0 { return count }
            return blockLength == 0 ? 0 : count * blockLength
        case 0x15: return Int(commandBlock[4])
        case 0x55, 0x4c: return Self.number(commandBlock, 7...8)
        case 0x3b: return Self.number(commandBlock, 6...8)
        default: return 0
        }
    }

    public func executeCommand(_ commandBlock: [UInt8], dataFromInitiator: [UInt8]) -> SCSICommandOutcome {
        lock.lock()
        let pathBefore = tape?.path
        let outcome = execute(commandBlock, dataFromInitiator)
        let ejectedPath = tape == nil ? pathBefore : nil
        lock.unlock()
        if let ejectedPath { guestEjectedTapeHandler?(ejectedPath) }
        return outcome
    }

    private static func number(_ bytes: [UInt8], _ range: ClosedRange<Int>) -> Int { bytes[range].reduce(0) { $0 << 8 | Int($1) } }

    private func good(_ data: [UInt8] = [], allocationLength: Int = .max) -> SCSICommandOutcome {
        sense = Sense()
        return SCSICommandOutcome(statusByte: SCSICommandOutcome.goodStatus, dataForInitiator: Array(data.prefix(allocationLength)))
    }

    private func check(_ key: UInt8, _ code: UInt8, _ qualifier: UInt8 = 0, flags: UInt8 = 0, information: Int? = nil, data: [UInt8] = []) -> SCSICommandOutcome {
        sense = Sense(key: key, code: code, qualifier: qualifier, flags: flags, information: information)
        return SCSICommandOutcome(statusByte: SCSICommandOutcome.checkConditionStatus, dataForInitiator: data)
    }

    private var invalidField: SCSICommandOutcome { check(0x05, 0x24) }
    private func endOfData(_ missing: Int, data: [UInt8] = []) -> SCSICommandOutcome { check(0x08, 0x00, 0x05, information: missing, data: data) }

    private func execute(_ command: [UInt8], _ data: [UInt8]) -> SCSICommandOutcome {
        switch command[0] {
        case 0x03: return good(takeSense(), allocationLength: command[4] == 0 ? 4 : Int(command[4]))
        case 0x12:
            guard command[1] & 1 == 0 else { return invalidField }
            let identity = "ARCHIVE Python 01931-XXX5.AC".utf8
            let answer: [UInt8] = [0x01, 0x80, 0x02, 0x02, 31, 0, 0, 0x10] + identity
            // Asking for the name leaves an earlier problem alone.
            return SCSICommandOutcome(statusByte: SCSICommandOutcome.goodStatus, dataForInitiator: Array(answer.prefix(Int(command[4]))))
        default: break
        }
        if unitAttentionCode != 0 {
            defer { unitAttentionCode = 0 }
            return check(0x06, unitAttentionCode)
        }
        switch command[0] {
        case 0x05: return good([0, 0xff, 0xff, 0xff, 0, 1])                                       // READ BLOCK LIMITS
        case 0x15: return modeSelect(data)
        case 0x16, 0x17: return good()                                                            // RESERVE, RELEASE
        case 0x1a: return modeSense(page: command[2] & 0x3f, allocationLength: Int(command[4]))
        case 0x1d: return good()                                                                  // SEND DIAGNOSTIC
        case 0x1e: preventsRemoval = command[4] & 1 != 0; return good()
        case 0x1b where tape == nil && command[4] & 1 == 0: return good()
        case 0x00, 0x01, 0x08, 0x0a, 0x10, 0x11, 0x19, 0x1b, 0x2b, 0x34: break
        default: return check(0x05, 0x20)
        }
        guard let tape else { return check(0x02, 0x3a) }
        switch command[0] {
        case 0x01: rewind(tape); return good()
        case 0x08: return read(tape, command)
        case 0x0a: return write(tape, command, data)
        case 0x10:
            guard !tape.isReadOnly else { return check(0x07, 0x27) }
            return afterWriting(tape, wrote: Self.number(command, 2...4)) { tape.write(marks: $0, areSetMarks: command[1] & 2 != 0) }
        case 0x11: return space(tape, command)
        case 0x19:
            guard !tape.isReadOnly else { return check(0x07, 0x27) }
            return tape.erase() ? good() : check(0x03, 0x0c)
        case 0x1b:
            rewind(tape)
            guard command[4] & 1 == 0 else { return good() }
            if preventsRemoval { return check(0x05, 0x53, 0x02) }
            tape.flush()
            removeTape()
            return good()
        case 0x2b: return locate(tape, Self.number(command, 3...6))
        case 0x34:
            let place = withUnsafeBytes(of: UInt32(position).bigEndian, Array.init)
            return good([position == 0 ? 0x80 : 0, 0, 0, 0] + place + place + [UInt8](repeating: 0, count: 8))
        default: return good()
        }
    }

    private func takeSense() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 18)
        bytes[0] = sense.information == nil ? 0x70 : 0xf0
        bytes[2] = sense.key | sense.flags
        // Two's complement when more was there than asked for.
        bytes.replaceSubrange(3..<7, with: withUnsafeBytes(of: UInt32(truncatingIfNeeded: sense.information ?? 0).bigEndian, Array.init))
        bytes[7] = 10
        bytes[12] = sense.code
        bytes[13] = sense.qualifier
        return bytes
    }

    // MARK: Modes

    private static let modePages: [UInt8: [UInt8]] = [
        0x02: [0x02, 0x0e] + [UInt8](repeating: 0, count: 14),
        0x0f: [0x0f, 0x0e] + [UInt8](repeating: 0, count: 14),                              // No compression.
        0x10: [0x10, 0x0e, 0, 0, 40, 40, 0, 0, 0xe0, 0, 0x18, 0, 0, 0, 0, 0],               // Tells of block numbers and setmarks.
        0x11: [0x11, 0x06, 1, 0, 0, 3, 0, 0],                                               // One more partition possible, none made.
    ]

    private func modeSense(page: UInt8, allocationLength: Int) -> SCSICommandOutcome {
        var pages = [UInt8]()
        if page == 0x3f { pages = Self.modePages.sorted { $0.key < $1.key }.flatMap(\.value) }
        else if let one = Self.modePages[page] { pages = one }
        else if page != 0 { return invalidField }
        let block: [UInt8] = [0x13, 0, 0, 0, 0] + withUnsafeBytes(of: UInt32(blockLength).bigEndian, Array.init).dropFirst()
        // Buffered writing; bit 7 is the cassette's write protection.
        let header: [UInt8] = [UInt8(3 + block.count + pages.count), 0, (tape?.isReadOnly ?? false ? 0x80 : 0) | 0x10, UInt8(block.count)]
        return good(header + block + pages, allocationLength: allocationLength)
    }

    private func modeSelect(_ data: [UInt8]) -> SCSICommandOutcome {
        guard data.count >= 4 else { return data.isEmpty ? good() : check(0x05, 0x1a) }
        var length = blockLength, rest = 4
        if data[3] >= 8 {
            guard data.count >= 12 else { return check(0x05, 0x1a) }
            // The default, DDS, or no change: 0x80 would be music.
            guard [0x00, 0x13, 0x7f].contains(data[4]) else { return check(0x05, 0x26) }
            length = Self.number(data, 9...11)
            rest = 4 + Int(data[3])
        }
        while rest + 2 <= data.count {
            // Making a second partition is the one wish that cannot be passed over.
            if data[rest] & 0x3f == 0x11, rest + 3 < data.count, data[rest + 3] != 0 { return check(0x05, 0x26) }
            rest += 2 + Int(data[rest + 1])
        }
        blockLength = length
        return good()
    }

    // MARK: Moving

    private func rewind(_ tape: TapeCartridge) {
        tape.rewind()
        position = 0
    }

    private func next(_ tape: TapeCartridge) -> TapeCartridge.Item {
        let item = tape.next()
        if item != .end { position += 1 }
        return item
    }

    private func previous(_ tape: TapeCartridge) -> TapeCartridge.Item {
        let item = tape.previous()
        if item != .beginning { position -= 1 }
        return item
    }

    private func locate(_ tape: TapeCartridge, _ target: Int) -> SCSICommandOutcome {
        if target < position / 2 { rewind(tape) }
        while position > target { if previous(tape) == .beginning { position = 0 } }
        while position < target { if next(tape) == .end { return endOfData(target - position) } }
        return good()
    }

    private func space(_ tape: TapeCartridge, _ command: [UInt8]) -> SCSICommandOutcome {
        let code = command[1] & 7, unsigned = Self.number(command, 2...4), count = unsigned >= 0x80_0000 ? unsigned - 0x100_0000 : unsigned
        guard code != 2, code < 5 else { return invalidField }
        if code == 3 {
            while next(tape) != .end {}
            return good()
        }
        // What is not passed is told as a number without a sign.
        var left = abs(count)
        while left > 0 {
            let item = count > 0 ? next(tape) : previous(tape)
            switch (item, code) {
            case (.end, _): return endOfData(left)
            case (.beginning, _): position = 0; return check(0, 0, 0x04, flags: 0x40, information: left)
            case (.fileMark, 0): return check(0, 0, 0x01, flags: 0x80, information: left)
            case (.setMark, 0), (.setMark, 1): return check(0, 0, 0x03, flags: 0x80, information: left)
            case (.record, 0), (.damaged, 0), (.fileMark, 1), (.setMark, 4): left -= 1
            default: break
            }
        }
        return good()
    }

    // MARK: Reading and writing

    private func read(_ tape: TapeCartridge, _ command: [UInt8]) -> SCSICommandOutcome {
        let isFixed = command[1] & 1 != 0, suppressesLength = command[1] & 2 != 0, count = Self.number(command, 2...4)
        guard !isFixed || (blockLength > 0 && !suppressesLength) else { return invalidField }
        guard count > 0 else { return good() }
        var data = [UInt8](), left = isFixed ? count : 1
        while left > 0 {
            let missing = isFixed ? left : count
            switch next(tape) {
            case .end: return endOfData(missing, data: data)
            case .fileMark: return check(0, 0, 0x01, flags: 0x80, information: missing, data: data)
            case .setMark, .beginning: continue
            case .damaged: return check(0x03, 0x11, information: missing, data: data)
            case .record(let offset, let length):
                let wanted = isFixed ? blockLength : count
                if isFixed, length != wanted { return check(0, 0, flags: 0x20, information: missing, data: data) }
                guard let bytes = tape.bytes(at: offset, count: min(length, wanted)) else { return check(0x03, 0x11, information: missing, data: data) }
                data += bytes
                if length != wanted, !(suppressesLength && (length < wanted || blockLength == 0)) {
                    return check(0, 0, flags: 0x20, information: wanted - length, data: data)
                }
                left -= 1
            }
        }
        return good(data)
    }

    private func write(_ tape: TapeCartridge, _ command: [UInt8], _ data: [UInt8]) -> SCSICommandOutcome {
        let isFixed = command[1] & 1 != 0, count = Self.number(command, 2...4)
        guard !isFixed || blockLength > 0 else { return invalidField }
        guard !tape.isReadOnly else { return check(0x07, 0x27) }
        guard count > 0 else { return good() }
        let length = isFixed ? blockLength : count
        let records = stride(from: 0, to: data.count - data.count % length, by: length).map { data[$0..<$0 + length] }
        guard tape.offset + data.count <= capacity else { return check(0x0d, 0, 0x02, flags: 0x40, information: count) }
        return afterWriting(tape, wrote: records.count, asked: count) { _ in tape.write(records: records) }
    }

    /// Near the end every write is done and yet answered with a warning.
    private func afterWriting(_ tape: TapeCartridge, wrote count: Int, asked: Int? = nil, _ body: (Int) -> Bool) -> SCSICommandOutcome {
        guard body(count) else { return check(0x03, 0x0c, information: asked ?? count) }
        position += count
        return tape.offset > capacity - Self.warningLength ? check(0, 0, 0x02, flags: 0x40, information: 0) : good()
    }
}

// MARK: Saved states

extension SCSITapeDrive {
    public func transferState(_ state: MachineState) {
        lock.lock(); defer { lock.unlock() }
        state("position", &position)
        state("blockLength", &blockLength)
        state("sense", &sense)
        state("unitAttentionCode", &unitAttentionCode)
        state("preventsRemoval", &preventsRemoval)
        // The tape itself is not kept, as little as a cassette would be.
        var path = tape?.path, offset = tape?.offset ?? 0, size = tape?.size ?? 0
        state("tape", &path)
        state("offset", &offset)
        state("size", &size)
        var fingerprint = tape?.fingerprint(at: offset) ?? []
        state("fingerprint", &fingerprint)
        guard state.isLoading else { return }
        if path != tape?.path {
            tape = path.flatMap { FileManager.default.fileExists(atPath: $0) ? try? TapeCartridge(path: $0) : nil }
        }
        if let path, tape == nil {
            state.notes.append("the tape \(path) could not be read; the tape drive is empty")
            removeTape()
        } else if let tape, !tape.move(to: offset, fingerprint: fingerprint, smallestSize: size) {
            state.notes.append("the tape \(tape.path) has other content now; it is rewound")
            tape.rewind()
            (position, unitAttentionCode) = (0, 0x28)
        }
    }
}
