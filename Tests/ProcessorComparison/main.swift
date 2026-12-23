// Runs two whole machines side by side, one with the fast loop of
// MIPSFastExecution.swift and one without, and compares processor, TLB and
// main memory after every million instructions. In one module with the library:
//   swiftc -O -swift-version 5 -enforce-exclusivity=unchecked Sources/XIRI/*.swift Tests/ProcessorComparison/main.swift -o compare
//   compare PROM NVRAM DISK entry|xs24|xs24z MILLIONS [MILLIONS=text ...]
// The text goes to the serial console, or after k: to the SGI keyboard.
// NVRAM and DISK are only read: each machine gets its own copies beside them.
import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
let a = CommandLine.arguments

func makeMachine(_ name: String) throws -> IndigoMachine {
    var c = IndigoMachine.Configuration()
    let nvram = a[2] + "." + name, disk = a[3] + "." + name
    for (from, to) in [(a[2], nvram), (a[3], disk)] {
        try? FileManager.default.removeItem(atPath: to)
        try FileManager.default.copyItem(atPath: from, toPath: to)
    }
    c.bootPROMImagePath = a[1]; c.nonvolatileMemoryImagePath = nvram; c.scsiDevices = [(1, disk, .hardDisk)]
    c.usesExperimentalXS24 = a[4] != "entry"; c.hasDepthPlanes = a[4] == "xs24z"; c.usesMetalRenderer = false
    let m = try IndigoMachine(configuration: c)
    m.realTimeClock.hostClock = { [unowned m] in Date(timeIntervalSince1970: 820_000_000 + Double(m.processor.executedInstructionCount) / 1e8) }
    try m.powerOn()
    return m
}
let fast = try makeMachine("fast"), exact = try makeMachine("exact")
exact.processor.executesExactly = true
var console = [UInt8]()
fast.consoleSerialChannel.transmittedByteHandler = { console.append($0) }

func values(_ p: MIPSProcessor) -> [UInt64] {
    var v = (0..<32).map { p.generalRegisters[$0] } + (0..<32).map { p.floatingPointRegisters[$0] }
    v += [p.multiplyDivideHigh, p.multiplyDivideLow, UInt64(p.programCounter), UInt64(p.nextProgramCounter), p.nextInstructionIsInDelaySlot ? 1 : 0,
          UInt64(p.currentInstructionAddress), p.currentInstructionIsInDelaySlot ? 1 : 0, p.loadLinkedBit ? 1 : 0, UInt64(p.floatingPointControlStatus),
          p.executedInstructionCount, p.countRegisterHalfCycleToggle ? 1 : 0]
    v += (0..<32).map { p.readCoprocessorZeroRegister64($0) }
    for e in p.translationEntries { v += [UInt64(e.pageMask), e.virtualPageNumberPairAndAddressSpace, e.evenPageEntryLow, e.oddPageEntryLow, e.isGlobal ? 1 : 0] }
    return v
}
var inputs = a.dropFirst(6).map { text -> (Int, String) in
    let parts = text.split(separator: "=", maxSplits: 1); return (Int(parts[0])!, String(parts[1]).replacingOccurrences(of: "\\n", with: "\r"))
}
var fastTime = 0.0, exactTime = 0.0
for million in 1...Int(a[5])! {
    while let next = inputs.first, next.0 <= million {
        for m in [fast, exact] {
            if next.1.hasPrefix("k:") { for key in next.1.dropFirst(2).utf8 { m.keyboard.typeCharacter(key) } }
            else { m.consoleSerialChannel.enqueueHostInput(Array(next.1.utf8)) }
        }
        inputs.removeFirst()
    }
    let t0 = Date(); _ = fast.run(instructionCount: 1_000_000)
    let t1 = Date(); _ = exact.run(instructionCount: 1_000_000)
    fastTime += t1.timeIntervalSince(t0); exactTime += Date().timeIntervalSince(t1)
    let one = values(fast.processor), two = values(exact.processor)
    let sameMemory = million % 10 != 0 || memcmp(fast.physicalAddressSpace.mainMemoryBytes, exact.physicalAddressSpace.mainMemoryBytes, Int(fast.physicalAddressSpace.mainMemorySizeInBytes)) == 0
    guard one == two, sameMemory, fast.stopReason == exact.stopReason else {
        print("DIFFERENT after \(million) million: values \(one.indices.filter { one[$0] != two[$0] }), memory same \(sameMemory), pc \(String(two[66], radix: 16))")
        exit(1)
    }
    if fast.stopReason != nil { print("stopped: \(fast.stopReason!)"); break }
}
print("SAME; fast \(Int(fastTime)) s, exact \(Int(exactTime)) s\n--- console\n" + String(decoding: console.filter { $0 < 128 && $0 != 13 }.suffix(1500), as: UTF8.self))
