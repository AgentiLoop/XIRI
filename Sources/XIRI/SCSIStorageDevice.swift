// SCSIStorageDevice.swift
// SCSI-2 targets backed by host image files: a direct-access hard disk and
// a CD-ROM drive. Commands and data formats follow the ANSI SCSI-2 standard
// (X3.131-1994): INQUIRY, TEST UNIT READY, REQUEST SENSE, READ CAPACITY,
// READ/WRITE(6/10), MODE SENSE/SELECT(6), START STOP UNIT and friends.
// The CD-ROM honours a MODE SELECT block-length change to 512-byte blocks,
// which SGI's PROM and IRIX use for booting and installing from CD. Its disc
// can be changed while the machine runs, as SCSI-2 describes for removable
// media: NOT READY without a disc, a unit attention after a new one, and
// START STOP UNIT and PREVENT ALLOW MEDIUM REMOVAL for ejecting and locking.
// It plays audio CDs (CompactDiscPlayer.swift) and hands their samples to the
// computer: with a block length of 2352 or 2368 bytes, READ returns audio
// sectors, the longer ones followed by 16 bytes with the disc's time, as IRIX
// 5.3's CD audio library expects them from a TOSHIBA drive.

import Foundation

public struct SCSICommandOutcome {
    public var statusByte: UInt8
    public var dataForInitiator: [UInt8]
    public static let goodStatus: UInt8 = 0x00
    public static let checkConditionStatus: UInt8 = 0x02
}

/// A drive on the SCSI bus.
public protocol SCSITarget: AnyObject {
    var deviceKind: SCSIStorageDevice.DeviceKind { get }
    /// How many bytes the initiator must send in the DATA OUT phase.
    func dataOutLength(for commandBlock: [UInt8]) -> Int
    func executeCommand(_ commandBlock: [UInt8], dataFromInitiator: [UInt8]) -> SCSICommandOutcome
    func busWasReset()
    func transferState(_ state: MachineState)
}

public final class SCSIStorageDevice: SCSITarget, TimedDevice {
    public enum DeviceKind { case hardDisk, compactDiscReader, tapeDrive }
    public enum DiscChangeError: Error { case discIsLocked }

    public let deviceKind: DeviceKind
    /// The hard disk's image.
    private var imageFileHandle: FileHandle?
    private var imageSizeInBytes: UInt64 = 0
    /// The CD-ROM drive's disc, if there is one.
    private var disc: CompactDisc?
    private var player = CompactDiscPlayer()
    public private(set) var logicalBlockLength: UInt32 = 512
    public let isReadOnly: Bool
    var senseKey: UInt8 = 0
    var additionalSenseCode: UInt8 = 0
    /// A disc was put in since the last command that could report it.
    private var mediumHasChanged = false
    private var preventsRemoval = false
    /// The host changes discs from its own threads while the guest sends commands.
    private let lock = NSLock()
    /// Called on the emulation thread after the guest has ejected the disc, with the image's path.
    public var guestEjectedDiscHandler: ((String) -> Void)?
    /// What the drive's own audio jacks put out while it plays: 588 frames of
    /// 44.1 kHz, 16-bit stereo, low byte first. Called on the emulation thread.
    public var audioSectorHandler: (([UInt8]) -> Void)?
    /// Seconds of the clock the drive plays by; the emulated machine's without it.
    var playbackClock: (() -> Double)?

    /// An `imagePath` of nil is a CD-ROM drive without a disc.
    public init(imagePath: String?, deviceKind: DeviceKind) throws {
        precondition(deviceKind != .tapeDrive)
        self.deviceKind = deviceKind
        let writable = deviceKind == .hardDisk && imagePath.map(FileManager.default.isWritableFile(atPath:)) == true
        isReadOnly = !writable
        guard let imagePath else { return }
        if deviceKind == .compactDiscReader { disc = try CompactDisc(path: imagePath); return }
        try openHardDiskImage(imagePath)
    }

    /// Set while no other XIRI has the hard disk's image open for writing.
    public private(set) var hasImageToItself = true

    /// Also for another file that has taken the place of the image.
    func openHardDiskImage(_ path: String) throws {
        let url = URL(fileURLWithPath: path)
        let handle = isReadOnly ? try FileHandle(forReadingFrom: url) : try FileHandle(forUpdating: url)
        imageSizeInBytes = try handle.seekToEnd()
        imageFileHandle = handle
        hasImageToItself = isReadOnly || flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0
    }

    // MARK: Changing discs from the host

    public var imagePath: String? { lock.withLock { disc?.path } }

    /// Songs of a folder that did not fit on the disc made of it.
    public var omittedSongCount: Int { lock.withLock { disc?.omittedSongCount ?? 0 } }

    /// The guest has locked the drive's door, as IRIX does while the disc is mounted.
    public var isDiscLocked: Bool { lock.withLock { preventsRemoval && disc != nil } }

    /// Puts a disc in, taking out the one that is there: an image, a CUE sheet
    /// or a folder of songs (CompactDisc.swift). If the image cannot be read, or the disc is locked and `force` is false, nothing changes.
    public func insertDisc(imagePath: String, force: Bool = false) throws {
        precondition(deviceKind == .compactDiscReader)
        let newDisc = try CompactDisc(path: imagePath)
        try lock.withLock {
            if preventsRemoval, disc != nil, !force { throw DiscChangeError.discIsLocked }
            removeDisc()
            disc = newDisc
            mediumHasChanged = true
        }
    }

    public func ejectDisc(force: Bool = false) throws {
        precondition(deviceKind == .compactDiscReader)
        try lock.withLock {
            if preventsRemoval, disc != nil, !force { throw DiscChangeError.discIsLocked }
            removeDisc()
        }
    }

    private func removeDisc() {
        disc = nil
        player = CompactDiscPlayer()
        mediumHasChanged = false
        preventsRemoval = false
    }

    /// A reset of the SCSI bus unlocks the door and stops the music.
    public func busWasReset() { lock.withLock { preventsRemoval = false; player.stop() } }

    // MARK: Playing

    public func advanceEmulatedTime(toInstructionCount currentInstructionCount: UInt64) {
        guard player.state == .playing else { return }
        let time = playbackClock?() ?? Double(currentInstructionCount) / Double(EmulatedTimeBase.processorClockHertz)
        while let sector = nextAudioSector(at: time) { audioSectorHandler?(sector) }
    }

    private func nextAudioSector(at time: Double) -> [UInt8]? {
        lock.withLock {
            guard let disc, let position = player.sectorDue(at: time) else { return nil }
            return (try? disc.readAudio(sector: position)) ?? [UInt8](repeating: 0, count: CompactDisc.audioSectorLength)
        }
    }

    // MARK: Blocks

    private var readsAudio: Bool { logicalBlockLength > CompactDisc.dataSectorLength }

    public var logicalBlockCount: UInt32 {
        if let disc { return readsAudio ? UInt32(disc.leadOut) : UInt32(truncatingIfNeeded: disc.dataByteCount / UInt64(logicalBlockLength)) }
        return UInt32(truncatingIfNeeded: imageSizeInBytes / UInt64(logicalBlockLength))
    }

    /// Length of the CDB for an operation code (SCSI-2 group codes).
    public static func commandDescriptorBlockLength(forOperationCode operationCode: UInt8) -> Int {
        switch operationCode >> 5 {
        case 0: return 6
        case 1, 2: return 10
        case 5: return 12
        default: return 10
        }
    }

    /// How many bytes the initiator must send in the DATA OUT phase.
    public func dataOutLength(for commandBlock: [UInt8]) -> Int {
        switch commandBlock[0] {
        case 0x0a: // WRITE(6)
            let blockCount = commandBlock[4] == 0 ? 256 : Int(commandBlock[4])
            return blockCount * Int(logicalBlockLength)
        case 0x2a, 0x2e: // WRITE(10), WRITE AND VERIFY(10)
            return (Int(commandBlock[7]) << 8 | Int(commandBlock[8])) * Int(logicalBlockLength)
        case 0x15: return Int(commandBlock[4])                         // MODE SELECT(6)
        case 0x55: return Int(commandBlock[7]) << 8 | Int(commandBlock[8]) // MODE SELECT(10)
        case 0x3b: return Int(commandBlock[6]) << 16 | Int(commandBlock[7]) << 8 | Int(commandBlock[8]) // WRITE BUFFER
        default: return 0
        }
    }

    func checkCondition(senseKey: UInt8, additionalSenseCode: UInt8) -> SCSICommandOutcome {
        self.senseKey = senseKey
        self.additionalSenseCode = additionalSenseCode
        return SCSICommandOutcome(statusByte: SCSICommandOutcome.checkConditionStatus, dataForInitiator: [])
    }

    func good(_ data: [UInt8] = [], allocationLength: Int? = nil) -> SCSICommandOutcome {
        senseKey = 0
        additionalSenseCode = 0
        let trimmed = allocationLength.map { Array(data.prefix($0)) } ?? data
        return SCSICommandOutcome(statusByte: SCSICommandOutcome.goodStatus, dataForInitiator: trimmed)
    }

    func readBlocks(logicalBlockAddress: UInt32, blockCount: Int) -> SCSICommandOutcome {
        guard UInt64(logicalBlockAddress) + UInt64(blockCount) <= UInt64(logicalBlockCount) else {
            return checkCondition(senseKey: 0x05, additionalSenseCode: 0x21) // LBA out of range
        }
        do {
            if let disc { return try readDisc(disc, logicalBlockAddress: Int(logicalBlockAddress), blockCount: blockCount) }
            guard let imageFileHandle else { return checkCondition(senseKey: 0x02, additionalSenseCode: 0x3a) }
            try imageFileHandle.seek(toOffset: UInt64(logicalBlockAddress) * UInt64(logicalBlockLength))
            let byteCount = blockCount * Int(logicalBlockLength)
            var data = [UInt8](try imageFileHandle.read(upToCount: byteCount) ?? Data())
            if data.count < byteCount { data += [UInt8](repeating: 0, count: byteCount - data.count) }
            return good(data)
        } catch {
            return checkCondition(senseKey: 0x03, additionalSenseCode: 0x11) // unrecovered read error
        }
    }

    /// The laser is in one place: reading ends the music.
    private func readDisc(_ disc: CompactDisc, logicalBlockAddress: Int, blockCount: Int) throws -> SCSICommandOutcome {
        player.stop(at: logicalBlockAddress / blocksPerSector)
        guard readsAudio else {
            let offset = UInt64(logicalBlockAddress) * UInt64(logicalBlockLength)
            guard let data = try disc.readData(offset: offset, byteCount: blockCount * Int(logicalBlockLength)) else {
                return checkCondition(senseKey: 0x05, additionalSenseCode: 0x64) // illegal mode for this track
            }
            return good(data)
        }
        var data: [UInt8] = []
        data.reserveCapacity(blockCount * Int(logicalBlockLength))
        for sector in logicalBlockAddress..<logicalBlockAddress + blockCount {
            guard let audio = try disc.readAudio(sector: sector) else {
                return checkCondition(senseKey: 0x05, additionalSenseCode: 0x64)
            }
            data += audio
            if Int(logicalBlockLength) > audio.count { data += timeCode(of: disc, at: sector) }
        }
        return good(data)
    }

    /// The disc's own time, from the subcode channel: control, 1 for "position",
    /// track, index, time in the track and time on the disc, in BCD.
    private func timeCode(of disc: CompactDisc, at sector: Int) -> [UInt8] {
        guard let track = disc.track(at: sector) else { return [UInt8](repeating: 0, count: 16) }
        let numbers = [track.number, 1] + Self.minutesSecondsFrames(max(0, sector - track.start))
            + Self.minutesSecondsFrames(sector + CompactDisc.leadInSectors)
        return [Self.control(of: track), 1] + numbers.map { UInt8(($0 / 10) << 4 | $0 % 10) } + [UInt8](repeating: 0, count: 6)
    }

    private static func minutesSecondsFrames(_ sectors: Int) -> [Int] {
        let seconds = sectors / CompactDisc.sectorsPerSecond
        return [seconds / 60, seconds % 60, sectors % CompactDisc.sectorsPerSecond]
    }

    /// The control bits: 4 for data, 0 for audio of two channels.
    private static func control(of track: CompactDisc.Track) -> UInt8 { track.isAudio ? 0 : 4 }

    /// Blocks shorter than a sector are counted, too, in the addresses of the disc's contents.
    private var blocksPerSector: Int { max(1, CompactDisc.dataSectorLength / Int(logicalBlockLength)) }

    /// A place on the disc in the four bytes of READ TOC and READ SUB-CHANNEL.
    private func address(ofSector sector: Int, inMinutes: Bool, isRelative: Bool = false) -> [UInt8] {
        if inMinutes {
            return [0] + Self.minutesSecondsFrames(sector + (isRelative ? 0 : CompactDisc.leadInSectors)).map { UInt8($0) }
        }
        return withUnsafeBytes(of: UInt32(sector * blocksPerSector).bigEndian, Array.init)
    }

    private func tableOfContents(_ disc: CompactDisc, _ commandBlock: [UInt8]) -> SCSICommandOutcome {
        let inMinutes = commandBlock[1] & 0x02 != 0, firstWanted = Int(commandBlock[6])
        guard let first = disc.tracks.first, let last = disc.tracks.last, firstWanted <= last.number || firstWanted == 0xaa else {
            return checkCondition(senseKey: 0x05, additionalSenseCode: 0x24)
        }
        var entries: [UInt8] = []
        for track in disc.tracks where track.number >= firstWanted {
            entries += [0, 0x10 | Self.control(of: track), UInt8(track.number), 0] + address(ofSector: track.start, inMinutes: inMinutes)
        }
        entries += [0, 0x10 | Self.control(of: last), 0xaa, 0] + address(ofSector: disc.leadOut, inMinutes: inMinutes)
        let length = entries.count + 2
        return good([UInt8(length >> 8), UInt8(length & 0xff), UInt8(first.number), UInt8(last.number)] + entries,
                    allocationLength: Int(commandBlock[7]) << 8 | Int(commandBlock[8]))
    }

    private func subchannel(_ disc: CompactDisc, _ commandBlock: [UInt8]) -> SCSICommandOutcome {
        let inMinutes = commandBlock[1] & 0x02 != 0
        var data: [UInt8] = []
        if commandBlock[2] & 0x40 != 0 {
            data = [commandBlock[3]]
            switch commandBlock[3] {
            case 1:
                let position = min(player.position, disc.leadOut - 1)
                guard let track = disc.track(at: position) else { break }
                data += [0x10 | Self.control(of: track), UInt8(track.number), position < track.start ? 0 : 1]
                data += address(ofSector: position, inMinutes: inMinutes)
                data += address(ofSector: max(0, position - track.start), inMinutes: inMinutes, isRelative: true)
            case 2, 3: data += [UInt8](repeating: 0, count: 19) // catalogue number and ISRC: none
            default: return checkCondition(senseKey: 0x05, additionalSenseCode: 0x24)
            }
        }
        return good([0, player.takeStatus(), 0, UInt8(data.count)] + data, allocationLength: Int(commandBlock[7]) << 8 | Int(commandBlock[8]))
    }

    private func play(_ disc: CompactDisc, from start: Int?, to end: Int?, paused: Bool = false) -> SCSICommandOutcome {
        guard let start, let end, start >= 0, start < disc.leadOut, start <= end else {
            return checkCondition(senseKey: 0x05, additionalSenseCode: 0x24)
        }
        return player.play(disc, from: start, to: end, paused: paused) ? good() : checkCondition(senseKey: 0x05, additionalSenseCode: 0x64)
    }

    /// The commands that play; nil for any other.
    private func executeAudioCommand(_ disc: CompactDisc, _ commandBlock: [UInt8]) -> SCSICommandOutcome? {
        func number(_ range: ClosedRange<Int>) -> Int { commandBlock[range].reduce(0) { $0 << 8 | Int($1) } }
        func decimal(_ index: Int) -> Int { Int(commandBlock[index] >> 4) * 10 + Int(commandBlock[index] & 15) }
        func sector(_ minutes: Int, _ seconds: Int, _ frames: Int) -> Int {
            (minutes * 60 + seconds) * CompactDisc.sectorsPerSecond + frames - CompactDisc.leadInSectors
        }
        func track(_ number: Int) -> CompactDisc.Track? { disc.tracks.first { $0.number == number } }
        switch commandBlock[0] {
        case 0x42: return subchannel(disc, commandBlock)
        case 0x45, 0xa5: // PLAY AUDIO(10) and (12)
            let start = number(2...5) == 0xffff_ffff ? player.position : number(2...5) / blocksPerSector
            return play(disc, from: start, to: start + (commandBlock[0] == 0x45 ? number(7...8) : number(6...9)) / blocksPerSector)
        case 0x47: // PLAY AUDIO MSF
            let isHere = commandBlock[3...5].allSatisfy { $0 == 0xff }
            return play(disc, from: isHere ? player.position : sector(Int(commandBlock[3]), Int(commandBlock[4]), Int(commandBlock[5])),
                        to: sector(Int(commandBlock[6]), Int(commandBlock[7]), Int(commandBlock[8])))
        case 0x48: // PLAY AUDIO TRACK INDEX; every track has one index
            let last = disc.tracks.last { $0.number <= Int(commandBlock[7]) }
            return play(disc, from: track(Int(commandBlock[4]))?.start, to: last.map(disc.end))
        case 0x4b: // PAUSE RESUME
            return player.setPaused(commandBlock[8] & 1 == 0) ? good() : checkCondition(senseKey: 0x05, additionalSenseCode: 0x2c)
        case 0xc0: // TOSHIBA AUDIO TRACK SEARCH: by block, time or track; plays to the end, or waits there
            let start: Int?
            switch commandBlock[9] >> 6 {
            case 0: start = number(2...5) / blocksPerSector
            case 1: start = sector(decimal(2), decimal(3), decimal(4))
            default: start = track(decimal(2))?.start
            }
            return play(disc, from: start, to: disc.leadOut, paused: commandBlock[1] & 1 == 0)
        default: return nil
        }
    }

    func writeBlocks(logicalBlockAddress: UInt32, data: [UInt8]) -> SCSICommandOutcome {
        guard !isReadOnly else { return checkCondition(senseKey: 0x07, additionalSenseCode: 0x27) }
        let blockCount = data.count / Int(logicalBlockLength)
        guard UInt64(logicalBlockAddress) + UInt64(blockCount) <= UInt64(logicalBlockCount) else {
            return checkCondition(senseKey: 0x05, additionalSenseCode: 0x21)
        }
        do {
            guard let imageFileHandle else { return checkCondition(senseKey: 0x02, additionalSenseCode: 0x3a) }
            try imageFileHandle.seek(toOffset: UInt64(logicalBlockAddress) * UInt64(logicalBlockLength))
            try imageFileHandle.write(contentsOf: Data(data))
            return good()
        } catch {
            return checkCondition(senseKey: 0x03, additionalSenseCode: 0x0c) // write error
        }
    }

    func inquiryData() -> [UInt8] {
        let peripheralType: UInt8 = deviceKind == .hardDisk ? 0x00 : 0x05
        let removableFlag: UInt8 = deviceKind == .hardDisk ? 0x00 : 0x80
        var data: [UInt8] = [peripheralType, removableFlag, 0x02, 0x02, 31, 0, 0, 0x10]
        let vendor = deviceKind == .hardDisk ? "SEAGATE " : "TOSHIBA "
        let product = deviceKind == .hardDisk ? "ST31200N        " : "CD-ROM XM-3401TA"
        data += Array(vendor.utf8) + Array(product.utf8) + Array("0001".utf8)
        return data
    }

    func modeSenseData(pageCode: UInt8, allocationLength: Int) -> [UInt8] {
        let blockCount = logicalBlockCount
        let blockDescriptor: [UInt8] = [
            deviceKind == .compactDiscReader ? 0x00 : 0x00,
            UInt8((blockCount >> 16) & 0xff), UInt8((blockCount >> 8) & 0xff), UInt8(blockCount & 0xff),
            0, UInt8((logicalBlockLength >> 16) & 0xff), UInt8((logicalBlockLength >> 8) & 0xff), UInt8(logicalBlockLength & 0xff),
        ]
        let headsPerCylinder: UInt32 = 16
        let sectorsPerTrack: UInt32 = 63
        let cylinderCount = max(1, blockCount / (headsPerCylinder * sectorsPerTrack))
        var pages: [UInt8: [UInt8]] = [
            0x01: [0x01, 0x0a, 0x80, 8, 0, 0, 0, 0, 8, 0, 0, 0],                               // error recovery
            0x02: [0x02, 0x0e] + [UInt8](repeating: 0, count: 14),                               // disconnect/reconnect
            0x03: [0x03, 0x16, 0, 1, 0, 0, 0, 0, 0, 1, 0, UInt8(sectorsPerTrack), 0x02, 0x00,     // format device
                   0, 1, 0, 0, 0, 0, 0x40, 0, 0, 0],
            0x04: [0x04, 0x16, UInt8((cylinderCount >> 16) & 0xff), UInt8((cylinderCount >> 8) & 0xff), UInt8(cylinderCount & 0xff),
                   UInt8(headsPerCylinder)] + [UInt8](repeating: 0, count: 14) + [0x15, 0x18, 0, 0], // rigid geometry
            0x08: [0x08, 0x0a, 0x04, 0, 0xff, 0xff, 0, 0, 0xff, 0xff, 0xff, 0xff],              // caching
        ]
        if deviceKind == .compactDiscReader { pages[0x0e] = [0x0e, 0x0e, 0x04, 0, 0, 0, 0, 0, 0x01, 0xff, 0x02, 0xff, 0, 0, 0, 0] }
        var pageBytes: [UInt8] = []
        if pageCode == 0x3f {
            for code in pages.keys.sorted() { pageBytes += pages[code]! }
        } else if let page = pages[pageCode] {
            pageBytes = page
        } else if pageCode != 0 {
            return []
        }
        let mediumType: UInt8 = 0
        let deviceSpecific: UInt8 = isReadOnly ? 0x80 : 0x00
        let totalLength = 3 + blockDescriptor.count + pageBytes.count
        let header: [UInt8] = [UInt8(totalLength), mediumType, deviceSpecific, UInt8(blockDescriptor.count)]
        return Array((header + blockDescriptor + pageBytes).prefix(allocationLength))
    }

    /// Executes one command. `dataFromInitiator` holds the DATA OUT bytes, if any.
    public func executeCommand(_ commandBlock: [UInt8], dataFromInitiator: [UInt8]) -> SCSICommandOutcome {
        lock.lock()
        let pathBefore = disc?.path
        let outcome = executeLockedCommand(commandBlock, dataFromInitiator: dataFromInitiator)
        let ejectedPath = disc == nil ? pathBefore : nil
        lock.unlock()
        if let ejectedPath { guestEjectedDiscHandler?(ejectedPath) }
        return outcome
    }

    /// What a drive answers before it looks at the command: a new disc is
    /// reported once, and commands that need a disc fail without one.
    private func removableMediumCondition(_ commandBlock: [UInt8]) -> SCSICommandOutcome? {
        guard deviceKind == .compactDiscReader, commandBlock[0] != 0x12, commandBlock[0] != 0x03 else { return nil }
        if mediumHasChanged {
            mediumHasChanged = false
            return checkCondition(senseKey: 0x06, additionalSenseCode: 0x28) // medium may have changed
        }
        switch commandBlock[0] {
        case 0x00, 0x01, 0x08, 0x0b, 0x25, 0x28, 0x2b, 0x2f, 0x42, 0x43, 0x45, 0x47, 0x48, 0x4b, 0xa5, 0xa8, 0xc0:
            return disc == nil ? checkCondition(senseKey: 0x02, additionalSenseCode: 0x3a) : nil // medium not present
        default: return nil
        }
    }

    private func startStopCompactDisc(_ flags: UInt8) -> SCSICommandOutcome {
        let loadsOrEjects = flags & 0x02 != 0, starts = flags & 0x01 != 0
        if starts { return disc == nil ? checkCondition(senseKey: 0x02, additionalSenseCode: 0x3a) : good() }
        if !loadsOrEjects { player.stop() }
        if loadsOrEjects, disc != nil {
            if preventsRemoval { return checkCondition(senseKey: 0x05, additionalSenseCode: 0x53) } // removal prevented
            removeDisc()
        }
        return good()
    }

    private func executeLockedCommand(_ commandBlock: [UInt8], dataFromInitiator: [UInt8]) -> SCSICommandOutcome {
        if let condition = removableMediumCondition(commandBlock) { return condition }
        if let disc, let outcome = executeAudioCommand(disc, commandBlock) { return outcome }
        let operationCode = commandBlock[0]
        func bigEndian32(_ index: Int) -> UInt32 {
            UInt32(commandBlock[index]) << 24 | UInt32(commandBlock[index + 1]) << 16 | UInt32(commandBlock[index + 2]) << 8 | UInt32(commandBlock[index + 3])
        }
        switch operationCode {
        case 0x00: return good() // TEST UNIT READY
        case 0x03: // REQUEST SENSE
            var sense = [UInt8](repeating: 0, count: 18)
            sense[0] = 0x70
            sense[2] = senseKey
            sense[7] = 10
            sense[12] = additionalSenseCode
            let allocation = commandBlock[4] == 0 ? 4 : Int(commandBlock[4])
            senseKey = 0; additionalSenseCode = 0
            return SCSICommandOutcome(statusByte: 0, dataForInitiator: Array(sense.prefix(allocation)))
        case 0x1b where deviceKind == .compactDiscReader: return startStopCompactDisc(commandBlock[4])
        // Toshiba's own commands, as IRIX 5.3's mediad sends them: eject, and
        // "act like a CD-ROM" (not a disk), which this drive always does.
        case 0xc4 where deviceKind == .compactDiscReader: return startStopCompactDisc(0x02)
        case 0xc9 where deviceKind == .compactDiscReader: return good()
        case 0x1e where deviceKind == .compactDiscReader: // PREVENT ALLOW MEDIUM REMOVAL
            preventsRemoval = commandBlock[4] & 0x01 != 0
            return good()
        case 0x01 where deviceKind == .compactDiscReader, 0x0b where deviceKind == .compactDiscReader,
             0x2b where deviceKind == .compactDiscReader: // REZERO, SEEK(6/10)
            let address = operationCode == 0x01 ? 0 : operationCode == 0x2b ? bigEndian32(2) : bigEndian32(0) & 0x1f_ffff
            player.stop(at: min(Int(address) / blocksPerSector, max(0, (disc?.leadOut ?? 0) - 1)))
            return good()
        case 0x04, 0x1b, 0x1e, 0x2f, 0x35, 0x01, 0x0b, 0x2b, 0x1d, 0x16, 0x17:
            return good() // FORMAT, START STOP, PREVENT ALLOW, VERIFY, SYNC CACHE, REZERO, SEEK(6/10), SEND DIAG, RESERVE, RELEASE
        case 0x12: // INQUIRY
            if (commandBlock[1] & 0x01) != 0 { return checkCondition(senseKey: 0x05, additionalSenseCode: 0x24) }
            return good(inquiryData(), allocationLength: Int(commandBlock[4]))
        case 0x08: // READ(6)
            let address = (UInt32(commandBlock[1] & 0x1f) << 16) | UInt32(commandBlock[2]) << 8 | UInt32(commandBlock[3])
            return readBlocks(logicalBlockAddress: address, blockCount: commandBlock[4] == 0 ? 256 : Int(commandBlock[4]))
        case 0x28: // READ(10)
            return readBlocks(logicalBlockAddress: bigEndian32(2), blockCount: Int(commandBlock[7]) << 8 | Int(commandBlock[8]))
        case 0xa8: // READ(12)
            return readBlocks(logicalBlockAddress: bigEndian32(2), blockCount: Int(bigEndian32(6)))
        case 0x0a: // WRITE(6)
            let address = (UInt32(commandBlock[1] & 0x1f) << 16) | UInt32(commandBlock[2]) << 8 | UInt32(commandBlock[3])
            return writeBlocks(logicalBlockAddress: address, data: dataFromInitiator)
        case 0x2a, 0x2e: // WRITE(10), WRITE AND VERIFY
            return writeBlocks(logicalBlockAddress: bigEndian32(2), data: dataFromInitiator)
        case 0x25: // READ CAPACITY
            let lastBlock = logicalBlockCount &- 1
            return good([UInt8(lastBlock >> 24), UInt8((lastBlock >> 16) & 0xff), UInt8((lastBlock >> 8) & 0xff), UInt8(lastBlock & 0xff),
                         UInt8(logicalBlockLength >> 24), UInt8((logicalBlockLength >> 16) & 0xff), UInt8((logicalBlockLength >> 8) & 0xff), UInt8(logicalBlockLength & 0xff)])
        case 0x1a: // MODE SENSE(6)
            let data = modeSenseData(pageCode: commandBlock[2] & 0x3f, allocationLength: Int(commandBlock[4]))
            if data.isEmpty { return checkCondition(senseKey: 0x05, additionalSenseCode: 0x24) }
            return good(data)
        case 0x15: // MODE SELECT(6): accept a block-length change in the block descriptor
            if dataFromInitiator.count >= 12 && dataFromInitiator[3] >= 8 {
                let requestedLength = UInt32(dataFromInitiator[9]) << 16 | UInt32(dataFromInitiator[10]) << 8 | UInt32(dataFromInitiator[11])
                if requestedLength == 512 || requestedLength == 2048
                    || (deviceKind == .compactDiscReader && (requestedLength == 2352 || requestedLength == 2368)) {
                    logicalBlockLength = requestedLength
                }
            }
            return good()
        case 0x43 where disc != nil: return tableOfContents(disc!, commandBlock)
        case 0x3c: // READ BUFFER
            return good([0, 0, 0, 0], allocationLength: Int(commandBlock[8]))
        case 0x3b: return good() // WRITE BUFFER
        default:
            return checkCondition(senseKey: 0x05, additionalSenseCode: 0x20) // invalid command operation code
        }
    }
}

// MARK: Saved states

extension SCSIStorageDevice {
    public func transferState(_ state: MachineState) {
        lock.lock(); defer { lock.unlock() }
        state("logicalBlockLength", &logicalBlockLength)
        state("senseKey", &senseKey)
        state("additionalSenseCode", &additionalSenseCode)
        state("mediumHasChanged", &mediumHasChanged)
        state("preventsRemoval", &preventsRemoval)
        state("player", &player)
        var path = disc?.path
        state("disc", &path)
        guard state.isLoading, path != disc?.path else { return }
        disc = path.flatMap { try? CompactDisc(path: $0) }
        if let path, disc == nil {
            state.notes.append("the disc \(path) could not be read; the CD-ROM drive is empty")
            (mediumHasChanged, preventsRemoval, player) = (false, false, CompactDiscPlayer())
        }
    }
}
