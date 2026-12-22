import XCTest
@testable import XIRI

final class MotorolaDSP56001Tests: XCTestCase {
    private typealias Register = MotorolaDSP56001.Register
    private typealias Status = MotorolaDSP56001.Status

    private final class Memory: MotorolaDSP56001.Board {
        var words = [Int: UInt32]()
        func readExternal(space: MotorolaDSP56001.Space, address: Int) -> UInt32 { words[address] ?? 0 }
        func writeExternal(space: MotorolaDSP56001.Space, address: Int, value: UInt32) { words[address] = value }
        func readParallelPort(offset: Int) -> UInt32 { 0 }
        func parallelPortChanged(offset: Int, value: UInt32) {}
    }
    private let memory = Memory()
    private var chip: MotorolaDSP56001!

    override func setUp() { chip = MotorolaDSP56001(board: memory) }

    /// Runs a program from P:$E000 to the jump to itself put after it.
    private func run(_ program: [UInt32], prepare: () -> Void = {}) {
        chip.reset()
        for (index, word) in (program + [0x0af080, 0xe000 + UInt32(program.count)]).enumerated() { memory.words[0xe000 + index] = word }
        chip.startInNormalExpandedMode()
        prepare()
        chip.run(clocks: 100_000)
        XCTAssertNil(chip.fault)
        XCTAssertTrue(chip.isIdle)
    }
    private func set(_ values: [(Int, UInt32)]) { for (code, value) in values { chip.writeRegister(code, value) } }
    private var flags: UInt32 { chip.readRegister(Register.sr) & 0x7f }

    func testMultiplicationIsFractionalAndRoundsToEven() {
        run([0x2000d0]) { self.set([(Register.x0, 0x400000), (Register.y0, 0xc00000)]) } // mpy y0,x0,a
        XCTAssertEqual(chip.readRegister(Register.a), 0xe00000)
        XCTAssertEqual(flags & Status.negative, Status.negative)
        run([0x200011]) { self.set([(Register.a, 0x100000), (Register.a0, 0x800000)]) } // rnd a
        XCTAssertEqual(chip.readRegister(Register.a1), 0x100000)
        run([0x200011]) { self.set([(Register.a, 0x100001), (Register.a0, 0x800000)]) }
        XCTAssertEqual(chip.readRegister(Register.a1), 0x100002)
    }

    func testCarryOverflowAndLimiting() {
        // add x0,a past full scale: the accumulator extends, a move limits.
        run([0x200040, 0x21c500]) { self.set([(Register.a, 0x7fffff), (Register.x0, 0x7fffff)]) } // add x0,a; move a,x1
        XCTAssertEqual(chip.readRegister(Register.a1), 0xfffffe)
        XCTAssertEqual(chip.readRegister(Register.a2), 0)
        XCTAssertEqual(chip.readRegister(Register.x1), 0x7fffff)
        XCTAssertEqual(flags & (Status.extended | Status.limited), Status.extended | Status.limited)
        // subl b,a where only the shift overflows 56 bits.
        run([0x200016]) { self.set([(Register.a2, 0x40), (Register.a1, 0), (Register.a0, 0), (Register.b, 0x400000)]) }
        XCTAssertEqual(flags & Status.overflow, Status.overflow)
        // cmp x0,a borrows and stores nothing; tfr leaves the flags alone.
        run([0x200045, 0x200051]) { self.set([(Register.a, 1), (Register.x0, 2), (Register.y0, 9)]) }
        XCTAssertEqual(flags & (Status.carry | Status.negative), Status.carry | Status.negative)
        XCTAssertEqual(chip.readRegister(Register.a), 9)
    }

    func testLoadsReplaceRegistersAfterTheArithmeticReadThem() {
        // add x0,a with x:(r0)+,x0: the old x0 is added.
        run([0x44d840]) {
            self.set([(Register.a, 0x10), (Register.x0, 0x20), (Register.r0, 5)])
            self.chip.writeWord(.x, 5, 0x30)
        }
        XCTAssertEqual(chip.readRegister(Register.a), 0x30)
        XCTAssertEqual(chip.readRegister(Register.x0), 0x30)
        XCTAssertEqual(chip.readRegister(Register.r0), 6)
    }

    func testNestedLoopsAndRepeat() {
        // clr a; do #3 { do #4 { add x0,a } add y0,a }; rep #5 add x0,a
        run([0x200013, 0x060380, 0xe006, 0x060480, 0xe005, 0x200040, 0x200050, 0x0605a0, 0x200040]) {
            self.set([(Register.x0, 1), (Register.y0, 0x100)])
        }
        XCTAssertEqual(chip.readRegister(Register.a), 0x300 + 12 + 5)
        XCTAssertEqual(chip.readRegister(Register.sp), 0)
        XCTAssertEqual(chip.readRegister(Register.sr) & Status.loop, 0)
    }

    func testModuloAndReverseCarryAddressing() {
        func addresses(modifier: UInt32, offset: UInt32, start: UInt32, count: Int) -> [UInt32] {
            (0..<count).map { steps in
                // move (r0)+n0, as often as asked.
                run([UInt32](repeating: 0x204800, count: steps)) {
                    self.set([(Register.r0, start), (Register.n0, offset), (Register.m0, modifier)])
                }
                return chip.readRegister(Register.r0)
            }
        }
        XCTAssertEqual(addresses(modifier: 191, offset: 100, start: 0x100, count: 4), [0x100, 0x164, 0x108, 0x16c])
        XCTAssertEqual(addresses(modifier: 4, offset: 0xffff, start: 0x20, count: 3), [0x20, 0x24, 0x23])
        XCTAssertEqual(addresses(modifier: 0, offset: 4, start: 0, count: 5), [0, 4, 2, 6, 1])
    }

    func testDivisionInTwentyFourSteps() {
        // andi #$fe,ccr; rep #24; div x0,a - the quotient collects in a0.
        run([0x00feb9, 0x0618a0, 0x018040]) { self.set([(Register.a, 0x100000), (Register.x0, 0x400000)]) }
        XCTAssertEqual(chip.readRegister(Register.a0), 0x200000)
    }

    func testFastAndLongInterrupts() {
        // Fast: one instruction at the vector, nothing stacked.
        chip.writeWord(.program, 8, 0x200050) // add y0,a
        chip.writeWord(.program, 9, 0)
        let enable: [UInt32] = [0x08f4bf, 0x000001, 0x0500b9] // IPR, sr = 0
        run(enable) { self.set([(Register.a, 0), (Register.y0, 1)]) }
        chip.interruptRequestA = true
        chip.run(clocks: 2)
        chip.interruptRequestA = false
        chip.run(clocks: 100)
        XCTAssertGreaterThanOrEqual(chip.readRegister(Register.a), 1)
        XCTAssertEqual(chip.readRegister(Register.sp), 0)
        // Long: a jsr there raises the mask, so the level-sensitive request
        // is not taken again before rti.
        chip.writeWord(.program, 8, 0x0bf080)
        chip.writeWord(.program, 9, 0x0040)
        chip.writeWord(.program, 0x40, 0x200050)
        chip.writeWord(.program, 0x41, 0x0c0041) // jmp *
        run(enable) { self.set([(Register.a, 0), (Register.y0, 1)]) }
        chip.interruptRequestA = true
        chip.run(clocks: 1000)
        XCTAssertEqual(chip.readRegister(Register.a), 1)
        XCTAssertEqual(chip.readRegister(Register.sr) & Status.interruptMask, 0x100)
        XCTAssertEqual(chip.readRegister(Register.sp), 1)
        chip.interruptRequestA = false
        chip.writeWord(.program, 0x41, 0x000004) // rti
        run(enable) { self.set([(Register.a, 0), (Register.y0, 1)]) }
        chip.interruptRequestA = true
        chip.run(clocks: 2)
        chip.interruptRequestA = false
        chip.run(clocks: 100)
        XCTAssertEqual(chip.readRegister(Register.a), 1)
        XCTAssertEqual(chip.readRegister(Register.sp), 0)
        XCTAssertEqual(chip.readRegister(Register.sr) & Status.interruptMask, 0)
        XCTAssertEqual(chip.programCounter, 0xe003)
    }

    func testDataROMs() {
        XCTAssertEqual(MotorolaDSP56001.sineTable[64], 0x7fffff)
        XCTAssertEqual(MotorolaDSP56001.sineTable[192], 0x800000)
        XCTAssertEqual(MotorolaDSP56001.sineTable[32], 0x5a827a)
        XCTAssertEqual(MotorolaDSP56001.compandingTable[0], 0x7d7c00)
    }

    func testUnknownWordsStopTheChipAndSayWhy() {
        chip.reset()
        memory.words[0xe000] = 0x000005
        chip.startInNormalExpandedMode()
        chip.run(clocks: 10)
        XCTAssertEqual(chip.fault, "unknown word 000005 at P:e001")
        XCTAssertFalse(chip.isRunning)
    }
}
