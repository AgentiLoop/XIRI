import XCTest
@testable import XIRI

/// The fast loop against the exact way, on programs made at random.
/// Tests/ProcessorComparison does the same with IRIX.
final class MIPSFastExecutionTests: XCTestCase {
    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }
    }
    private var random = Generator(state: 5)

    /// A device whose registers count how often they are used.
    private final class Counter: MemoryMappedDevice {
        var uses: UInt64 = 0
        func readRegister(offset: UInt32, byteCount: Int) -> UInt64? { uses += 1; return uses }
        func writeRegister(offset: UInt32, byteCount: Int, value: UInt64) -> Bool { uses += value & 7; return true }
    }

    private func makeProcessors() -> (fast: MIPSProcessor, exact: MIPSProcessor) {
        func make() -> MIPSProcessor {
            let space = PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20)
            space.attachDevice(Counter(), physicalStart: 0x1f00_0000, length: 0x1000, name: "counter")
            let processor = MIPSProcessor(physicalAddressSpace: space)
            processor.cp0Status = 0x3000_0000
            return processor
        }
        let pair = (make(), make())
        pair.1.executesExactly = true
        return pair
    }

    private func values(_ p: MIPSProcessor) -> [UInt64] {
        var v = (0..<32).map { p.generalRegisters[$0] } + (0..<32).map { p.floatingPointRegisters[$0] }
        v += [p.multiplyDivideHigh, p.multiplyDivideLow, UInt64(p.programCounter), UInt64(p.nextProgramCounter), p.nextInstructionIsInDelaySlot ? 1 : 0,
              UInt64(p.currentInstructionAddress), p.currentInstructionIsInDelaySlot ? 1 : 0, p.loadLinkedBit ? 1 : 0,
              UInt64(p.floatingPointControlStatus), p.executedInstructionCount, p.countRegisterHalfCycleToggle ? 1 : 0]
        return v + (0..<32).map { p.readCoprocessorZeroRegister64($0) }
    }

    private func randomInstruction() -> UInt32 {
        func number(_ range: ClosedRange<UInt32>) -> UInt32 { UInt32.random(in: range, using: &random) }
        let s = number(0...31) << 21, t = number(0...31) << 16, d = number(0...31) << 11, shift = number(0...31) << 6
        // Registers 28 and 29 point into memory and are seldom written.
        let base = [28, 29, 28, 29, number(0...31)][Int(number(0...4))] << 21
        switch number(0...19) {
        case 0...5: return s | t | d | shift | number(0...63)
        case 6, 7: return number(8...15) << 26 | s | t | number(0...0xffff)
        case 8: return number(0x18...0x19) << 26 | s | t | number(0...0xffff)
        case 9...13:
            let opcode = [0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x2b, 0x2e, 0x1a, 0x1b, 0x2c, 0x2d,
                          0x30, 0x31, 0x35, 0x37, 0x38, 0x39, 0x3d, 0x3f][Int(number(0...24))] as UInt32
            let alignment: UInt32 = number(0...9) == 0 ? 1 : 8
            return opcode << 26 | base | t | number(0...0x7ff) / alignment * alignment
        case 14, 15:
            // Short branches, forwards mostly.
            let offset = UInt32(UInt16(bitPattern: Int16(number(0...12)) - 3))
            return [4, 5, 6, 7, 0x14, 0x15, 0x16, 0x17][Int(number(0...7))] << 26 | s | t | offset
        case 16: return 1 << 26 | s | number(0...31) << 16 | number(1...8)
        case 17: return 0x11 << 26 | [0, 1, 2, 4, 5, 6, 8, 16, 17, 20, 21][Int(number(0...10))] << 21 | t | d | shift | number(0...63)
        case 18: return 0x10 << 26 | [0, 1, 4][Int(number(0...2))] << 21 | t | [0, 1, 4, 8, 9, 13, 14, 15][Int(number(0...7))] << 11
        default: return number(0...0xffff_ffff)
        }
    }

    func testRandomProgramsDoTheSame() {
        for round in 0..<400 {
            let (fast, exact) = makeProcessors()
            // Every exception comes back into the program.
            let codeStart: UInt32 = 0x8801_0000, codeLength = 0x1800 / 4, dataStart: UInt32 = 0x8802_0000
            var code = (0..<codeLength).map { _ in randomInstruction() }
            code[codeLength - 2] = 0x0800_0000 | (codeStart >> 2) & 0x03ff_ffff    // Back to the start.
            code[codeLength - 1] = 0
            let status = round % 5 == 4 ? 0x3400_0401 : 0x3000_0000 as UInt32, compare = UInt32.random(in: 0...3000, using: &random)
            let registers = (0..<32).map { _ in random.next() >> UInt64.random(in: 0...63, using: &random) }
            for p in [fast, exact] {
                for (index, word) in code.enumerated() { try! p.physicalAddressSpace.writeWord(0x0801_0000 + UInt32(index) * 4, word) }
                for vector in [0x000, 0x080, 0x180] as [UInt32] {
                    // Skip the instruction: k0 = EPC + 8, and return.
                    for (index, word) in [0x401a_7000, 0x275a_0008, 0x409a_7000, 0x4200_0018].enumerated() as EnumeratedSequence<[UInt32]> {
                        try! p.physicalAddressSpace.writeWord(0x0800_0000 + vector + UInt32(index) * 4, word)
                    }
                }
                for index in 1..<32 { p.generalRegisters[index] = registers[index] }
                p.generalRegisters[28] = MIPSProcessor.signExtendWord(dataStart)
                p.generalRegisters[29] = MIPSProcessor.signExtendWord(round % 7 == 6 ? 0xbf00_0000 : dataStart + 0xc00)
                p.cp0Status = status
                p.cp0Compare = compare
                p.jump(to: codeStart)
            }
            for step in 0..<12 {
                let length = Int.random(in: 1...700, using: &random)
                fast.executeInstructions(length)
                exact.executeInstructions(length)
                let one = values(fast), two = values(exact)
                XCTAssertEqual(one, two, "round \(round) step \(step)")
                guard one == two else { return }
            }
            XCTAssertEqual(memcmp(fast.physicalAddressSpace.mainMemoryBytes, exact.physicalAddressSpace.mainMemoryBytes, 4 << 20), 0, "round \(round)")
        }
    }

    // MARK: Pages

    private func load(_ code: [UInt32], at address: UInt32, into p: MIPSProcessor) {
        for (index, word) in code.enumerated() { try! p.physicalAddressSpace.writeWord(address & 0x1fff_ffff + UInt32(index) * 4, word) }
    }

    func testNewTranslationIsSeenAtOnce() {
        let (p, _) = makeProcessors()
        // lw t0, 0(a0); tlbwi with another page frame; lw t1, 0(a0)
        load([0x8c88_0000, 0x4085_1000, 0x4200_0002, 0x8c89_0000], at: 0x0801_0000, into: p)
        try! p.physicalAddressSpace.writeWord(0x0802_0000, 111)
        try! p.physicalAddressSpace.writeWord(0x0803_0000, 222)
        p.cp0EntryHigh = 0x4000_0000
        p.cp0EntryLow0 = UInt64(0x0802_0000 >> 6 | 7)
        p.cp0EntryLow1 = 1
        p.writeTranslationEntry(at: 0)
        p.generalRegisters[4] = 0x4000_0000
        p.generalRegisters[5] = UInt64(0x0803_0000 >> 6 | 7)
        p.jump(to: 0x8801_0000)
        p.executeInstructions(4)
        XCTAssertEqual([p.generalRegisters[8], p.generalRegisters[9]], [111, 222])
    }

    func testUserModeCannotUseThePagesOfTheKernel() {
        let (p, _) = makeProcessors()
        load([0x8c88_0000, 0x4200_0018, 0], at: 0x0801_0000, into: p)       // Kernel: lw, eret to 0x40000000.
        load([0x8c89_0000], at: 0x0802_0000, into: p)
        p.cp0EntryHigh = 0x4000_0000
        p.cp0EntryLow0 = UInt64(0x0802_0000 >> 6 | 7)
        p.cp0EntryLow1 = 1
        p.writeTranslationEntry(at: 0)
        p.generalRegisters[4] = MIPSProcessor.signExtendWord(0x8803_0000)
        p.cp0ExceptionProgramCounter = 0x4000_0000
        p.cp0Status = 0x12
        p.jump(to: 0x8801_0000)
        p.executeInstructions(3)
        XCTAssertEqual(p.cp0Cause >> 2 & 31, MIPSExceptionCode.addressErrorOnLoad.rawValue)
        XCTAssertEqual(p.programCounter, 0x8000_0180)
    }

    func testFirstStoreToACleanPageIsReported() {
        let (p, _) = makeProcessors()
        load([0x8c88_0000, 0xac88_0000], at: 0x0801_0000, into: p)
        p.cp0EntryHigh = 0x4000_0000
        p.cp0EntryLow0 = UInt64(0x0802_0000 >> 6 | 3)
        p.cp0EntryLow1 = 1
        p.writeTranslationEntry(at: 0)
        p.generalRegisters[4] = 0x4000_0000
        p.jump(to: 0x8801_0000)
        p.executeInstructions(2)
        XCTAssertEqual(p.cp0Cause >> 2 & 31, MIPSExceptionCode.translationModified.rawValue)
    }

    func testJumpToAnOddAddressInTheFirstPageIsAnAddressError() {
        for address in [0xd5, 1, 2, 3] as [UInt32] {
            let (fast, exact) = makeProcessors()
            for p in [fast, exact] { p.jump(to: address); p.executeInstructions(1) }
            XCTAssertEqual(values(fast), values(exact))
            XCTAssertEqual(fast.cp0Cause >> 2 & 31, MIPSExceptionCode.addressErrorOnLoad.rawValue)
        }
    }

    // MARK: Waiting

    /// IRIX's idle loop in short: wait until a word in memory is 0.
    func testIdleLoopEndsWhereItWouldAndTimeGoesOn() {
        let code: [UInt32] = [0x8c88_0000, 0x1500_fffe, 0, 0x2409_0007]
        for compare in [40_000, 700_001] as [UInt32] {
            let (fast, exact) = makeProcessors()
            for p in [fast, exact] {
                load(code, at: 0x0801_0000, into: p)
                try! p.physicalAddressSpace.writeWord(0x0802_0000, 1)
                p.generalRegisters[4] = MIPSProcessor.signExtendWord(0x8802_0000)
                p.cp0Status = 0x3000_8001       // The timer interrupts it.
                p.cp0Compare = compare
                p.jump(to: 0x8801_0000)
            }
            for slice in 0..<200 {
                if slice == 150 { for p in [fast, exact] { try! p.physicalAddressSpace.writeWord(0x0802_0000, 0) } }
                fast.executeInstructions(1000)
                exact.executeInstructions(1000)
                XCTAssertEqual(values(fast), values(exact), "slice \(slice)")
            }
            XCTAssertEqual(fast.executedInstructionCount, 200_000)
            // The timer's exceptions stay in their handler here, so only the first may cut the waiting short.
            XCTAssertLessThanOrEqual(fast.idleInstructionCount, 150_000)
            if compare == 700_001 { XCTAssertGreaterThan(fast.idleInstructionCount, 140_000) }
            XCTAssertEqual(exact.idleInstructionCount, 0)
        }
    }

    /// BGTZ to itself with the count in its delay slot: two instructions a
    /// round and, while it goes on, the two cycles the R4000 loses.
    func testCountdownLoopTakesTheCyclesOfTheR4000() {
        let words: [UInt32] = [encodeImmediate(0x09, 0, 8, 512), encodeImmediate(0x07, 8, 0, -1), encodeImmediate(0x09, 8, 8, -1)]
        for compare in [UInt32(0), 1, 2, 500, 501, 1025, 1026] {
            let pair = makeProcessors()
            for processor in [pair.fast, pair.exact] {
                for (index, word) in words.enumerated() { try! processor.physicalAddressSpace.writeWord(0x0802_0000 + UInt32(index * 4), word) }
                processor.cp0Compare = compare
                processor.jump(to: 0x8802_0000)
                processor.executeInstructions(1 + 513 * 2)
                XCTAssertEqual(processor.executedInstructionCount, 1 + 513 * 2 + 512 * 2)
                XCTAssertEqual(processor.programCounter, 0x8802_000c)
                XCTAssertEqual(processor.cp0Cause & 0x8000 != 0, (1...1026).contains(compare), "Compare \(compare)")
            }
            XCTAssertEqual(values(pair.fast), values(pair.exact), "Compare \(compare)")
        }
    }
}
