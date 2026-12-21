// Isolated local IP20 -005 PROM routine replay, not an emulated graphics device.
// Build after swift build -c release:
// swiftc -I .build/release -I .build/release/Modules Tests/XS24Probe/replay_clock.swift \
//   .build/release/libXIRI.a -o /tmp/xiri-replay-clock
// Run: /tmp/xiri-replay-clock indigo_r4400/ip20prom.070-8116-005.bin
// No PROM bytes are distributed here. Only the routine's requested writes are
// recorded. Its delay helper is intercepted; timing and hardware effects are
// NOT validated. Production ExpressGraphics continues rejecting these writes.

import Foundation
import XIRI

func require(_ condition: Bool, _ message: String) {
    if !condition {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

struct Write: Equatable {
    let offset: UInt32
    let value: UInt64
}

final class RecordingPorts: MemoryMappedDevice {
    var writes: [Write] = []
    var unexpectedAccess = false

    func readRegister(offset: UInt32, byteCount: Int) -> UInt64? {
        unexpectedAccess = true
        return nil
    }

    func writeRegister(offset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        guard byteCount == 1, [UInt32(0x6c000), 0x6c004, 0x6c020].contains(offset) else {
            unexpectedAccess = true
            return false
        }
        writes.append(Write(offset: offset, value: value))
        return true
    }
}

require(CommandLine.arguments.count == 2, "supply the local IP20 -005 PROM path")
let image = IndigoMachine.bigEndianBootPROMImage(Array(try Data(contentsOf:
    URL(fileURLWithPath: CommandLine.arguments[1]))))
require(image.count >= 0x508fb, "PROM too short for the inspected routine and tables")
func word(_ offset: Int) -> UInt32 {
    image[offset..<(offset + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
}
// Fail closed on a different routine layout; this is not a general PROM runner.
require(word(0x115a0) == 0x27bdffe8 && word(0x11664) == 0xa02dc000 &&
        word(0x11794) == 0x0ff0356f && word(0x117b8) == 0x03e00008,
        "PROM does not match inspected -005 routine anchors")

for revision: UInt8 in [3, 4] {
    for monitor: UInt8 in [0, 1, 6] {
        let memory = PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20)
        memory.installBootPROMImage(image)
        let ports = RecordingPorts()
        memory.attachDevice(ports, physicalStart: 0x1f000000, length: 0x00400000,
                            name: "write recorder (no hardware effects)")
        var busFault = false
        memory.busFaultObserver = { _ in busFault = true }
        let cpu = MIPSProcessor(physicalAddressSpace: memory)
        cpu.cp0Status = 0
        // Synthetic argument structure: routine reads monitor at +0x2d,
        // board revision at +0x2e. These are not full boot-state snapshots.
        try memory.writeByte(0x0800102d, monitor)
        try memory.writeByte(0x0800102e, revision)
        cpu.writeGeneralRegister(4, 0xffffffffbf000000)
        cpu.writeGeneralRegister(5, 0xffffffffa8001000)
        cpu.writeGeneralRegister(29, 0xffffffffa8030000)
        cpu.writeGeneralRegister(31, 0xffffffffa8002000)
        cpu.jump(to: 0xbfc115a0)
        var delays: [UInt64] = []
        while cpu.programCounter != 0xa8002000 && cpu.executedInstructionCount < 5000 {
            if cpu.programCounter == 0xbfc0d5bc {
                // Deliberately skip the delay helper, not any graphics code.
                delays.append(cpu.readGeneralRegister(4))
                cpu.jump(to: UInt32(truncatingIfNeeded: cpu.readGeneralRegister(31)))
                continue
            }
            require((0xbfc115a0..<0xbfc117c0).contains(cpu.programCounter),
                    "execution escaped inspected routine")
            cpu.executeInstructions(1)
            require(!busFault && !ports.unexpectedAccess && cpu.cp0Cause == 0,
                    "unexpected access or CPU exception")
        }
        require(cpu.programCounter == 0xa8002000, "5000-instruction budget exhausted")
        require(cpu.readGeneralRegister(29) == 0xffffffffa8030000, "stack not restored")
        var expected: [Write] = []
        if revision < 4 {
            if monitor != 6 {
                expected.append(Write(offset: 0x6c000, value: monitor == 1 ? 2 : 1))
            }
            expected.append(Write(offset: 0x6c004, value: 0))
            if monitor != 6 {
                for byte in image[0x508d8..<0x508e9] {
                    expected.append(Write(offset: 0x6c020, value: UInt64(byte)))
                }
            }
            expected.append(Write(offset: 0x6c004, value: 0x40))
        } else {
            expected.append(Write(offset: 0x6c000, value: 0x47))
            if monitor != 6 {
                let start = monitor == 1 ? 0x508ec : 0x508f4
                for byteIndex in 0..<7 {
                    for bit in 0..<8 {
                        let data = UInt64((image[start + byteIndex] >> bit) & 1)
                        let last: UInt64 = byteIndex == 6 && bit == 7 ? 2 : 0
                        expected.append(Write(offset: 0x6c020, value: data | last))
                    }
                }
            }
            expected.append(Write(offset: 0x6c004, value: 0))
            expected.append(Write(offset: 0x6c004, value: 1))
        }
        require(ports.writes == expected, "write sequence mismatch for revision \(revision), monitor \(monitor)")
        require(delays == (revision < 4 ? [] : [3]), "unexpected delay calls")
        print("PASS revision=\(revision) monitor=\(monitor) instructions=\(cpu.executedInstructionCount) writes=\(ports.writes.count) intercepted-delays=\(delays)")
        for write in ports.writes {
            print(String(format: "  W1 %08x %02llx", 0x1f000000 + write.offset, write.value))
        }
    }
}
print("Six isolated routine replays passed; no hardware effects or timing validated.")
