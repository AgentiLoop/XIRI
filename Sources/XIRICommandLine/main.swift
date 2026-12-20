// main.swift — xiri command line: runs an emulated SGI Indigo (IP20) with
// serial port 1 connected to this terminal.

import Foundation
import XIRI

let usageText = """
usage: xiri [options]
  --kernel <file>        load an ELF or ECOFF kernel and start it with the built-in ARCS firmware
  --prom <file>          boot a real IP20 boot PROM image instead
  --memory <MB>          main memory size in megabytes (default 64)
  --arg <text>           extra argument passed to the kernel (repeatable)
  --env NAME=VALUE       set a firmware environment variable (repeatable)
  --instructions <n>     stop after n instructions (default: run until halted)
  --input <text>         type this text into the console (\\n for return) instead of the terminal
  --trace-bus            log loads and stores no device answered
  --trace-firmware       log ARCS firmware calls
Press Ctrl-] to quit.
"""

var configuration = IndigoMachine.Configuration()
var instructionLimit: UInt64 = .max
var scriptedInput: String?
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
    case "--memory": configuration.mainMemorySizeInMegabytes = UInt32(nextValue()) ?? 64
    case "--arg": configuration.kernelArguments.append(nextValue())
    case "--env":
        let assignment = nextValue()
        let parts = assignment.split(separator: "=", maxSplits: 1).map(String.init)
        configuration.environmentVariables.removeAll { $0.name == parts[0] }
        configuration.environmentVariables.append((parts[0], parts.count > 1 ? parts[1] : ""))
    case "--instructions": instructionLimit = UInt64(nextValue()) ?? .max
    case "--input": scriptedInput = nextValue().replacingOccurrences(of: "\\n", with: "\r")
    case "--trace-bus": configuration.tracesUnclaimedBusAccesses = true
    case "--trace-firmware": configuration.tracesFirmwareCalls = true
    case "-h", "--help": print(usageText); exit(0)
    default:
        FileHandle.standardError.write("xiri: unknown option \(option)\n\(usageText)\n".data(using: .utf8)!)
        exit(2)
    }
}

let machine = IndigoMachine(configuration: configuration)
let standardOutput = FileHandle.standardOutput
var pendingOutput = [UInt8]()
machine.consoleSerialChannel.transmittedByteHandler = { byte in
    pendingOutput.append(byte)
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

let startTime = Date()
var executedSoFar: UInt64 = 0
while executedSoFar < instructionLimit {
    let chunk = min(UInt64(1_000_000), instructionLimit - executedSoFar)
    let stillRunning = machine.run(instructionCount: chunk)
    executedSoFar += chunk
    flushConsoleOutput()
    if !stillRunning { break }
}
flushConsoleOutput()
let elapsedSeconds = Date().timeIntervalSince(startTime)
let millionsPerSecond = Double(machine.processor.executedInstructionCount) / max(elapsedSeconds, 0.001) / 1e6
let reason = machine.stopReason ?? "instruction limit reached"
FileHandle.standardError.write(String(format: "\r\nxiri: stopped (%@) after %llu instructions, %.1f MIPS, PC 0x%08x\r\n",
                                      reason, machine.processor.executedInstructionCount, millionsPerSecond, machine.processor.programCounter).data(using: .utf8)!)
exit(0)
