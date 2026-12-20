// main.swift — xiri command line: runs an emulated SGI Indigo (IP20) with
// serial port 1 connected to this terminal.

import Foundation
import XIRI

let usageText = """
usage: xiri [options]
  --kernel <file>        load an ELF or ECOFF kernel and start it with the built-in ARCS firmware
  --prom <file>          boot a real IP20 boot PROM image instead
  --nvram <file>         256-byte NVRAM image (created/updated when the PROM saves settings)
  --disk <file>          SCSI hard disk image at ID 1 (use --scsi for other IDs)
  --cdrom <file>         SCSI CD-ROM image at ID 4
  --scsi <id>:<file>[:cdrom]  attach a SCSI disk (or CD-ROM) image at any ID
  --trace-scsi           log SCSI controller commands
  --memory <MB>          main memory size in megabytes (default 64)
  --arg <text>           extra argument passed to the kernel (repeatable)
  --env NAME=VALUE       set a firmware environment variable (repeatable)
  --instructions <n>     stop after n instructions (default: run until halted)
  --input <text>         type this text into the console (\\n for return) instead of the terminal
  --when <trigger>=<text>  type <text> once the console has printed <trigger> (repeatable, in order)
  --keyboard-at <n>=<text>  type <text> on the SGI keyboard after n million instructions (repeatable)
  --dump-memory <phys>:<bytes>:<file>  save physical memory when the run stops (hex address)
  --stop-on-exception <code>  stop at the first exception with this cause code taken outside the PROM (e.g. 2 = TLB load miss), printing the last instructions
  --dump-state          print CPU, interrupt, and timer state when the run stops
  --screenshot <file.png>  save the Entry graphics screen when the run stops
  --video                use the graphics screen as console (ConsoleOut=video(), ConsoleIn=keyboard())
  --window               show the graphics screen in a window (keys go to the SGI keyboard)
  --no-graphics          remove the Entry graphics board
  --trace-bus            log loads and stores no device answered
  --trace-firmware       log ARCS firmware calls
Press Ctrl-] to quit.
"""

var configuration = IndigoMachine.Configuration()
var instructionLimit: UInt64 = .max
var scriptedInput: String?
var screenshotPath: String?
var stopExceptionCode: UInt32?
var dumpsState = false
var memoryDumpRequests: [(address: UInt32, length: Int, path: String)] = []
var showsWindow = false
var scheduledKeyboardText: [(atInstruction: UInt64, text: String)] = []
var triggeredInputs: [(trigger: String, text: String)] = []
var commandLineArguments = Array(CommandLine.arguments.dropFirst())
while !commandLineArguments.isEmpty {
    let option = commandLineArguments.removeFirst()
    func nextValue() -> String {
        guard !commandLineArguments.isEmpty else { FileHandle.standardError.write("xiri: \(option) needs a value\n".data(using: .utf8)!); exit(2) }
        return commandLineArguments.removeFirst()
    }
    switch option {
    case "--kernel": configuration.kernelImagePath = nextValue()
    case "--prom": configuration.bootPROMImagePath = nextValue()
    case "--nvram": configuration.nonvolatileMemoryImagePath = nextValue()
    case "--disk": configuration.scsiDevices.append((1, nextValue(), .hardDisk))
    case "--cdrom": configuration.scsiDevices.append((4, nextValue(), .compactDiscReader))
    case "--scsi":
        let fields = nextValue().split(separator: ":").map(String.init)
        guard fields.count >= 2, let identifier = Int(fields[0]), (0...7).contains(identifier) else {
            FileHandle.standardError.write("xiri: --scsi expects <id>:<file>[:cdrom]\n".data(using: .utf8)!); exit(2)
        }
        configuration.scsiDevices.append((identifier, fields[1], fields.count > 2 && fields[2] == "cdrom" ? .compactDiscReader : .hardDisk))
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
        guard let separator = rule.firstIndex(of: "=") else { FileHandle.standardError.write("xiri: --when expects trigger=text\n".data(using: .utf8)!); exit(2) }
        triggeredInputs.append((String(rule[..<separator]), String(rule[rule.index(after: separator)...]).replacingOccurrences(of: "\\n", with: "\r")))
        if scriptedInput == nil { scriptedInput = "" }
    case "--dump-state": dumpsState = true
    case "--screenshot": screenshotPath = nextValue()
    case "--stop-on-exception": stopExceptionCode = UInt32(nextValue())
    case "--dump-memory":
        let fields = nextValue().split(separator: ":", maxSplits: 2).map(String.init)
        guard fields.count == 3, let address = UInt32(fields[0].replacingOccurrences(of: "0x", with: ""), radix: 16), let length = Int(fields[1]) else {
            FileHandle.standardError.write("xiri: --dump-memory expects <hex address>:<bytes>:<file>\n".data(using: .utf8)!); exit(2)
        }
        memoryDumpRequests.append((address, length, fields[2]))
    case "--keyboard-at":
        let rule = nextValue()
        guard let separator = rule.firstIndex(of: "="), let millions = UInt64(rule[..<separator]) else {
            FileHandle.standardError.write("xiri: --keyboard-at expects <millions>=<text>\n".data(using: .utf8)!); exit(2)
        }
        scheduledKeyboardText.append((millions * 1_000_000, String(rule[rule.index(after: separator)...]).replacingOccurrences(of: "\\n", with: "\r")))
    case "--video":
        configuration.environmentVariables.removeAll { $0.name == "ConsoleOut" || $0.name == "ConsoleIn" }
        configuration.environmentVariables.append(("ConsoleOut", "video()"))
        configuration.environmentVariables.append(("ConsoleIn", "keyboard()"))
    case "--window": showsWindow = true
    case "--no-graphics": configuration.hasEntryGraphics = false
    case "--trace-bus": configuration.tracesUnclaimedBusAccesses = true
    case "--trace-firmware": configuration.tracesFirmwareCalls = true
    case "-h", "--help": print(usageText); exit(0)
    default:
        FileHandle.standardError.write("xiri: unknown option \(option)\n\(usageText)\n".data(using: .utf8)!)
        exit(2)
    }
}

let machine: IndigoMachine
do {
    machine = try IndigoMachine(configuration: configuration)
} catch {
    FileHandle.standardError.write("xiri: \(error)\n".data(using: .utf8)!)
    exit(1)
}
let standardOutput = FileHandle.standardOutput
var pendingOutput = [UInt8]()
var recentConsoleText = [UInt8]()
machine.consoleSerialChannel.transmittedByteHandler = { byte in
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
        standardOutput.write(Data(pendingOutput)); pendingOutput.removeAll(keepingCapacity: true)
    }
}
func flushConsoleOutput() {
    if !pendingOutput.isEmpty { standardOutput.write(Data(pendingOutput)); pendingOutput.removeAll(keepingCapacity: true) }
}

do {
    try machine.powerOn()
} catch {
    FileHandle.standardError.write("xiri: \(error)\n".data(using: .utf8)!)
    exit(1)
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
let standardInputIsTerminal = isatty(STDIN_FILENO) != 0 && scriptedInput == nil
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

func runEmulationAndReport() {
    let startTime = Date()
    var executedSoFar: UInt64 = 0
    while executedSoFar < instructionLimit {
        let chunk = min(UInt64(1_000_000), instructionLimit - executedSoFar)
        let stillRunning = machine.run(instructionCount: chunk)
        while let next = scheduledKeyboardText.first, machine.processor.executedInstructionCount >= next.atInstruction {
            for character in next.text.utf8 { machine.keyboard.typeCharacter(character) }
            scheduledKeyboardText.removeFirst()
        }
        executedSoFar += chunk
        flushConsoleOutput()
        if !stillRunning { break }
    }
    flushConsoleOutput()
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
        FileHandle.standardError.write(report.data(using: .utf8)!)
    }
    for request in memoryDumpRequests {
        let bytes = machine.physicalAddressSpace.copyFromPhysicalMemory(physicalAddress: request.address, byteCount: request.length)
        FileManager.default.createFile(atPath: request.path, contents: Data(bytes))
    }
    if let path = screenshotPath {
        if !ScreenshotWriter.writePortableNetworkGraphic(machine.entryGraphics, to: path) {
            FileHandle.standardError.write("xiri: could not write \(path)\n".data(using: .utf8)!)
        }
    }
    let elapsedSeconds = Date().timeIntervalSince(startTime)
    let millionsPerSecond = Double(machine.processor.executedInstructionCount) / max(elapsedSeconds, 0.001) / 1e6
    let reason = machine.stopReason ?? "instruction limit reached"
    FileHandle.standardError.write(String(format: "\r\nxiri: stopped (%@) after %llu instructions, %.1f MIPS, PC 0x%08x\r\n",
                                          reason, machine.processor.executedInstructionCount, millionsPerSecond, machine.processor.programCounter).data(using: .utf8)!)
}

if showsWindow {
    DisplayWindowApplication.run(machine: machine, emulationLoop: runEmulationAndReport)
}
runEmulationAndReport()
exit(0)
