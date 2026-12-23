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

import Foundation

public struct SCSICommandOutcome {
    public var statusByte: UInt8
    public var dataForInitiator: [UInt8]
    public static let goodStatus: UInt8 = 0x00
    public static let checkConditionStatus: UInt8 = 0x02
}

public final class SCSIStorageDevice {
    public enum DeviceKind { case hardDisk, compactDiscReader }
    public enum DiscChangeError: Error { case discIsLocked }

    public let deviceKind: DeviceKind
    /// The image in the drive; nil for a CD-ROM drive without a disc.
    private var loadedImagePath: String?
    var imageFileHandle: FileHandle?
    public private(set) var imageSizeInBytes: UInt64 = 0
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

    /// An `imagePath` of nil is a CD-ROM drive without a disc.
    public init(imagePath: String?, deviceKind: DeviceKind) throws {
        self.deviceKind = deviceKind
        let writable = deviceKind == .hardDisk && imagePath.map(FileManager.default.isWritableFile(atPath:)) == true
        isReadOnly = !writable
        guard let imagePath else { return }
        let url = URL(fileURLWithPath: imagePath)
        let handle = writable ? try FileHandle(forUpdating: url) : try FileHandle(forReadingFrom: url)
        imageSizeInBytes = try handle.seekToEnd()
        imageFileHandle = handle
        loadedImagePath = imagePath
    }

    // MARK: Changing discs from the host

    public var imagePath: String? { lock.withLock { loadedImagePath } }

    /// The guest has locked the drive's door, as IRIX does while the disc is mounted.
    public var isDiscLocked: Bool { lock.withLock { preventsRemoval && imageFileHandle != nil } }

    /// Puts a disc in, taking out the one that is there. If the image cannot be
    /// read, or the disc is locked and `force` is false, nothing changes.
    public func insertDisc(imagePath: String, force: Bool = false) throws {
        precondition(deviceKind == .compactDiscReader)
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: imagePath))
        let size = try handle.seekToEnd()
        try lock.withLock {
            if preventsRemoval, imageFileHandle != nil, !force { throw DiscChangeError.discIsLocked }
            removeDisc()
            imageFileHandle = handle
            imageSizeInBytes = size
            loadedImagePath = imagePath
            mediumHasChanged = true
        }
    }

    public func ejectDisc(force: Bool = false) throws {
        precondition(deviceKind == .compactDiscReader)
        try lock.withLock {
            if preventsRemoval, imageFileHandle != nil, !force { throw DiscChangeError.discIsLocked }
            removeDisc()
        }
    }

    private func removeDisc() {
        try? imageFileHandle?.close()
        imageFileHandle = nil
        imageSizeInBytes = 0
        loadedImagePath = nil
        mediumHasChanged = false
        preventsRemoval = false
    }

    /// A reset of the SCSI bus unlocks the door.
    func busWasReset() { lock.withLock { preventsRemoval = false } }

    public var logicalBlockCount: UInt32 { UInt32(truncatingIfNeeded: imageSizeInBytes / UInt64(logicalBlockLength)) }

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
        let pathBefore = loadedImagePath
        let outcome = executeLockedCommand(commandBlock, dataFromInitiator: dataFromInitiator)
        let ejectedPath = loadedImagePath == nil ? pathBefore : nil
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
        case 0x00, 0x01, 0x08, 0x0b, 0x25, 0x28, 0x2b, 0x2f, 0x43:
            return imageFileHandle == nil ? checkCondition(senseKey: 0x02, additionalSenseCode: 0x3a) : nil // medium not present
        default: return nil
        }
    }

    private func startStopCompactDisc(_ flags: UInt8) -> SCSICommandOutcome {
        let loadsOrEjects = flags & 0x02 != 0, starts = flags & 0x01 != 0
        if starts { return imageFileHandle == nil ? checkCondition(senseKey: 0x02, additionalSenseCode: 0x3a) : good() }
        if loadsOrEjects, imageFileHandle != nil {
            if preventsRemoval { return checkCondition(senseKey: 0x05, additionalSenseCode: 0x53) } // removal prevented
            removeDisc()
        }
        return good()
    }

    private func executeLockedCommand(_ commandBlock: [UInt8], dataFromInitiator: [UInt8]) -> SCSICommandOutcome {
        if let condition = removableMediumCondition(commandBlock) { return condition }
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
                if requestedLength == 512 || requestedLength == 2048 || (deviceKind == .hardDisk && requestedLength == 512) {
                    logicalBlockLength = requestedLength
                }
            }
            return good()
        case 0x43 where deviceKind == .compactDiscReader: // READ TOC: one data track
            let lastAddress = logicalBlockCount
            let toc: [UInt8] = [0, 18, 1, 1,
                                0, 0x14, 1, 0, 0, 0, 0, 0,
                                0, 0x14, 0xaa, 0, UInt8(lastAddress >> 24), UInt8((lastAddress >> 16) & 0xff), UInt8((lastAddress >> 8) & 0xff), UInt8(lastAddress & 0xff)]
            return good(toc, allocationLength: Int(commandBlock[7]) << 8 | Int(commandBlock[8]))
        case 0x3c: // READ BUFFER
            return good([0, 0, 0, 0], allocationLength: Int(commandBlock[8]))
        case 0x3b: return good() // WRITE BUFFER
        default:
            return checkCondition(senseKey: 0x05, additionalSenseCode: 0x20) // invalid command operation code
        }
    }
}
