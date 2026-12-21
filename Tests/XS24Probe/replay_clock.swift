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
    let rejectAt: Int?

    init(rejectAt: Int? = nil) {
        self.rejectAt = rejectAt
    }


    func readRegister(offset: UInt32, byteCount: Int) -> UInt64? {
        unexpectedAccess = true
        return nil
    }

    func writeRegister(offset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        guard byteCount == 1, [UInt32(0x6c000), 0x6c004, 0x6c020].contains(offset) else {
            unexpectedAccess = true
            return false
        }
        let accepted = writes.count != rejectAt
        writes.append(Write(offset: offset, value: value))
        return accepted
    }
}
// Candidate interpretation only: ICS1562B datasheet, serial mapping pp. 11-14.
// https://media.digikey.com/pdf/Data%20Sheets/IDT/ICS1562B.pdf
// Matching a packet does not identify the XS24 chip or its board wiring.
struct ClockCandidate {
    let bits: UInt64

    init?(_ samples: [UInt64]) {
        guard samples.count == 56 else { return nil }
        var packed: UInt64 = 0
        for (index, sample) in samples.enumerated() {
            guard sample & ~UInt64(1) == (index == 55 ? 2 : 0) else { return nil }
            packed |= (sample & 1) << index
        }
        bits = packed
    }

    func field(_ first: Int, _ width: Int = 1) -> UInt64 {
        (bits >> (first - 1)) & ((UInt64(1) << width) - 1)
    }

    var m: UInt64 { field(33, 6) }
    var a: UInt64 { field(41, 4) }
    var referenceDivider: UInt64 { field(49, 7) + 1 }
    var feedbackDivider: UInt64 {
        ((m + 1) * (a == 0 ? 7 : 6) + a) * (field(40) == 0 ? 1 : 2)
    }
    var ordinaryPLL: Bool {
        // Report a ratio only for the internal-feedback, non-reset PLL path.
        field(5) == 0 && field(31) == 0 && field(45) == 0 &&
        field(6, 4) == 0 && field(11, 2) == 0 && field(13, 2) < 3 && a <= m
    }
    var report: String {
        let fields = "M=\(m) A=\(a) Rdiv=\(referenceDivider) double=\(field(40)) S=\(field(13, 2))"
        guard ordinaryPLL else { return fields + " ratio=uninterpreted" }
        let denominator = referenceDivider * (UInt64(1) << field(13, 2))
        return fields + " CLK/reference=\(feedbackDivider)/\(denominator)"
    }
}

func testClockCandidate() {
    func samples(_ bits: UInt64) -> [UInt64] {
        (0..<56).map { ((bits >> $0) & 1) | ($0 == 55 ? 2 : 0) }
    }
    // Synthetic inputs only; no PROM bytes or observed table constants.
    for bit in 0..<56 {
        let value = UInt64(1) << bit
        require(ClockCandidate(samples(value))?.bits == value, "candidate bit order")
    }
    let zero = samples(0)
    require(ClockCandidate(Array(zero.dropLast())) == nil, "short packet accepted")
    require(ClockCandidate(zero + [0]) == nil, "long packet accepted")
    for index in 0..<56 {
        var broken = zero
        broken[index] ^= 2
        require(ClockCandidate(broken) == nil, "incorrect latch position accepted")
        broken = zero
        broken[index] |= 4
        require(ClockCandidate(broken) == nil, "unknown sample bit accepted")
    }
    let base = UInt64(9) << 32 | UInt64(4) << 48
    let special = ClockCandidate(samples(base))!
    require(special.m == 9 && special.a == 0 && special.referenceDivider == 5 &&
            special.feedbackDivider == 70 && special.ordinaryPLL, "A=0 divider")
    let regular = ClockCandidate(samples(base | UInt64(3) << 40 | UInt64(1) << 12))!
    require(regular.feedbackDivider == 63 && regular.report.hasSuffix("63/10"), "PLL ratio")
    let doubled = ClockCandidate(samples(base | UInt64(1) << 39 | UInt64(2) << 12))!
    require(doubled.feedbackDivider == 140 && doubled.report.hasSuffix("140/20"), "double/post-scale")
    for bit in [5, 6, 7, 8, 9, 11, 12, 31, 45] {
        require(!ClockCandidate(samples(base | UInt64(1) << (bit - 1)))!.ordinaryPLL,
                "nonordinary mode reported as ordinary PLL")
    }
    require(!ClockCandidate(samples(base | UInt64(3) << 12))!.ordinaryPLL, "AUX mode")
    require(!ClockCandidate(samples(base | UInt64(10) << 40))!.ordinaryPLL, "A exceeds M")
    require(ClockCandidate(samples(UInt64(127) << 48))!.referenceDivider == 128, "R boundary")
    print("PASS synthetic clock-candidate decoder checks (not board validation)")
}

testClockCandidate()
if CommandLine.arguments.count == 2 && CommandLine.arguments[1] == "--self-test" {
    exit(0)
}
require(CommandLine.arguments.count == 2, "supply the local IP20 -005 PROM path or --self-test")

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

var rejectionCases = 0
for revision: UInt8 in [3, 4] {
    for monitor: UInt8 in [0, 1, 6] {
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
        // Baseline checkpoints are diagnostic comparisons, not hardware evidence.
        var checkpoints: [(pc: UInt32, instructions: UInt64, delays: [UInt64])] = []
        let rejectionPoints: [Int?] = [nil] + expected.indices.map { Optional($0) }
        for rejectAt in rejectionPoints {
            let memory = PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20)
            memory.installBootPROMImage(image)
            let ports = RecordingPorts(rejectAt: rejectAt)
            memory.attachDevice(ports, physicalStart: 0x1f000000, length: 0x00400000,
                                name: "write recorder (no hardware effects)")
            var faultCount = 0
            memory.busFaultObserver = { _ in faultCount += 1 }
            let cpu = MIPSProcessor(physicalAddressSpace: memory)
            cpu.cp0Status = 0
            // Synthetic arguments, not full boot-state snapshots.
            try memory.writeByte(0x0800102d, monitor)
            try memory.writeByte(0x0800102e, revision)
            cpu.writeGeneralRegister(4, 0xffffffffbf000000)
            cpu.writeGeneralRegister(5, 0xffffffffa8001000)
            cpu.writeGeneralRegister(29, 0xffffffffa8030000)
            cpu.writeGeneralRegister(31, 0xffffffffa8002000)
            cpu.jump(to: 0xbfc115a0)
            var delays: [UInt64] = []
            var faultPC: UInt32 = 0
            while cpu.programCounter != 0xa8002000 && cpu.executedInstructionCount < 5000 {
                if cpu.programCounter == 0xbfc0d5bc {
                    // Deliberately skip the delay helper, not any graphics code.
                    delays.append(cpu.readGeneralRegister(4))
                    cpu.jump(to: UInt32(truncatingIfNeeded: cpu.readGeneralRegister(31)))
                    continue
                }
                require((0xbfc115a0..<0xbfc117c0).contains(cpu.programCounter),
                        "execution escaped inspected routine")
                let pc = cpu.programCounter
                let count = ports.writes.count
                cpu.executeInstructions(1)
                if rejectAt == nil && ports.writes.count != count {
                    checkpoints.append((pc, UInt64(cpu.executedInstructionCount), delays))
                }
                if faultCount != 0 {
                    faultPC = pc
                    break
                }
                require(!ports.unexpectedAccess && cpu.cp0Cause == 0,
                        "unexpected access or CPU exception")
            }
            require(!ports.unexpectedAccess && cpu.cp0Cause == 0,
                    "unexpected access or CPU exception at stop")
            if let rejectAt {
                let checkpoint = checkpoints[rejectAt]
                require(faultCount == 1 && faultPC == checkpoint.pc,
                        "did not stop at rejected clock store")
                require(UInt64(cpu.executedInstructionCount) == checkpoint.instructions,
                        "executed beyond rejected clock store")
                require(ports.writes == Array(expected.prefix(rejectAt + 1)),
                        "rejected clock prefix mismatch")
                require(delays == checkpoint.delays, "delay calls crossed rejection boundary")
                rejectionCases += 1
                continue
            }
            require(faultCount == 0, "unexpected baseline bus fault")
            require(cpu.programCounter == 0xa8002000, "5000-instruction budget exhausted")
            require(cpu.readGeneralRegister(29) == 0xffffffffa8030000, "stack not restored")
            require(ports.writes == expected, "write sequence mismatch for revision \(revision), monitor \(monitor)")
            require(checkpoints.count == expected.count, "missing write checkpoints")
            require(delays == (revision < 4 ? [] : [3]), "unexpected delay calls")
            print("PASS revision=\(revision) monitor=\(monitor) instructions=\(cpu.executedInstructionCount) writes=\(ports.writes.count) intercepted-delays=\(delays)")
            if revision == 4 && monitor != 6 {
                let samples = ports.writes.filter { $0.offset == 0x6c020 }.map { $0.value }
                guard let candidate = ClockCandidate(samples) else {
                    require(false, "recorded serial packet does not match candidate framing")
                    exit(1)
                }
                print("  HYPOTHESIS ICS1562B-201: \(candidate.report); chip/wiring unverified")
            }
            for write in ports.writes {
                print(String(format: "  W1 %08x %02llx", 0x1f000000 + write.offset, write.value))
            }
        }
        print("PASS revision=\(revision) monitor=\(monitor) rejected each of \(expected.count) writes")
    }
}
print("Six isolated routine replays and \(rejectionCases) rejection cases passed; no hardware effects or timing validated.")
