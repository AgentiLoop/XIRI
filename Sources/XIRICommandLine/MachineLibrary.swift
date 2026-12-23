// MachineLibrary.swift — the machines of the app: a folder for each, with its
// settings, its PROM settings (NVRAM) and what XIRI makes for it: a new hard
// disk, a picture of the screen and the saved state it goes on from.

import Foundation
import XIRI

struct MachineSettings: Codable, Equatable {
    enum GraphicsBoard: String, Codable, CaseIterable { case entry, xs24, xs24z, none }
    enum Drive: String, Codable, CaseIterable { case none, empty, disc }

    var name = "Indigo"
    var promPath = "", diskPath = ""
    var discDrive = Drive.empty, discPath = ""
    var hasTapeDrive = false, tapePath = ""
    var graphicsBoard = GraphicsBoard.entry
    /// The library, not a person, has set the PROM's console to the serial port.
    var movedConsole = false
    var megabytes = 64
    var hasNetwork = true, playsSound = true, usesMicrophone = false, sharesClipboard = true
    /// Empty: none.
    var sharedFolder = "", printFolder = PrintOutput.standardFolder

    init() {}

    /// A setting that a machine made by another version lacks has its usual value.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func read<Value: Decodable>(_ key: CodingKeys, _ value: inout Value) { value = (try? values.decode(Value.self, forKey: key)) ?? value }
        read(.name, &name); read(.promPath, &promPath); read(.diskPath, &diskPath); read(.discDrive, &discDrive); read(.discPath, &discPath)
        read(.hasTapeDrive, &hasTapeDrive); read(.tapePath, &tapePath)
        read(.movedConsole, &movedConsole); read(.graphicsBoard, &graphicsBoard); read(.megabytes, &megabytes); read(.hasNetwork, &hasNetwork); read(.playsSound, &playsSound)
        read(.usesMicrophone, &usesMicrophone); read(.sharesClipboard, &sharesClipboard); read(.sharedFolder, &sharedFolder); read(.printFolder, &printFolder)
    }

    static let memorySizes = [16, 32, 64, 128, 256]

    /// What keeps the machine from starting, for a person to read.
    func problem(goesOn: Bool) -> String? {
        let files = FileManager.default
        func isFile(_ path: String) -> Bool {
            var isFolder: ObjCBool = false
            return files.fileExists(atPath: path, isDirectory: &isFolder) && !isFolder.boolValue
        }
        if !goesOn {
            if promPath.isEmpty { return "Choose the Indigo’s boot PROM." }
            guard isFile(promPath) else { return "The boot PROM is no longer at \(promPath)." }
            let size = (try? files.attributesOfItem(atPath: promPath)[.size] as? Int) ?? 0
            if size != 512 << 10 { return "This boot PROM has \(size) bytes. That of an Indigo R4000 (IP20) has 524,288." }
            if !diskPath.isEmpty, !isFile(diskPath) { return "The hard disk is no longer at \(diskPath)." }
            if !diskPath.isEmpty, !files.isWritableFile(atPath: diskPath) { return "IRIX has to write to its hard disk, and \(diskPath) is locked." }
            if hasTapeDrive, !tapePath.isEmpty, !isFile(tapePath) { return "The tape is no longer at \(tapePath)." }
            if discDrive == .disc, !files.fileExists(atPath: discPath) { return discPath.isEmpty ? "Choose the disc, or leave the drive empty." : "The disc is no longer at \(discPath)." }
        }
        if hasNetwork, !sharedFolder.isEmpty, !files.fileExists(atPath: sharedFolder) { return "The shared folder is no longer at \(sharedFolder)." }
        return nil
    }

    /// The machine in the words of the command line.
    func arguments(nonvolatileMemoryPath: String, savedState: String?) -> [String] {
        var list = ["--window"]
        if let savedState {
            list += ["--resume", savedState]
        } else {
            list += ["--prom", promPath, "--nvram", nonvolatileMemoryPath, "--memory", String(megabytes)]
            if !diskPath.isEmpty { list += ["--disk", diskPath] }
            switch discDrive {
            case .none: break
            case .empty: list += ["--cdrom", "empty"]
            case .disc: list += ["--cdrom", discPath]
            }
            if hasTapeDrive { list += ["--tape", tapePath.isEmpty ? "empty" : tapePath] }
            switch graphicsBoard {
            case .entry: break
            case .xs24: list.append("--xs24")
            case .xs24z: list.append("--xs24z")
            case .none: list.append("--no-graphics")
            }
        }
        if !hasNetwork { list.append("--no-network") } else if !sharedFolder.isEmpty { list += ["--share", sharedFolder] }
        if !playsSound { list.append("--no-sound") }
        if usesMicrophone { list += ["--audio-input", "microphone"] }
        if !sharesClipboard { list.append("--no-clipboard") }
        return list + ["--printer", printFolder.isEmpty ? "none" : printFolder]
    }
}

struct LibraryMachine: Identifiable, Equatable {
    /// The folder. The name can change, the folder stays: saved states name files in it.
    let folder: URL
    var settings: MachineSettings

    var id: String { folder.path }
    private func path(_ name: String) -> String { folder.appendingPathComponent(name).path }
    var nonvolatileMemoryPath: String { path("nvram.bin") }
    var newDiskPath: String { path("disk.img") }
    var picturePath: String { path("screen.png") }
    var savedStatePath: String { path("Saved." + SavedMachine.folderExtension) }
    var hasSavedState: Bool { FileManager.default.fileExists(atPath: savedStatePath) }

    /// Without a board the PROM starts IRIX by itself only if its console is
    /// on the serial port; with one, the console belongs on the screen again.
    mutating func adaptConsole() throws {
        let hasBoard = settings.graphicsBoard != .none
        guard !hasBoard || settings.movedConsole else { return }
        let memory = [UInt8](FileManager.default.contents(atPath: nonvolatileMemoryPath) ?? Data()), isSerial = BootPROMSettings.usesSerialConsole(memory)
        var changed: [UInt8]?
        if !hasBoard, isSerial != true { changed = isSerial == nil ? BootPROMSettings.withSerialConsole : BootPROMSettings.settingConsole(toSerialPort: true, in: memory) }
        if hasBoard, isSerial == true { changed = BootPROMSettings.settingConsole(toSerialPort: false, in: memory) }
        if let changed {
            try Data(changed).write(to: URL(fileURLWithPath: nonvolatileMemoryPath), options: .atomic)
            settings.movedConsole = !hasBoard
        } else if hasBoard { settings.movedConsole = false }
        try save()
    }

    func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(settings).write(to: folder.appendingPathComponent(MachineLibrary.settingsName), options: .atomic)
    }
}

struct MachineLibrary {
    static let settingsName = "machine.json"
    /// XIRI_LIBRARY names another folder, for trying things out.
    static let standard = MachineLibrary(folder: ProcessInfo.processInfo.environment["XIRI_LIBRARY"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("XIRI/Machines"))

    let folder: URL

    func machines() -> [LibraryMachine] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(Self.settingsName)),
                  let settings = try? JSONDecoder().decode(MachineSettings.self, from: data) else { return nil }
            return LibraryMachine(folder: folder.standardizedFileURL, settings: settings)
        }.sorted {
            let order = $0.settings.name.localizedStandardCompare($1.settings.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    func addMachine(_ settings: MachineSettings) throws -> LibraryMachine {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        let base = "Machine " + formatter.string(from: Date())
        var place = folder.appendingPathComponent(base), number = 1
        while FileManager.default.fileExists(atPath: place.path) { number += 1; place = folder.appendingPathComponent("\(base) \(number)") }
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false)
        let machine = LibraryMachine(folder: place.standardizedFileURL, settings: settings)
        try machine.save()
        return machine
    }
}
