// SavedMachine.swift — a machine put away in a folder, to go on later where
// it was: the processor, memory and every device in the file `state`, and a
// copy of each hard disk beside it. On an APFS volume the copies take no time
// and only the room of what changes afterwards.

import CryptoKit
import Foundation

public struct SavedMachineError: LocalizedError, CustomStringConvertible {
    public let description: String
    public var errorDescription: String? { description }
    init(description: String) { self.description = description }
    public init(_ description: String) { self.description = description }
}

public final class SavedMachine {
    /// How the host was connected to the machine; a hint for the next start.
    public struct HostConnections: Codable {
        public var hasNetwork = true, sharedFolder: String?, sharesReadOnly = false
        /// Pairs of a port of the Mac and one of the guest.
        public var forwards = [[UInt16]]()
        public init() {}
    }

    /// A file as it was: its length and the time it was last written, in nanoseconds.
    struct FileMark: Codable, Equatable {
        var size: Int64, modificationTime: Int64
        init?(path: String) {
            var status = stat()
            guard stat(path, &status) == 0 else { return nil }
            size = Int64(status.st_size)
            modificationTime = Int64(status.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(status.st_mtimespec.tv_nsec)
        }
    }
    struct Drive: Codable, Equatable {
        var identifier: Int, isCompactDisc: Bool, path: String?, mark: FileMark?, copyName: String?
        /// Missing in machines saved before there were tape drives.
        var isTape: Bool?
        /// Its disc or tape is part of the state, not of the hardware.
        var isRemovable: Bool { isCompactDisc || isTape == true }
        var kind: SCSIStorageDevice.DeviceKind { isCompactDisc ? .compactDiscReader : isTape == true ? .tapeDrive : .hardDisk }
    }
    struct Hardware: Codable {
        var megabytes: UInt32, hasEntryGraphics: Bool, usesXS24: Bool, hasDepthPlanes: Bool
        var bootPROMPath: String?, bootPROMDigest: Data, kernelPath: String?, nonvolatileMemoryPath: String?
        var drives: [Drive]
    }

    static let stateFileName = "state"
    public static let folderExtension = "xiristate"
    private static let signature = Data("XIRI state 1\n".utf8)

    public let folder: String
    let hardware: Hardware
    public let host: HostConnections
    public let date: Date
    private let entries: [String: Data]

    // MARK: Reading

    public init(folder: String) throws {
        let given = Self.absolute(folder)
        let folder = FileManager.default.fileExists(atPath: given) ? given : Self.folder(named: folder)
        self.folder = folder
        guard let file = FileManager.default.contents(atPath: folder + "/" + Self.stateFileName) else {
            throw SavedMachineError(description: "\(folder) is not a saved machine")
        }
        let start = Self.signature.count + SHA256.byteCount
        guard file.starts(with: Self.signature), file.count > start else {
            throw SavedMachineError(description: "\(folder) was not saved by this version of XIRI")
        }
        let content = file[start...]
        guard Data(SHA256.hash(data: content)) == file[Self.signature.count..<start],
              let data = try? (Data(content) as NSData).decompressed(using: .lz4) as Data,
              var entries = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Data] else {
            throw SavedMachineError(description: "\(folder) is damaged")
        }
        let decoder = PropertyListDecoder()
        guard let hardware = entries.removeValue(forKey: "hardware").flatMap({ try? decoder.decode(Hardware.self, from: $0) }),
              let host = entries.removeValue(forKey: "host").flatMap({ try? decoder.decode(HostConnections.self, from: $0) }),
              let date = entries.removeValue(forKey: "date").flatMap({ try? decoder.decode([Date].self, from: $0) })?.first else {
            throw SavedMachineError(description: "\(folder) was not saved by this version of XIRI")
        }
        (self.hardware, self.host, self.date, self.entries) = (hardware, host, date, entries)
    }

    /// The machine to build before `restore` fills it. A hard disk that is no
    /// longer in its place comes back from its copy.
    public func makeConfiguration() throws -> IndigoMachine.Configuration {
        var configuration = IndigoMachine.Configuration()
        configuration.mainMemorySizeInMegabytes = hardware.megabytes
        configuration.hasEntryGraphics = hardware.hasEntryGraphics
        configuration.usesExperimentalXS24 = hardware.usesXS24
        configuration.hasDepthPlanes = hardware.hasDepthPlanes
        configuration.bootPROMImagePath = hardware.bootPROMPath
        configuration.kernelImagePath = hardware.kernelPath
        configuration.nonvolatileMemoryImagePath = hardware.nonvolatileMemoryPath
        for path in [hardware.bootPROMPath, hardware.kernelPath].compactMap({ $0 }) where !FileManager.default.isReadableFile(atPath: path) {
            throw SavedMachineError(description: "the machine needs \(path), which is not there")
        }
        for drive in hardware.drives {
            if let path = drive.path, !drive.isRemovable, !FileManager.default.fileExists(atPath: path) {
                guard let copy = drive.copyName else { throw SavedMachineError(description: "the machine needs \(path), which is not there") }
                try FileManager.default.copyItem(atPath: folder + "/" + copy, toPath: path)
            }
            configuration.scsiDevices.append((drive.identifier, drive.isRemovable ? nil : drive.path, drive.kind))
        }
        return configuration
    }

    // MARK: Going back

    /// Puts the saved state into a machine of the same build, running or new.
    /// Without success the machine stays as it was. Returns what the person at
    /// the Mac should know.
    public func restore(into machine: IndigoMachine) throws -> [String] {
        let present = machine.describeHardware()
        guard present.bootPROMDigest == hardware.bootPROMDigest else {
            throw SavedMachineError(description: "the boot PROM is not the one the machine was saved with")
        }
        guard present.megabytes == hardware.megabytes, present.hasEntryGraphics == hardware.hasEntryGraphics, present.usesXS24 == hardware.usesXS24,
              present.hasDepthPlanes == hardware.hasDepthPlanes,
              present.drives.map(\.identifier) == hardware.drives.map(\.identifier), present.drives.map(\.kind) == hardware.drives.map(\.kind),
              zip(present.drives, hardware.drives).allSatisfy({ $0.isRemovable || $0.path == $1.path }) else {
            throw SavedMachineError(description: "the saved machine is built differently; start it with --resume")
        }
        let before = MachineState()
        machine.transferState(before)
        do {
            let state = MachineState(loading: entries)
            machine.transferState(state)
            if let key = state.unusedKeys(exceptIn: IndigoMachine.networkStateGroup).first { state.fail("\(key) is not known") }
            if let problem = state.problem {
                throw SavedMachineError(description: "\(folder) was not saved by this version of XIRI (\(problem))")
            }
            let notes = try state.notes + restoreDisks(of: machine)
            machine.saveNonvolatileMemory()
            return notes
        } catch {
            machine.transferState(MachineState(loading: before.entries))
            throw error
        }
    }

    /// Disks written since get their old content back. The present ones are
    /// kept under another name: they may hold somebody's work.
    private func restoreDisks(of machine: IndigoMachine) throws -> [String] {
        let files = FileManager.default
        var changed = [(drive: SCSIStorageDevice, path: String, fresh: String)]()
        for saved in hardware.drives {
            guard !saved.isRemovable, let path = saved.path, let drive = machine.scsiController.targets[saved.identifier] as? SCSIStorageDevice else { continue }
            if FileMark(path: path) == saved.mark, drive.hasImageToItself { continue }
            guard let copy = saved.copyName else { throw SavedMachineError(description: "\(path) has changed since the machine was saved") }
            let fresh = path + ".restoring"
            try? files.removeItem(atPath: fresh)
            try files.copyItem(atPath: folder + "/" + copy, toPath: fresh)
            changed.append((drive, path, fresh))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        var notes = [String]()
        for (drive, path, fresh) in changed {
            var kept = path + ".before-" + formatter.string(from: Date()), number = 1
            while files.fileExists(atPath: kept) { number += 1; kept = path + ".before-" + formatter.string(from: Date()) + "-\(number)" }
            try files.moveItem(atPath: path, toPath: kept)
            do { try files.moveItem(atPath: fresh, toPath: path) } catch { try? files.moveItem(atPath: kept, toPath: path); throw error }
            try drive.openHardDiskImage(path)
            notes.append("\(path) has its content from then; the newer one is now \(kept)")
        }
        return notes
    }

    // MARK: Saving

    static func absolute(_ path: String) -> String { URL(fileURLWithPath: path).standardizedFileURL.path }

    /// The folder a machine is saved in under a name.
    public static func folder(named name: String) -> String {
        URL(fileURLWithPath: name).pathExtension == folderExtension ? absolute(name) : absolute(name) + "." + folderExtension
    }

    /// Call between two runs of the machine, on the thread that runs it. An
    /// earlier saved machine in the folder is replaced once this one is complete.
    /// `addToFolder` can put more files into it, such as a picture.
    public static func save(_ machine: IndigoMachine, host: HostConnections, to folder: String, addToFolder: (String) -> Void = { _ in }) throws {
        let files = FileManager.default, folder = absolute(folder)
        if files.fileExists(atPath: folder), !files.fileExists(atPath: folder + "/" + stateFileName) {
            throw SavedMachineError(description: "\(folder) is there already and is not a saved machine")
        }
        let unfinished = folder + ".unfinished"
        try? files.removeItem(atPath: unfinished)
        try files.createDirectory(atPath: unfinished, withIntermediateDirectories: true)
        do {
            var hardware = machine.describeHardware()
            for index in hardware.drives.indices where !hardware.drives[index].isRemovable {
                guard let path = hardware.drives[index].path, files.isWritableFile(atPath: path) else { continue }
                let name = "disk-\(hardware.drives[index].identifier).img"
                try files.copyItem(atPath: path, toPath: unfinished + "/" + name)
                hardware.drives[index].copyName = name
            }
            let state = MachineState()
            machine.transferState(state)
            if let problem = state.problem { throw SavedMachineError(description: "the machine could not be saved: \(problem)") }
            var entries = state.entries
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            entries["hardware"] = try encoder.encode(hardware)
            entries["host"] = try encoder.encode(host)
            entries["date"] = try encoder.encode([Date()])
            let list = try PropertyListSerialization.data(fromPropertyList: entries, format: .binary, options: 0)
            let content = try (list as NSData).compressed(using: .lz4) as Data
            try (signature + Data(SHA256.hash(data: content)) + content).write(to: URL(fileURLWithPath: unfinished + "/" + stateFileName))
            addToFolder(unfinished)
            if files.fileExists(atPath: folder) {
                let old = folder + ".old"
                try? files.removeItem(atPath: old)
                try files.moveItem(atPath: folder, toPath: old)
                do { try files.moveItem(atPath: unfinished, toPath: folder) } catch { try? files.moveItem(atPath: old, toPath: folder); throw error }
                try? files.removeItem(atPath: old)
            } else {
                try files.moveItem(atPath: unfinished, toPath: folder)
            }
        } catch {
            try? files.removeItem(atPath: unfinished)
            throw error
        }
    }
}

extension IndigoMachine {
    static let networkStateGroup = "network"

    func describeHardware() -> SavedMachine.Hardware {
        let prom = Data(bytes: physicalAddressSpace.bootPROMBytes, count: Int(physicalAddressSpace.bootPROMSizeInBytes))
        return SavedMachine.Hardware(
            megabytes: configuration.mainMemorySizeInMegabytes, hasEntryGraphics: configuration.hasEntryGraphics,
            usesXS24: configuration.usesExperimentalXS24, hasDepthPlanes: configuration.hasDepthPlanes,
            bootPROMPath: configuration.bootPROMImagePath.map(SavedMachine.absolute), bootPROMDigest: Data(SHA256.hash(data: prom)),
            kernelPath: configuration.kernelImagePath.map(SavedMachine.absolute),
            nonvolatileMemoryPath: configuration.nonvolatileMemoryImagePath.map(SavedMachine.absolute),
            drives: configuration.scsiDevices.sorted { $0.identifier < $1.identifier }.map { device in
                let path = device.kind != .hardDisk ? nil : device.imagePath.map(SavedMachine.absolute)
                return .init(identifier: device.identifier, isCompactDisc: device.kind == .compactDiscReader, path: path, mark: path.flatMap { .init(path: $0) }, copyName: nil,
                             isTape: device.kind == .tapeDrive)
            })
    }

    func saveNonvolatileMemory() {
        let eeprom = peripheralController.serialEEPROM
        eeprom.contentsChangedHandler?(eeprom.storedWords)
    }

    /// Saves or loads everything but the contents of the hard disks.
    func transferState(_ state: MachineState) {
        state.group("processor") { processor.transferState(state) }
        state.group("memory") { physicalAddressSpace.transferState(state) }
        state.group("memoryController") { memoryController.transferState(state) }
        state.group("interruptController") { interruptController.transferState(state) }
        state.group("peripheralController") { peripheralController.transferState(state) }
        state.group("serialEEPROM") { peripheralController.serialEEPROM.transferState(state) }
        state.group("keyboardMouse") { keyboardMouseSerialController.transferState(state) }
        state.group("serialPorts") { serialPortsController.transferState(state) }
        state.group("realTimeClock") { realTimeClock.transferState(state) }
        state.group("keyboard") { keyboard.transferState(state) }
        state.group("firmware") { firmware.transferState(state) }
        state.group("ethernet") { ethernetController.transferState(state) }
        // Machines saved before there was a port have none.
        if !state.isLoading || state.contains(group: "parallelPort") {
            state.group("parallelPort") { parallelPort.transferState(state) }
            state.group("printer") { (parallelPort.printer ?? IndigoPrinter()).transferState(state) }
        } else { parallelPort.powerOnReset() }
        state.group("audio") { audioSystem.transferState(state) }
        state.group("scsi") { scsiController.transferState(state) }
        for (identifier, target) in scsiController.targets.sorted(by: { $0.key < $1.key }) {
            state.group("scsi\(identifier)") { target.transferState(state) }
        }
        if let expressGraphics {
            state.group("expressGraphics") { expressGraphics.transferState(state) }
        } else if configuration.hasEntryGraphics {
            state.group("entryGraphics") { entryGraphics.transferState(state) }
        }
        if let link = ethernetController.link, !state.isLoading || state.contains(group: Self.networkStateGroup) {
            state.group(Self.networkStateGroup) { link.transferState(state) }
        }
    }
}
