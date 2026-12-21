// Isolated IP20 -005 HQ2 uploader replay; no PROM or microcode distributed.
// Build after swift build -c release:
// swiftc -I .build/release -I .build/release/Modules Tests/XS24Probe/replay_hq2.swift \
//   .build/release/libXIRI.a -o /tmp/xiri-replay-hq2
// Run: /tmp/xiri-replay-hq2 indigo_r4400/ip20prom.070-8116-005.bin
// Synthetic records exercise storage only. The loop entry skips the routine's
// unsupported control setup explicitly; the full-entry case must stop there.
import Foundation
import XIRI

func require(_ condition: Bool, _ message: String) {
    if !condition {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

struct Record {
    let index: UInt16
    let value: UInt32
}

struct Access: Equatable {
    let offset: UInt32
    let width: Int
    let value: UInt64?
    let write: Bool
    let handled: Bool
}

require(CommandLine.arguments.count == 2, "supply the local IP20 -005 PROM path")
let image = IndigoMachine.bigEndianBootPROMImage(Array(try Data(contentsOf:
    URL(fileURLWithPath: CommandLine.arguments[1]))))
require(image.count >= 0x120a0, "PROM too short")
func word(_ offset: Int) -> UInt32 {
    image[offset..<(offset + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
}
// Layout anchors, not a complete ROM identity check.
for (offset, expected): (Int, UInt32) in [(0x11f78, 0x94ae0000), (0x11fbc, 0xac2fa000),
    (0x11fc0, 0x8cb8000c), (0x1200c, 0xac2d0000), (0x1205c, 0x8def0000),
    (0x12098, 0x03e00008)] {
    require(word(offset) == expected, "PROM does not match inspected uploader anchors")
}

// This recorder is intentionally NOT ExpressGraphics. It only observes the
// setup prefix and cannot continue into upload, execution or rendering.
final class SetupRecorder: MemoryMappedDevice {
    var writes: [Access] = []
    var unexpectedAccess = false
    let rejectAt: Int?

    init(rejectAt: Int?) { self.rejectAt = rejectAt }

    func readRegister(offset: UInt32, byteCount: Int) -> UInt64? {
        unexpectedAccess = true
        return nil
    }

    func writeRegister(offset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        guard byteCount == 4, writes.count < 16,
              offset == 0x6a000 + UInt32(writes.count) * 4 else {
            unexpectedAccess = true
            return false
        }
        let accepted = writes.count != rejectAt
        writes.append(Access(offset: offset, width: byteCount,
                             value: UInt64(UInt32(truncatingIfNeeded: value)),
                             write: true, handled: accepted))
        return accepted
    }
}

func replaySetup(_ name: String, values: [UInt32], rejectAt: Int? = nil,
                 validHeader: Bool = true) throws {
    require(values.count == 16, "setup needs exactly sixteen synthetic words")
    let memory = PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20)
    memory.installBootPROMImage(image)
    let recorder = SetupRecorder(rejectAt: rejectAt)
    memory.attachDevice(recorder, physicalStart: 0x1f000000, length: 0x00400000,
                        name: "setup trace only; no device effects")
    let cpu = MIPSProcessor(physicalAddressSpace: memory)
    cpu.cp0Status = 0
    try memory.writeHalfword(0x08001000, validHeader ? 0x965e : 0)
    for (i, value) in values.enumerated() {
        try memory.writeWord(0x080010fc + UInt32(i) * 4, value)
    }
    cpu.writeGeneralRegister(4, 0xffffffffbf000000)
    cpu.writeGeneralRegister(5, 0xffffffffa8001000)
    cpu.writeGeneralRegister(29, 0xffffffffa8030000)
    cpu.writeGeneralRegister(31, 0xffffffffa8020000)
    cpu.jump(to: 0xbfc11f78)
    var faultCount = 0
    var faultPC: UInt32 = 0
    memory.busFaultObserver = { _ in faultCount += 1 }
    while cpu.programCounter != 0xbfc11fc0 && cpu.programCounter != 0xa8020000 &&
          cpu.executedInstructionCount < 200 {
        require((0xbfc11f78..<0xbfc11fc0).contains(cpu.programCounter), "setup escaped prefix")
        let pc = cpu.programCounter
        cpu.executeInstructions(1)
        if faultCount != 0 {
            faultPC = pc
            break
        }
        require(cpu.cp0Cause == 0 && !recorder.unexpectedAccess, "unexpected setup access/exception")
    }
    let count = validHeader ? (rejectAt.map { $0 + 1 } ?? 16) : 0
    let expected = (0..<count).map {
        Access(offset: 0x6a000 + UInt32($0) * 4, width: 4, value: UInt64(values[$0]),
               write: true, handled: $0 != rejectAt)
    }
    require(recorder.writes == expected, "\(name): setup order/data mismatch")
    require(!recorder.unexpectedAccess && cpu.cp0Cause == 0, "\(name): unexpected access/exception")
    require(cpu.readGeneralRegister(29) == 0xffffffffa8030000, "setup changed stack")
    if validHeader && rejectAt != nil {
        require(faultCount == 1 && faultPC == 0xbfc11fbc, "setup did not stop at rejected store")
    } else {
        require(faultCount == 0, "unexpected setup fault")
        require(cpu.programCounter == (validHeader ? 0xbfc11fc0 : 0xa8020000),
                "setup failed to reach boundary")
        if !validHeader { require(cpu.readGeneralRegister(2) == 0, "invalid header returned success") }
    }
    // Independently send every requested write through the production bus.
    // Reject all sixteen, preserve existing microcode and never fake readback.
    let graphics = ExpressGraphics()
    let productionBus = PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20)
    productionBus.attachDevice(graphics, physicalStart: 0x1f000000, length: 0x00400000,
                               name: "unchanged production control rejection")
    try productionBus.writeWord(0x1f060000, 0x89abcdef)
    var rejected = 0
    var observed = 0
    productionBus.busFaultObserver = { _ in rejected += 1 }
    graphics.registerAccessHandler = {
        require(!$0.handled && $0.wasWrite && $0.byteCount == 4, "production accepted setup")
        observed += 1
    }
    for (i, value) in values.enumerated() {
        try productionBus.writeWord(0x1f06a000 + UInt32(i) * 4, value)
    }
    require(rejected == 16 && observed == 16, "missing production setup rejection")
    graphics.registerAccessHandler = nil
    for i: UInt32 in 0..<16 {
        require(graphics.readRegister(offset: 0x6a000 + i * 4, byteCount: 4) == nil,
                "production fabricated setup readback")
    }
    require(try productionBus.readWord(0x1f060000) == 0x89abcdef, "setup changed microcode")
    print("PASS setup \(name): writes=\(count) instructions=\(cpu.executedInstructionCount); trace only")
}

let setupValues = (0..<16).map { UInt32(0x80000001) ^ (UInt32($0) &* 0x01020304) }
try replaySetup("distinct-high-bit-words", values: setupValues)
try replaySetup("zero-words", values: Array(repeating: 0, count: 16))
try replaySetup("all-one-words", values: Array(repeating: .max, count: 16))
try replaySetup("invalid-header", values: setupValues, validHeader: false)
for i in 0..<16 { try replaySetup("reject-\(i)", values: setupValues, rejectAt: i) }

func replay(_ name: String, records: [Record], strideField: UInt16 = 2,
            fullEntry: Bool = false, validHeader: Bool = true,
            corruptReadback: Bool = false, expectedFault: UInt32? = nil) throws {
    let memory = PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20)
    memory.installBootPROMImage(image)
    let graphics = ExpressGraphics()
    memory.attachDevice(graphics, physicalStart: 0x1f000000, length: 0x00400000,
                        name: "production HQ2 storage, unsupported controls unchanged")
    let cpu = MIPSProcessor(physicalAddressSpace: memory)
    cpu.cp0Status = 0
    let base: UInt32 = 0x08001000
    let table: UInt32 = 0x200
    // Observed fields: magic +0, relative record table +0xc, stride parameter
    // +0xf8; each record has an index +0 and payload halfwords +4,+6.
    // Stride is (signed parameter + 6) rounded down to an even byte count.
    let stride = (UInt32(strideField) + 6) & ~UInt32(1)
    require(stride >= 8 && strideField < 0x8000, "unsupported synthetic stride")
    try memory.writeHalfword(base, validHeader ? 0x965e : 0)
    try memory.writeWord(base + 0xc, table)
    try memory.writeHalfword(base + 0xf8, strideField)
    for i: UInt32 in 0..<16 {
        try memory.writeWord(base + 0xfc + i * 4, 0x13570000 | i)
    }
    for (i, record) in records.enumerated() {
        let address = base + table + UInt32(i) * stride
        try memory.writeHalfword(address, record.index)
        try memory.writeHalfword(address + 2, 0x5a5a) // Ignored synthetic padding.
        try memory.writeHalfword(address + 4, UInt16(truncatingIfNeeded: record.value >> 16))
        try memory.writeHalfword(address + 6, UInt16(truncatingIfNeeded: record.value))
    }
    try memory.writeHalfword(base + table + UInt32(records.count) * stride, 0xffff)
    cpu.writeGeneralRegister(4, 0xffffffffbf000000)
    cpu.writeGeneralRegister(5, 0xffffffffa8001000)
    cpu.writeGeneralRegister(29, 0xffffffffa8030000)
    cpu.writeGeneralRegister(31, 0xffffffffa8020000)
    cpu.jump(to: fullEntry ? 0xbfc11f78 : 0xbfc11fc0)
    var accesses: [Access] = []
    graphics.registerAccessHandler = {
        accesses.append(Access(offset: $0.offset, width: $0.byteCount, value: $0.value,
                               write: $0.wasWrite, handled: $0.handled))
    }
    var faults: [PhysicalBusFault] = []
    memory.busFaultObserver = { faults.append($0) }
    var faultPC: UInt32 = 0
    var corrupted = false
    while cpu.programCounter != 0xa8020000 && cpu.executedInstructionCount < 600000 {
        require((0xbfc11f78..<0xbfc120a0).contains(cpu.programCounter), "\(name): escaped routine")
        if corruptReadback && !corrupted && cpu.programCounter == 0xbfc1202c {
            // A deliberate host-side fault injection between upload and verify.
            let record = records[0]
            graphics.registerAccessHandler = nil
            require(graphics.writeRegister(offset: 0x60000 + UInt32(record.index) * 4,
                                           byteCount: 4, value: UInt64(record.value ^ 1)),
                    "fault injection rejected")
            graphics.registerAccessHandler = {
                accesses.append(Access(offset: $0.offset, width: $0.byteCount, value: $0.value,
                                       write: $0.wasWrite, handled: $0.handled))
            }
            corrupted = true
        }
        let pc = cpu.programCounter
        cpu.executeInstructions(1)
        if !faults.isEmpty {
            faultPC = pc
            break // Unsupported posted stores must not be silently continued.
        }
        require(cpu.cp0Cause == 0, "\(name): CPU exception")
    }
    if let expectedFault {
        require(faults.count == 1 && accesses.count == 1, "\(name): unexpected fault/access count")
        require(accesses[0] == Access(offset: expectedFault, width: 4,
            value: fullEntry ? 0x13570000 : UInt64(records[0].value), write: true, handled: false),
            "\(name): wrong unsupported access")
        require(faultPC == (fullEntry ? 0xbfc11fbc : 0xbfc1200c), "\(name): wrong fault PC")
        require(cpu.cp0Cause == 0, "\(name): posted write unexpectedly raised CPU exception")
        graphics.registerAccessHandler = nil
        for i: UInt32 in 0..<8192 {
            require(graphics.readRegister(offset: 0x60000 + i * 4, byteCount: 4) == 0,
                    "\(name): unsupported write altered HQ2 storage")
        }
        print(String(format: "PASS %@: stopped at unsupported W4 offset=%08x PC=%08x", name, expectedFault, faultPC))
        return
    }
    require(faults.isEmpty && cpu.programCounter == 0xa8020000, "\(name): fault or budget exhausted")
    require(cpu.readGeneralRegister(29) == 0xffffffffa8030000, "\(name): stack changed")
    var expected: [Access] = []
    var final = [UInt32](repeating: 0, count: 8192)
    var mismatches: UInt64 = 0
    if validHeader {
        for record in records {
            final[Int(record.index)] = record.value
            expected.append(Access(offset: 0x60000 + UInt32(record.index) * 4, width: 4,
                                   value: UInt64(record.value), write: true, handled: true))
        }
        if corruptReadback { final[Int(records[0].index)] ^= 1 }
        for record in records {
            let value = final[Int(record.index)]
            if value != record.value { mismatches += 1 }
            expected.append(Access(offset: 0x60000 + UInt32(record.index) * 4, width: 4,
                                   value: UInt64(value), write: false, handled: true))
        }
    }
    require(accesses == expected, "\(name): upload/readback access sequence differs")
    let success = validHeader && mismatches == 0
    require(cpu.readGeneralRegister(2) == (success ? 1 : 0), "\(name): wrong return value")
    if validHeader { require(cpu.readGeneralRegister(7) == mismatches, "\(name): wrong mismatch count") }
    require(corrupted == corruptReadback, "\(name): fault injection not reached")
    graphics.registerAccessHandler = nil
    for i in 0..<8192 {
        require(graphics.readRegister(offset: 0x60000 + UInt32(i) * 4, byteCount: 4) == UInt64(final[i]),
                "\(name): final storage/sentinel mismatch at \(i)")
    }
    print("PASS \(name): records=\(records.count) instructions=\(cpu.executedInstructionCount) mismatches=\(mismatches) return=\(cpu.readGeneralRegister(2))")
}

try replay("empty", records: [])
try replay("single", records: [Record(index: 0, value: 0x89abcdef)])
let sparse = [Record(index: 8191, value: 0xffffffff), Record(index: 17, value: 0x80000000),
              Record(index: 0, value: 0), Record(index: 4096, value: 0x12345678)]
try replay("sparse-boundaries", records: sparse)
try replay("odd-stride-field", records: sparse, strideField: 3)
try replay("padded-records", records: sparse, strideField: 6)
try replay("all-words", records: (0..<8192).map {
    Record(index: UInt16($0), value: 0xa5000000 ^ (UInt32($0) &* 0x01010101))
})
try replay("duplicate-index-mismatch", records: [Record(index: 17, value: 1), Record(index: 17, value: 2)])
try replay("injected-readback-mismatch", records: sparse, corruptReadback: true)
try replay("invalid-header", records: sparse, fullEntry: true, validHeader: false)
try replay("full-entry-control-rejection", records: sparse, fullEntry: true, expectedFault: 0x6a000)
try replay("GE7-boundary-rejection", records: [Record(index: 8192, value: 0x12345678)], expectedFault: 0x68000)
print("Eleven isolated uploader cases passed; no control effects, HQ2 execution or boot validated.")
