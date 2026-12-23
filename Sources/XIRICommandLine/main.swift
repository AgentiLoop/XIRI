// main.swift — xiri command line: runs an emulated SGI Indigo (IP20) with
// serial port 1 connected to this terminal.

import AppKit
import XIRI

let usageText = """
usage: xiri [options]
  --kernel <file>        load an ELF or ECOFF kernel and start it with the built-in ARCS firmware
  --prom <file>          boot a real IP20 boot PROM image instead
  --nvram <file>         256-byte NVRAM image (created/updated when the PROM saves settings)
  --disk <file>          SCSI hard disk image at ID 1 (use --scsi for other IDs)
  --cdrom <file>|empty   SCSI CD-ROM drive at ID 4 with this image in it, or without a disc. A folder of songs
                         becomes an audio CD; a .cue file and its files work too. Discs can be
                         changed while the machine runs: from the CD-ROM menu, by dropping an image on
                         the window, or with the control commands insert and eject
  --tape <file>|empty    SCSI tape drive (DAT) at ID 2 with this tape in it, or without one. A file that is not there
                         becomes a new tape. Tapes are SIMH .tap files; any other file, such as one made by
                         tar, is a tape that can only be read. In IRIX, once: cd /dev; ./MAKEDEV tape
  --scsi <id>:<file>[:cdrom]  attach a SCSI disk (or CD-ROM) image at any ID; <id>:empty:cdrom for an empty drive
  --trace-scsi           log SCSI controller commands
  --memory <MB>          main memory size in megabytes (default 64)
  --arg <text>           extra argument passed to the kernel (repeatable)
  --env NAME=VALUE       set a firmware environment variable (repeatable)
  --resume <folder>      go on with a machine saved from the Machine menu or with the control command save. It
                         brings its own hardware, disks and network setup; add --window, sound options and so on.
                         A disk written since then gets its old content back; the newer one is kept beside it
  --instructions <n>     stop after n instructions (default: run until halted)
  --input <text>         type this text into the console (\\n for return) instead of the terminal
  --when <trigger>=<text>  type <text> once the console has printed <trigger> (repeatable, in order)
  --keyboard-at <n>=<text>  type <text> on the SGI keyboard after n million instructions (repeatable)
  --dump-memory <phys>:<bytes>:<file>  save physical memory when the run stops (hex address)
  --stop-on-exception <code>  stop at the first exception with this cause code taken outside the PROM (e.g. 2 = TLB load miss), printing the last instructions
  --dump-state          print CPU, interrupt, and timer state when the run stops
  --screenshot <file.png>  save the graphics screen when the run stops
  --screenshot-at <n>=<file.png>  save the screen after n million instructions (repeatable)
  --mouse-at <n>=<dx>,<dy>[,<buttons>]  move the mouse (x right, y up) after n million instructions; buttons is any of l, m, r held down (repeatable)
  --control <file>       follow <file> for commands while running, one per line:
                         mouse <dx> <dy> [lmr] | wait <millions> | type <text> | serial <text> |
                         shot <file.png> | trace on|off | faults on|off | commands | quit |
                         gr2log <file>|off (XS24: log command FIFO and HQ2 register accesses) |
                         record <file.wav>|off (sound output),
                         listen <sound file>|microphone|microphone:<name>|cdrom|off
                         (sound input),
                         digital-in <sound file>|loopback|off,
                         digital-out <file.wav>|off,
                         paste <file> (type its text on the SGI keyboard),
                         offer <file> (its text is what IRIX's programs paste next),
                         copy <file> (save the text marked in IRIX there); the last two need the network,
                         save <folder> (the machine as it is now, for --resume), restore <folder>,
                         printer <folder>|mac|mac:<queue>|none,
                         insert <image or folder> (put a disc in the CD-ROM drive), eject,
                         tape <file> (put a tape in the tape drive), tape-eject,
                         eject force (even if the guest has locked the drive),
                         audio (print the state of the audio system)
  --video                use the graphics screen as console (ConsoleOut=video(), ConsoleIn=keyboard())
  --window               show the graphics screen in a window (keys go to the SGI keyboard);
                         the machine then runs no faster than a real 100 MHz Indigo
  --full-speed           with --window, run as fast as the host allows
  --no-sound             with --window, do not play the guest's sound on the Mac
  --audio-input <sound file>|microphone|microphone:<name>|cdrom  what the guest's
                         microphone and line jacks hear: the file, repeated, or
                         the Mac's default input or the one with that name, or
                         the CD-ROM drive while it plays an audio CD
  --digital-input <sound file>|loopback  what is connected to the guest's digital
                         audio input: the file, repeated, or its own output
  --digital-output <file.wav>  save the digital audio output bit for bit, 24-bit
                         stereo; a change of rate starts <file>-2.wav and so on
  --record-audio <file.wav>  save everything the audio system plays, 48 kHz stereo
  --no-network           leave the Ethernet cable unplugged. Otherwise the guest reaches the Internet through
                         this Mac: gateway 10.0.2.2 (the Mac itself), name server 10.0.2.3, guest 10.0.2.15
  --netboot <folder or image>  boot the guest over the network from the files of a folder, or of
                         an SGI disk or CD image; IRIX can install itself that way too
  --diskless <image>     run without a disk: IRIX starts over the network from this installed disk image,
                         which is only read. What the machine changes goes to a folder beside it
  --diskless-changes <folder>  another folder for that; machines that share an image need one each
  --share <folder>[:ro]  share a folder of this Mac with the guest, :ro to read only. In IRIX, as root:
                         mkdir /mac; mount -o private,actimeo=1 10.0.2.2:/mac /mac
  --forward <port>:<guest port>  lead a TCP port of this Mac to the guest, e.g. 2323:23 for telnet (repeatable)
  --no-clipboard         with --window, keep the Mac's clipboard and IRIX's apart. Otherwise text copied on one side
                         can be pasted on the other, once the guest has a network address
  --printer <folder>|mac|mac:<queue>|none  what is on the Indigo's parallel port: a printer that makes PDF files
                         in this folder (default: Documents/Indigo Prints), the Mac's default printer, another of
                         its printers, or nothing. PostScript needs Ghostscript to become PDF. To set it up in
                         IRIX, as root: see "Printing" in the README
  --no-graphics          remove the Entry graphics board, as in SGI's Indigo server; the console is then on
                         serial port 1, this terminal
  --xs24                 fit the experimental XS24 (GR2) board instead of Entry graphics; needs --prom.
                         PROM screens, the IRIX text console and the X server draw (1280x1024, 24-bit);
                         IRIS GL and OpenGL programs draw.
                         IRIX must be installed with the board fitted
  --xs24z                the same board with its Z-buffer option: depth and stencil are tested on the board
  --software-render      with --xs24, draw on the CPU instead of with Metal
  --xs24-probe           trace of GR2 accesses without a window, stopping at the first unsupported one;
                         prints the first 4096 from the PROM and the first 4096 from later software;
                         defaults to 100M instructions
  --trace-bus            log loads and stores no device answered
  --trace-firmware       log ARCS firmware calls
Press Ctrl-] to quit.
"""

/// The image named by --cdrom; nil for a drive without a disc.
func discPath(_ argument: String) -> String? { argument == "empty" ? nil : argument }

func startRecordingAudio(_ path: String) {
    audioRecorder = AudioFileRecorder(path: path)
    if audioRecorder == nil { FileHandle.standardError.write("xiri: could not write \(path)\n".data(using: .utf8)!) }
}

var commandLineArguments = Array(CommandLine.arguments.dropFirst())
/// The app, opened from the Finder, shows its library of machines first.
var appMachine: LibraryMachine?
if commandLineArguments.isEmpty, Bundle.main.bundleURL.pathExtension == "app" {
    let choice = MachineLibraryWindow.chooseMachine()
    appMachine = choice.machine
    commandLineArguments = choice.machine.settings.arguments(nonvolatileMemoryPath: choice.machine.nonvolatileMemoryPath,
                                                             savedState: choice.goesOn ? choice.machine.savedStatePath : nil)
}

/// Nothing can start like this. The app goes back to its library.
func fail(_ text: String, code: Int32) -> Never {
    FileHandle.standardError.write("xiri: \(text)\n".data(using: .utf8)!)
    if let appMachine {
        let alert = NSAlert()
        alert.messageText = "“\(appMachine.settings.name)” could not start."
        alert.informativeText = text
        alert.runModal()
        MachineLibraryWindow.open()
    }
    exit(code)
}

var configuration = IndigoMachine.Configuration()
var instructionLimit: UInt64 = .max
var scriptedInput: String?
var screenshotPath: String?
var stopExceptionCode: UInt32?
var dumpsState = false
var memoryDumpRequests: [(address: UInt32, length: Int, path: String)] = []
var showsWindow = false
/// Set by the control command `gr2log <file>`: every command FIFO and HQ2 register access of the XS24 board.
var graphicsCommandLog: FileHandle?
var runsXS24Probe = false
var audioRecorder: AudioFileRecorder?
var playsSound = true
var soundInputName: String?
var hasNetwork = true
var networkBootPath: String?
var disklessImagePath: String?, disklessChangesPath: String?
var sharedFolder: String?, sharesReadOnly = false
/// Joins the desktop of the guest when text is to be shared.
var guestClipboard: GuestClipboard?
var sharesClipboard = true
var networkForwards = [UserModeNetwork.Forward]()
var soundOutput: SoundOutput?
var soundInput: SoundInput?
/// The CD-ROM drive's own headphones.
var discSoundOutput: SoundOutput?
var digitalAudioRecorder: DigitalAudioFileRecorder?
var digitalInputName: String?, digitalOutputPath: String?
var runsAtFullSpeed = false
var scheduledKeyboardText: [(atInstruction: UInt64, text: String)] = []
var scheduledScreenshots: [(atInstruction: UInt64, path: String)] = []
var scheduledMouseMovements: [(atInstruction: UInt64, deltaX: Int, deltaY: Int, buttons: String)] = []
var pendingMouseDeltaX = 0, pendingMouseDeltaY = 0, pendingMouseButtons = ""
var controlFilePath: String?
var controlFileOffset: UInt64 = 0
var controlFileRemainder = ""
var controlCommands = [String]()
var controlWaitUntilInstructionCount: UInt64 = 0
var triggeredInputs: [(trigger: String, text: String)] = []
var printerName = PrintOutput.standardFolder
let printOutput = PrintOutput(.init(printerName)) { FileHandle.standardError.write("xiri: \($0)\r\n".data(using: .utf8)!) }
var savedMachine: SavedMachine?
/// Options that describe the machine, which a saved one brings along.
let hardwareOptions: Set = ["--kernel", "--prom", "--nvram", "--disk", "--cdrom", "--tape", "--scsi", "--memory", "--arg", "--env", "--video", "--no-graphics",
                            "--xs24", "--xs24z", "--xs24-probe", "--diskless", "--diskless-changes"]
var usedOptions = Set<String>()
while !commandLineArguments.isEmpty {
    let option = commandLineArguments.removeFirst()
    usedOptions.insert(option)
    func nextValue() -> String {
        guard !commandLineArguments.isEmpty else { fail("\(option) needs a value", code: 2) }
        return commandLineArguments.removeFirst()
    }
    switch option {
    case "--kernel": configuration.kernelImagePath = nextValue()
    case "--prom": configuration.bootPROMImagePath = nextValue()
    case "--nvram": configuration.nonvolatileMemoryImagePath = nextValue()
    case "--disk": configuration.scsiDevices.append((1, nextValue(), .hardDisk))
    case "--cdrom": configuration.scsiDevices.append((4, discPath(nextValue()), .compactDiscReader))
    case "--tape": configuration.scsiDevices.append((2, discPath(nextValue()), .tapeDrive))
    case "--scsi":
        let fields = nextValue().split(separator: ":").map(String.init)
        guard fields.count >= 2, let identifier = Int(fields[0]), (0...7).contains(identifier) else {
            fail("--scsi expects <id>:<file>[:cdrom]", code: 2)
        }
        let isCompactDisc = fields.count > 2 && fields[2] == "cdrom"
        configuration.scsiDevices.append((identifier, isCompactDisc ? discPath(fields[1]) : fields[1], isCompactDisc ? .compactDiscReader : .hardDisk))
    case "--resume":
        do { savedMachine = try SavedMachine(folder: nextValue()) } catch {
            fail("\(error)", code: 1)
        }
    case "--trace-scsi": configuration.tracesSCSI = true
    case "--memory": configuration.mainMemorySizeInMegabytes = UInt32(nextValue()) ?? 64
    case "--arg": configuration.kernelArguments.append(nextValue())
    case "--env":
        let assignment = nextValue()
        let parts = assignment.split(separator: "=", maxSplits: 1).map(String.init)
        configuration.environmentVariables.removeAll { $0.name == parts[0] }
        configuration.environmentVariables.append((parts[0], parts.count > 1 ? parts[1] : ""))
    case "--instructions": instructionLimit = UInt64(nextValue()) ?? .max
    case "--input": scriptedInput = nextValue().replacingOccurrences(of: "\\n", with: "\r")
    case "--when":
        let rule = nextValue()
        guard let separator = rule.firstIndex(of: "=") else { fail("--when expects trigger=text", code: 2) }
        triggeredInputs.append((String(rule[..<separator]), String(rule[rule.index(after: separator)...]).replacingOccurrences(of: "\\n", with: "\r")))
        if scriptedInput == nil { scriptedInput = "" }
    case "--dump-state": dumpsState = true
    case "--screenshot": screenshotPath = nextValue()
    case "--stop-on-exception": stopExceptionCode = UInt32(nextValue())
    case "--dump-memory":
        let fields = nextValue().split(separator: ":", maxSplits: 2).map(String.init)
        guard fields.count == 3, let address = UInt32(fields[0].replacingOccurrences(of: "0x", with: ""), radix: 16), let length = Int(fields[1]) else {
            fail("--dump-memory expects <hex address>:<bytes>:<file>", code: 2)
        }
        memoryDumpRequests.append((address, length, fields[2]))
    case "--keyboard-at":
        let rule = nextValue()
        guard let separator = rule.firstIndex(of: "="), let millions = UInt64(rule[..<separator]) else {
            fail("--keyboard-at expects <millions>=<text>", code: 2)
        }
        scheduledKeyboardText.append((millions * 1_000_000, String(rule[rule.index(after: separator)...]).replacingOccurrences(of: "\\n", with: "\r")))
    case "--screenshot-at":
        let rule = nextValue()
        guard let separator = rule.firstIndex(of: "="), let millions = UInt64(rule[..<separator]) else {
            fail("--screenshot-at expects <millions>=<file.png>", code: 2)
        }
        scheduledScreenshots.append((millions * 1_000_000, String(rule[rule.index(after: separator)...])))
    case "--mouse-at":
        let rule = nextValue()
        let fields = rule.split(separator: "=", maxSplits: 1).map(String.init)
        let values = fields.count == 2 ? fields[1].split(separator: ",", omittingEmptySubsequences: false).map(String.init) : []
        guard values.count >= 2, let millions = UInt64(fields[0]), let deltaX = Int(values[0]), let deltaY = Int(values[1]) else {
            fail("--mouse-at expects <millions>=<dx>,<dy>[,<buttons>]", code: 2)
        }
        scheduledMouseMovements.append((millions * 1_000_000, deltaX, deltaY, values.count > 2 ? values[2] : ""))
    case "--control": controlFilePath = nextValue()
    case "--video":
        configuration.environmentVariables.removeAll { $0.name == "ConsoleOut" || $0.name == "ConsoleIn" }
        configuration.environmentVariables.append(("ConsoleOut", "video()"))
        configuration.environmentVariables.append(("ConsoleIn", "keyboard()"))
    case "--window": showsWindow = true
    case "--no-network": hasNetwork = false
    case "--netboot": networkBootPath = nextValue()
    case "--share":
        let value = nextValue()
        sharesReadOnly = value.hasSuffix(":ro")
        sharedFolder = sharesReadOnly ? String(value.dropLast(3)) : value
    case "--diskless": disklessImagePath = nextValue()
    case "--diskless-changes": disklessChangesPath = nextValue()
    case "--forward":
        let ports = nextValue().split(separator: ":").map { UInt16($0) }
        guard ports.count == 2, let hostPort = ports[0], let guestPort = ports[1] else {
            fail("--forward expects <port>:<guest port>", code: 2)
        }
        networkForwards.append(.init(hostPort: hostPort, guestPort: guestPort))
    case "--printer": printerName = nextValue()
    case "--no-clipboard": sharesClipboard = false
    case "--no-sound": playsSound = false
    case "--audio-input": soundInputName = nextValue()
    case "--digital-input": digitalInputName = nextValue()
    case "--digital-output": digitalOutputPath = nextValue()
    case "--record-audio": startRecordingAudio(nextValue())
    case "--full-speed": runsAtFullSpeed = true
    case "--no-graphics": configuration.hasEntryGraphics = false
    case "--xs24": configuration.usesExperimentalXS24 = true
    case "--xs24z": configuration.usesExperimentalXS24 = true; configuration.hasDepthPlanes = true
    case "--software-render": configuration.usesMetalRenderer = false
    case "--xs24-probe": configuration.usesExperimentalXS24 = true; runsXS24Probe = true
    case "--trace-bus": configuration.tracesUnclaimedBusAccesses = true
    case "--trace-firmware": configuration.tracesFirmwareCalls = true
    case "-h", "--help": print(usageText); exit(0)
    default:
        fail("unknown option \(option)\n\(usageText)", code: 2)
    }
}
if let savedMachine {
    if let option = usedOptions.intersection(hardwareOptions).sorted().first {
        fail("\(option) does not go with --resume: the saved machine brings its own hardware", code: 2)
    }
    do {
        var saved = try savedMachine.makeConfiguration()
        saved.tracesSCSI = configuration.tracesSCSI
        saved.usesMetalRenderer = configuration.usesMetalRenderer
        saved.tracesUnclaimedBusAccesses = configuration.tracesUnclaimedBusAccesses
        saved.tracesFirmwareCalls = configuration.tracesFirmwareCalls
        configuration = saved
    } catch {
        fail("\(error)", code: 1)
    }
    hasNetwork = hasNetwork && savedMachine.host.hasNetwork
    if sharedFolder == nil, hasNetwork { (sharedFolder, sharesReadOnly) = (savedMachine.host.sharedFolder, savedMachine.host.sharesReadOnly) }
    if networkForwards.isEmpty {
        networkForwards = savedMachine.host.forwards.filter { $0.count == 2 }.map { .init(hostPort: $0[0], guestPort: $0[1]) }
    }
}
if configuration.usesExperimentalXS24 && !runsXS24Probe {
    guard configuration.bootPROMImagePath != nil, configuration.kernelImagePath == nil, configuration.hasEntryGraphics else {
        fail("--xs24 requires --prom and cannot use --kernel or --no-graphics", code: 2)
    }
}
if showsWindow && !configuration.hasEntryGraphics {
    fail("--window needs a graphics board and cannot be used with --no-graphics", code: 2)
}
if runsXS24Probe {
    guard configuration.bootPROMImagePath != nil, configuration.kernelImagePath == nil,
          configuration.hasEntryGraphics, !showsWindow, controlFilePath == nil else {
        fail("--xs24-probe requires --prom and cannot use --kernel, --no-graphics, --window or --control", code: 2)
    }
    if instructionLimit == .max { instructionLimit = 100_000_000 }
    FileHandle.standardError.write("xiri: GR2 access probe; stops at the first unsupported access\n".data(using: .utf8)!)
}

/// The files of a machine without a disk, and its PROM settings if none are named.
var disklessTree: DisklessFileTree?
if let disklessImagePath {
    let changesPath = disklessChangesPath ?? disklessImagePath + ".changes"
    guard hasNetwork, configuration.bootPROMImagePath != nil else {
        fail("--diskless needs --prom and the network", code: 2)
    }
    do {
        let tree = try DisklessFileTree(imagePath: disklessImagePath, changesFolder: changesPath)
        if tree.isNew, tree.imageWasNotUnmounted {
            FileHandle.standardError.write("xiri: \(disklessImagePath) was not shut down properly; its newest files may be damaged\n".data(using: .utf8)!)
        }
        if sharedFolder != nil { try tree.mountSharedFolder() }
        disklessTree = tree
    } catch {
        fail("--diskless: \(error)", code: 1)
    }
    if let path = configuration.nonvolatileMemoryImagePath {
        if !DisklessFileTree.startsDiskless(nonvolatileMemory: [UInt8](FileManager.default.contents(atPath: path) ?? Data())) {
            FileHandle.standardError.write("""
                xiri: \(path) is not set up for a machine without a disk. Leave out --nvram for one that is,
                xiri: or enter in the PROM's command monitor, and restart:
                xiri:   setenv diskless 1
                xiri:   setenv SystemPartition bootp()10.0.2.2:
                xiri:   setenv OSLoader unix

                """.data(using: .utf8)!)
        }
    } else {
        let path = changesPath + "/nvram"
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: Data(DisklessFileTree.nonvolatileMemory(hasGraphics: configuration.hasEntryGraphics)))
        }
        configuration.nonvolatileMemoryImagePath = path
    }
} else if disklessChangesPath != nil {
    fail("--diskless-changes goes with --diskless", code: 2)
}

if sharedFolder != nil, !hasNetwork {
    fail("--share needs the network", code: 2)
}
let machine: IndigoMachine
do {
    machine = try IndigoMachine(configuration: configuration)
} catch {
    fail("\(error)", code: 1)
}
func reportOmittedSongs() {
    guard let count = machine.compactDiscReader?.omittedSongCount, count > 0 else { return }
    FileHandle.standardError.write("xiri: \(count) songs did not fit on the disc\r\n".data(using: .utf8)!)
}
reportOmittedSongs()
machine.compactDiscReader?.guestEjectedDiscHandler = { path in
    FileHandle.standardError.write("xiri: the guest ejected \(path)\r\n".data(using: .utf8)!)
}
machine.tapeDrive?.guestEjectedTapeHandler = { path in
    FileHandle.standardError.write("xiri: the guest ejected \(path)\r\n".data(using: .utf8)!)
}
if hasNetwork {
    var bootSource: NetworkBootSource?
    if let networkBootPath {
        bootSource = openNetworkBootSource(path: networkBootPath)
        guard bootSource != nil else {
            fail("--netboot \(networkBootPath) is neither a folder nor an image with an EFS file system", code: 1)
        }
    }
    var fileServer: NetworkFileServer?
    if let disklessTree { bootSource = bootSource ?? disklessTree }
    if disklessTree != nil || sharedFolder != nil {
        fileServer = NetworkFileServer(tree: disklessTree, sharedFolder: sharedFolder, sharesReadOnly: sharesReadOnly) {
            FileHandle.standardError.write("xiri: \($0)\r\n".data(using: .utf8)!)
        }
        guard fileServer != nil else {
            fail("--share: could not open the folder \(sharedFolder!)", code: 1)
        }
    }
    let network = UserModeNetwork(forwards: networkForwards, bootSource: bootSource, fileServer: fileServer) { text in
        FileHandle.standardError.write("xiri: network boot: \(text)\n".data(using: .utf8)!)
    }
    guard let network else {
        fail("could not set up the network: \(String(cString: strerror(errno)))", code: 1)
    }
    machine.ethernetController.link = network
    guestClipboard = GuestClipboard { network.connectToGuest(port: $0) }
}
/// "none" pulls the cable; anything else is a destination.
func connectPrinter(_ name: String) {
    if name == "none" {
        machine.parallelPort.printer = nil
        return
    }
    printOutput.destination = .init(name)
    guard machine.parallelPort.printer?.documentHandler == nil else { return }
    let printer = machine.parallelPort.printer ?? IndigoPrinter()
    printer.documentHandler = { printOutput.print($0) }
    machine.parallelPort.printer = printer
}
connectPrinter(printerName)
if showsWindow && playsSound {
    soundOutput = SoundOutput()
    if machine.compactDiscReader != nil { discSoundOutput = SoundOutput() }
}
/// "microphone", "microphone:" and part of a device's name, "off" or the path
/// of a sound file; or "cdrom". Only the first two ever open a device of the Mac.
func connectSoundInput(_ name: String) {
    soundInput = nil
    switch name {
    case "off": break
    case "cdrom": soundInput = CompactDiscInput()
    case "microphone": soundInput = MicrophoneInput(deviceName: nil)
    case _ where name.hasPrefix("microphone:"): soundInput = MicrophoneInput(deviceName: String(name.dropFirst(11)))
    default:
        soundInput = SoundFileInput(path: name)
        if soundInput == nil { FileHandle.standardError.write("xiri: could not read the sound file \(name)\n".data(using: .utf8)!) }
    }
    // Devices of the host keep the host's time.
    machine.audioSystem.followsHostClock = soundOutput != nil || soundInput is MicrophoneInput
}
connectSoundInput(soundInputName ?? "off")
machine.audioSystem.inputFrameProvider = { sampleRate in soundInput?.nextFrame(sampleRate: sampleRate) ?? .zero }
/// "loopback", "off" or the path of a sound file.
func connectDigitalInput(_ name: String) {
    let signal = ["off", "loopback"].contains(name) ? nil : digitalSignal(fromFile: name)
    machine.audioSystem.digitalInput = signal
    machine.audioSystem.loopsDigitalOutputBack = name == "loopback"
    if signal == nil, !["off", "loopback"].contains(name) {
        FileHandle.standardError.write("xiri: could not read the sound file \(name)\n".data(using: .utf8)!)
    }
}
func connectDigitalOutput(_ path: String) {
    digitalAudioRecorder?.flush()
    digitalAudioRecorder = path == "off" ? nil : DigitalAudioFileRecorder(path: path)
    if path != "off", digitalAudioRecorder == nil {
        FileHandle.standardError.write("xiri: could not write \(path)\n".data(using: .utf8)!)
    }
    machine.audioSystem.digitalOutputFrameHandler = digitalAudioRecorder.map { recorder in
        { frame, sampleRate, _ in recorder.append(frame, sampleRate: sampleRate) }
    }
}
if let digitalInputName { connectDigitalInput(digitalInputName) }
if let digitalOutputPath { connectDigitalOutput(digitalOutputPath) }
machine.compactDiscReader?.audioSectorHandler = { sector in
    (soundInput as? CompactDiscInput)?.append(sector)
    guard let discSoundOutput else { return }
    for frame in audioFrames(ofSector: sector) { discSoundOutput.append(left: frame.x, right: frame.y, sampleRate: 44100) }
}
machine.audioSystem.outputFrameHandler = { left, right, sampleRate in
    soundOutput?.append(left: left, right: right, sampleRate: sampleRate)
    audioRecorder?.append(left: left, right: right, sampleRate: sampleRate)
}
if let graphics = machine.expressGraphics, !runsXS24Probe {
    FileHandle.standardError.write("xiri: experimental \(configuration.hasDepthPlanes ? "XS24Z" : "XS24") board, drawing with \(graphics.drawsWithMetal ? "Metal" : "the CPU")\n".data(using: .utf8)!)
    // Without the probe the run goes on; say what the board could not answer.
    var reportedAccessCount = 0
    graphics.registerAccessHandler = { [weak machine] access in
        if let log = graphicsCommandLog, let machine,
           (0x40000..<0x60000).contains(access.offset) || (0x6a000..<0x6b004).contains(access.offset)
            || (access.offset < 0x20000 && !access.wasWrite) {
            // One line an access: F<word index> for the command FIFO, else the offset.
            // Shared memory reads are logged too (readbacks).
            let place = (0x40000..<0x60000).contains(access.offset) ? String(format: "F%03x", (access.offset - 0x40000) / 4)
                                                 : String(format: "%05x", access.offset)
            let value = access.value.map { String(format: "%08llx", $0) } ?? "-"
            log.write(String(format: "%@ %@ %@%@ pc=%08x\n", access.wasWrite ? "W" : "R", place, value,
                             access.handled ? "" : " UNSUPPORTED",
                             machine.processor.currentInstructionAddress).data(using: .utf8)!)
        }
        guard !access.handled, reportedAccessCount < 16, let machine else { return }
        reportedAccessCount += 1
        let value = access.value.map { String(format: "%llx", $0) } ?? "-"
        FileHandle.standardError.write(String(format: "xiri: unsupported GR2 %@%d phys=%08x value=%@ PC=%08x\r\n",
            access.wasWrite ? "write" : "read", access.byteCount, ExpressGraphics.physicalAddress + access.offset,
            value, machine.processor.currentInstructionAddress).data(using: .utf8)!)
    }
}
if let graphics = machine.expressGraphics, runsXS24Probe {
    machine.processor.recordsInstructionHistory = true
    var traceCount = 0
    var systemSoftwareTraceCount = 0
    graphics.registerAccessHandler = { [weak machine] access in
        guard let machine, machine.stopReason == nil else { return }
        // Supported accesses are printed up to a bound; the run continues, and
        // the first unsupported access is always printed. Accesses made from
        // outside the boot PROM (the standalone shell, the IRIX kernel) have a
        // bound of their own, so they are seen after a long PROM trace.
        let isFromBootPROM = (0xbfc0_0000..<0xbfc8_0000).contains(machine.processor.currentInstructionAddress)
        if !isFromBootPROM && access.handled {
            guard systemSoftwareTraceCount < 4096 else { return }
            systemSoftwareTraceCount += 1
            let value = access.value.map { String(format: "%016llx", $0) } ?? "unhandled"
            FileHandle.standardError.write(String(format: "GR2 system software PC=%08x n=%llu %@%d phys=%08x value=%@\n",
                machine.processor.currentInstructionAddress, machine.processor.executedInstructionCount,
                access.wasWrite ? "W" : "R", access.byteCount, ExpressGraphics.physicalAddress + access.offset,
                value).data(using: .utf8)!)
            return
        }
        guard !access.handled || traceCount < 4096 else { return }
        let value = access.value.map { String(format: "%016llx", $0) } ?? "unhandled"
        FileHandle.standardError.write(String(format: "GR2 PC=%08x n=%llu %@%d phys=%08x value=%@ handled=%d\n",
            machine.processor.currentInstructionAddress, machine.processor.executedInstructionCount,
            access.wasWrite ? "W" : "R", access.byteCount, ExpressGraphics.physicalAddress + access.offset,
            value, access.handled ? 1 : 0).data(using: .utf8)!)
        traceCount += 1
        if !access.handled {
            // Capture synchronously: the remaining CPU slice can change these registers.
            let processor = machine.processor
            var report = String(format: "GR2 unsupported-access CPU PC=%08x n=%llu Status=%08x Cause=%08x\n",
                processor.currentInstructionAddress, processor.executedInstructionCount,
                processor.cp0Status, processor.cp0Cause)
            for index in 0..<32 {
                report += String(format: "  GR2 r%02d=%016llx\n", index, processor.readGeneralRegister(index))
            }
            let historyCount = Int(min(processor.executedInstructionCount, 64))
            for entry in processor.recentInstructionHistory.suffix(historyCount) {
                report += String(format: "  GR2 history PC=%08x sp=%08x\n", entry.programCounter, entry.stackPointer)
            }
            FileHandle.standardError.write(report.data(using: .utf8)!)
            machine.requestStop(reason: "XS24 probe: first unsupported GR2 access")
        } else if traceCount == 4096 {
            FileHandle.standardError.write("GR2 4096-access trace limit: later supported accesses are not printed\n".data(using: .utf8)!)
        }
    }
}
// A reader that goes away must not end the program without a word.
signal(SIGPIPE, SIG_IGN)
func writeConsole(_ bytes: [UInt8]) {
    do { try FileHandle.standardOutput.write(contentsOf: Data(bytes)) } catch { machine.requestStop(reason: "nobody reads the console output") }
}
var pendingOutput = [UInt8]()
var recentConsoleText = [UInt8]()
let standardInputIsTerminal = isatty(STDIN_FILENO) != 0 && scriptedInput == nil
machine.consoleSerialChannel.transmittedByteHandler = { byte in
    let answers = SerialConsole.shared.receive(byte)
    // A real terminal answers for itself, and a script expects none.
    if !answers.isEmpty, showsWindow, !standardInputIsTerminal, scriptedInput == nil { machine.consoleSerialChannel.enqueueHostInput(answers) }
    pendingOutput.append(byte)
    if !triggeredInputs.isEmpty {
        recentConsoleText.append(byte)
        if recentConsoleText.count > 4096 { recentConsoleText.removeFirst(2048) }
        let trigger = Array(triggeredInputs[0].trigger.utf8)
        if recentConsoleText.count >= trigger.count && Array(recentConsoleText.suffix(trigger.count)) == trigger {
            machine.consoleSerialChannel.enqueueHostInput(Array(triggeredInputs[0].text.utf8))
            triggeredInputs.removeFirst()
            recentConsoleText.removeAll()
        }
    }
    if byte == 0x0a || pendingOutput.count >= 256 {
        writeConsole(pendingOutput); pendingOutput.removeAll(keepingCapacity: true)
    }
}
func flushConsoleOutput() {
    if !pendingOutput.isEmpty { writeConsole(pendingOutput); pendingOutput.removeAll(keepingCapacity: true) }
}

if appMachine != nil, machine.scsiController.targets.values.contains(where: { ($0 as? SCSIStorageDevice)?.hasImageToItself == false }) {
    fail("Another running machine uses its hard disk.", code: 1)
}
do {
    try machine.powerOn()
    if let savedMachine {
        try restore(savedMachine)
        // Its disk moves on from here, so there is no going back to it.
        if let appMachine { try? FileManager.default.removeItem(atPath: appMachine.savedStatePath) }
    }
} catch {
    fail("\(error)", code: 1)
}

if let code = stopExceptionCode {
    machine.processor.recordsInstructionHistory = true
    machine.processor.exceptionObserver = { processor, exception in
        let faultingProgramCounter = processor.recentInstructionHistory.last?.programCounter ?? processor.programCounter
        guard exception.code.rawValue == code, faultingProgramCounter < 0xbfc0_0000 || faultingProgramCounter >= 0xc000_0000 else { return }
        guard machine.stopReason == nil else { return }
        var report = String(format: "exception %u at PC 0x%08x BadVAddr 0x%08x\n", code, faultingProgramCounter,
                            exception.faultingVirtualAddress ?? 0)
        for index in 0..<32 {
            report += String(format: "  r%02d=%016llx\n", index, processor.readGeneralRegister(index))
        }
        for entry in processor.recentInstructionHistory.suffix(400) {
            report += String(format: "  %08x sp=%08x\n", entry.programCounter, entry.stackPointer)
        }
        FileHandle.standardError.write(report.data(using: .utf8)!)
        machine.requestStop(reason: "stop-on-exception")
    }
}

// Terminal input: raw mode on an interactive terminal, scripted text otherwise.
var savedTerminalAttributes = termios()
if let text = scriptedInput {
    machine.consoleSerialChannel.enqueueHostInput(Array(text.utf8))
} else if standardInputIsTerminal {
    tcgetattr(STDIN_FILENO, &savedTerminalAttributes)
    var rawAttributes = savedTerminalAttributes
    cfmakeraw(&rawAttributes)
    rawAttributes.c_oflag |= tcflag_t(OPOST | ONLCR)
    tcsetattr(STDIN_FILENO, TCSANOW, &rawAttributes)
    atexit { tcsetattr(STDIN_FILENO, TCSANOW, &savedTerminalAttributes) }
    let inputThread = Thread {
        var inputByte: UInt8 = 0
        while read(STDIN_FILENO, &inputByte, 1) == 1 {
            if inputByte == 0x1d { machine.requestStop(reason: "quit from the terminal (Ctrl-])"); break }
            machine.consoleSerialChannel.enqueueHostInput([inputByte])
        }
    }
    inputThread.start()
}

/// Reads the lines appended to the control file since the last look.
func readControlFile() {
    guard let path = controlFilePath, let handle = FileHandle(forReadingAtPath: path) else { return }
    defer { try? handle.close() }
    guard (try? handle.seek(toOffset: controlFileOffset)) != nil, let data = try? handle.readToEnd(), !data.isEmpty else { return }
    controlFileOffset += UInt64(data.count)
    controlFileRemainder += String(decoding: data, as: UTF8.self)
    while let lineEnd = controlFileRemainder.firstIndex(of: "\n") {
        controlCommands.append(String(controlFileRemainder[..<lineEnd]))
        controlFileRemainder.removeSubrange(...lineEnd)
    }
}

/// Runs queued control commands in order; a mouse movement or a wait holds
/// back the commands after it until it is over.
func runControlCommands() {
    while !controlCommands.isEmpty {
        guard pendingMouseDeltaX == 0 && pendingMouseDeltaY == 0 && scheduledMouseMovements.isEmpty,
              machine.processor.executedInstructionCount >= controlWaitUntilInstructionCount else { return }
        let line = controlCommands.removeFirst()
        let fields = line.split(separator: " ", maxSplits: 1).map(String.init)
        guard let command = fields.first else { continue }
        let argument = fields.count > 1 ? fields[1] : ""
        switch command {
        case "mouse":
            let values = argument.split(separator: " ").map(String.init)
            guard values.count >= 2, let deltaX = Int(values[0]), let deltaY = Int(values[1]) else { continue }
            scheduledMouseMovements.append((0, deltaX, deltaY, values.count > 2 ? values[2] : ""))
        case "wait":
            controlWaitUntilInstructionCount = machine.processor.executedInstructionCount + (UInt64(argument) ?? 0) * 1_000_000
        case "type":
            scheduledKeyboardText.append((0, argument.replacingOccurrences(of: "\\n", with: "\r")))
        case "serial":
            machine.consoleSerialChannel.enqueueHostInput(Array(argument.replacingOccurrences(of: "\\n", with: "\r").utf8))
        case "shot":
            scheduledScreenshots.append((0, argument))
        case "trace":
            machine.entryGraphics.tracesRegisterAccess = argument == "on"
        case "faults":
            // Report address and bus errors of user programs (the ones IRIX turns into SIGBUS or SIGSEGV).
            machine.processor.exceptionObserver = argument != "on" ? nil : { processor, exception in
                let code = exception.code.rawValue
                guard (4...7).contains(code), processor.cp0Status & 0x1e == 0x10 else { return }
                FileHandle.standardError.write(String(format: "user fault code %u PC 0x%08x BadVAddr 0x%08x ra 0x%08x sp 0x%08x\n",
                    code, processor.currentInstructionAddress, exception.faultingVirtualAddress ?? 0,
                    UInt32(truncatingIfNeeded: processor.readGeneralRegister(31)),
                    UInt32(truncatingIfNeeded: processor.readGeneralRegister(29))).data(using: .utf8)!)
            }
        case "commands":
            var report = ""
            for (command, count) in machine.entryGraphics.executedCommandCounts.sorted(by: { $0.value > $1.value }) {
                report += String(format: "  REX command %08x executed %d times\n", command, count)
            }
            FileHandle.standardError.write(report.data(using: .utf8)!)
        case "gr2log":
            // gr2log <file> starts a log of XS24 command FIFO and HQ2 register accesses; gr2log off ends it.
            try? graphicsCommandLog?.close()
            graphicsCommandLog = nil
            if argument != "off", FileManager.default.createFile(atPath: argument, contents: nil) {
                graphicsCommandLog = FileHandle(forWritingAtPath: argument)
            }
        case "record":
            audioRecorder?.flush()
    digitalAudioRecorder?.flush()
            audioRecorder = nil
            if argument != "off" { startRecordingAudio(argument) }
        case "audio":
            let summary = machine.audioSystem.diagnosticSummary + (soundOutput?.diagnosticSummary ?? "") + (soundInput?.diagnosticSummary ?? "")
                + (discSoundOutput.map { "  CD-ROM drive:\n" + $0.diagnosticSummary } ?? "")
            FileHandle.standardError.write(summary.data(using: .utf8)!)
        case "digital-in": connectDigitalInput(argument)
        case "digital-out": connectDigitalOutput(argument)
        case "listen": connectSoundInput(argument)
        case "paste", "offer":
            guard let text = try? String(contentsOfFile: argument, encoding: .utf8) else {
                FileHandle.standardError.write("xiri: could not read \(argument)\n".data(using: .utf8)!)
                continue
            }
            if command == "paste" { PastedText.add(text) } else { guestClipboard?.offer { text } }
        case "copy":
            guestClipboard?.fetch(.marked) { result in
                do { try result.get().write(toFile: argument, atomically: true, encoding: .utf8) } catch {
                    FileHandle.standardError.write("xiri: copy: \(error.localizedDescription)\r\n".data(using: .utf8)!)
                }
            }
        case "printer": connectPrinter(argument)
        case "save": saveMachine(to: argument)
        case "restore": restoreMachine(from: argument)
        case "insert", "eject":
            guard let drive = machine.compactDiscReader else {
                FileHandle.standardError.write("xiri: there is no CD-ROM drive; start with --cdrom empty\n".data(using: .utf8)!)
                continue
            }
            do {
                if command == "insert" { try drive.insertDisc(imagePath: argument); reportOmittedSongs() } else { try drive.ejectDisc(force: argument == "force") }
            } catch SCSIStorageDevice.DiscChangeError.discIsLocked {
                FileHandle.standardError.write("xiri: the guest has locked the CD-ROM drive; eject the disc there first\n".data(using: .utf8)!)
            } catch {
                FileHandle.standardError.write("xiri: could not read \(argument): \(error.localizedDescription)\n".data(using: .utf8)!)
            }
        case "tape", "tape-eject":
            guard let drive = machine.tapeDrive else {
                FileHandle.standardError.write("xiri: there is no tape drive; start with --tape empty\n".data(using: .utf8)!)
                continue
            }
            do {
                if command == "tape" { try drive.insertTape(path: argument) } else { try drive.ejectTape(force: argument == "force") }
            } catch SCSIStorageDevice.DiscChangeError.discIsLocked {
                FileHandle.standardError.write("xiri: the guest is using the tape; close it there first\n".data(using: .utf8)!)
            } catch {
                FileHandle.standardError.write("xiri: could not use \(argument): \(error.localizedDescription)\n".data(using: .utf8)!)
            }
        case "quit":
            machine.requestStop(reason: "quit from the control file")
        default:
            FileHandle.standardError.write("xiri: unknown control command \(command)\n".data(using: .utf8)!)
        }
    }
}

func runEmulationAndReport() {
    let startTime = Date(), startCount = machine.processor.executedInstructionCount
    // Not the calendar clock: that one can be set back, and the guest would crawl until it caught up.
    let pacingStart = ProcessInfo.processInfo.systemUptime
    var executedSoFar: UInt64 = 0
    var pacingSlack = 0.0
    while executedSoFar < instructionLimit {
        let chunk = min(UInt64(1_000_000), instructionLimit - executedSoFar)
        let stillRunning = machine.run(instructionCount: chunk)
        EmulationThread.runWaitingWork()
        PastedText.type(on: machine.keyboard)
        if controlFilePath != nil {
            if (executedSoFar / chunk) % 20 == 0 { readControlFile() }
            runControlCommands()
        }
        while let next = scheduledKeyboardText.first, machine.processor.executedInstructionCount >= next.atInstruction {
            for character in next.text.utf8 { machine.keyboard.typeCharacter(character) }
            scheduledKeyboardText.removeFirst()
        }
        // Mouse movements go out a couple of pixels per 10 ms so that the X
        // server's pointer acceleration leaves the distance alone.
        if pendingMouseDeltaX == 0 && pendingMouseDeltaY == 0, let next = scheduledMouseMovements.first,
           machine.processor.executedInstructionCount >= next.atInstruction {
            pendingMouseDeltaX = next.deltaX; pendingMouseDeltaY = next.deltaY; pendingMouseButtons = next.buttons
            scheduledMouseMovements.removeFirst()
            if pendingMouseDeltaX == 0 && pendingMouseDeltaY == 0 {
                machine.keyboardMouseSerialController.channelB.enqueueMouseMovement(
                    deltaX: 0, deltaY: 0, left: pendingMouseButtons.contains("l"),
                    middle: pendingMouseButtons.contains("m"), right: pendingMouseButtons.contains("r"))
            }
        }
        if pendingMouseDeltaX != 0 || pendingMouseDeltaY != 0 {
            let stepX = max(-2, min(2, pendingMouseDeltaX)), stepY = max(-2, min(2, pendingMouseDeltaY))
            pendingMouseDeltaX -= stepX; pendingMouseDeltaY -= stepY
            machine.keyboardMouseSerialController.channelB.enqueueMouseMovement(
                deltaX: stepX, deltaY: stepY, left: pendingMouseButtons.contains("l"),
                middle: pendingMouseButtons.contains("m"), right: pendingMouseButtons.contains("r"))
        }
        while let next = scheduledScreenshots.first, machine.processor.executedInstructionCount >= next.atInstruction {
            if !ScreenshotWriter.writePortableNetworkGraphic(machine.screenImageSource, to: next.path) {
                FileHandle.standardError.write("xiri: could not write \(next.path)\n".data(using: .utf8)!)
            }
            scheduledScreenshots.removeFirst()
        }
        executedSoFar += chunk
        flushConsoleOutput()
        if !stillRunning { break }
        if showsWindow && !runsAtFullSpeed {
            // Keep guest time from running ahead of the wall clock, or the
            // guest's clocks, key repeat and screen saver all run fast.
            let emulatedSeconds = Double(executedSoFar) / Double(EmulatedTimeBase.processorClockHertz)
            let ahead = emulatedSeconds - (ProcessInfo.processInfo.systemUptime - pacingStart) - pacingSlack
            if ahead > 0.002 { Thread.sleep(forTimeInterval: min(ahead, 0.05)) }
            else if ahead < -0.5 { pacingSlack += ahead }   // fell behind: do not try to catch up
        }
    }
    flushConsoleOutput()
    audioRecorder?.flush()
    digitalAudioRecorder?.flush()
    machine.parallelPort.printer?.finishDocument()
    printOutput.waitUntilDone()
    if dumpsState {
        let processor = machine.processor
        let interrupts = machine.interruptController
        var report = String(format: "CPU PC=%08x Status=%08x Cause=%08x EPC=%016llx Count=%08x Compare=%08x\n",
                            processor.programCounter, processor.cp0Status, processor.cp0Cause,
                            processor.cp0ExceptionProgramCounter, processor.cp0Count, processor.cp0Compare)
        for index in 0..<32 {
            report += String(format: "  r%02d=%016llx\n", index, processor.readGeneralRegister(index))
        }
        report += String(format: "INT2 local0=%02x mask0=%02x local1=%02x mask1=%02x timer0=%d timer1=%d\n",
                         interrupts.localZeroStatus, interrupts.localZeroMask, interrupts.localOneStatus,
                         interrupts.localOneMask, interrupts.timerZeroInterruptPending ? 1 : 0,
                         interrupts.timerOneInterruptPending ? 1 : 0)
        for (index, counter) in interrupts.counters.enumerated() {
            report += "  counter\(index): reload=\(counter.reloadValue) mode=\(counter.countingMode) counting=\(counter.isCounting)\n"
        }
        for (index, entry) in processor.translationEntries.enumerated() where entry.evenPageEntryLow & 2 != 0 || entry.oddPageEntryLow & 2 != 0 {
            report += String(format: "  TLB%02d hi=%016llx lo0=%016llx lo1=%016llx mask=%08x global=%d\n",
                             index, entry.virtualPageNumberPairAndAddressSpace, entry.evenPageEntryLow,
                             entry.oddPageEntryLow, entry.pageMask, entry.isGlobal ? 1 : 0)
        }
        for (command, count) in machine.entryGraphics.executedCommandCounts.sorted(by: { $0.value > $1.value }) {
            report += String(format: "  REX command %08x executed %d times\n", command, count)
        }
        report += machine.ethernetController.diagnosticSummary
        report += machine.audioSystem.diagnosticSummary + (soundOutput?.diagnosticSummary ?? "") + (soundInput?.diagnosticSummary ?? "")
        if let graphics = machine.expressGraphics { report += graphics.diagnosticSummary }
        FileHandle.standardError.write(report.data(using: .utf8)!)
    }
    for request in memoryDumpRequests {
        let bytes = machine.physicalAddressSpace.copyFromPhysicalMemory(physicalAddress: request.address, byteCount: request.length)
        FileManager.default.createFile(atPath: request.path, contents: Data(bytes))
    }
    if let path = screenshotPath {
        if !ScreenshotWriter.writePortableNetworkGraphic(machine.screenImageSource, to: path) {
            FileHandle.standardError.write("xiri: could not write \(path)\n".data(using: .utf8)!)
        }
    }
    let elapsedSeconds = Date().timeIntervalSince(startTime)
    let millionsPerSecond = Double(machine.processor.executedInstructionCount - min(startCount, machine.processor.executedInstructionCount)) / max(elapsedSeconds, 0.001) / 1e6
    let reason = machine.stopReason ?? "instruction limit reached"
    FileHandle.standardError.write(String(format: "\r\nxiri: stopped (%@) after %llu instructions, %.1f MIPS, PC 0x%08x\r\n",
                                          reason, machine.processor.executedInstructionCount, millionsPerSecond, machine.processor.programCounter).data(using: .utf8)!)
}

if showsWindow {
    DisplayWindowApplication.run(machine: machine, emulationLoop: runEmulationAndReport)
}
runEmulationAndReport()
exit(0)
