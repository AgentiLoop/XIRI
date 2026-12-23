// MotorolaDSP56001.swift
// The DSP56001 signal processor of the Indigo's audio system: 24-bit words,
// three memory spaces, two 56-bit accumulators, hardware loops, parallel
// moves and two-word interrupts. Everything outside the chip (shared memory,
// board registers, serial frames) belongs to the owner, `Board`.
//
// Behaviour and encodings: Motorola DSP56000 Family Manual (DSP56000UM) and
// DSP56001/D, by way of the independently written DSP56003 package of the
// same author (github.com/AgentiLoop, MIT), which served as the starting
// point; the conditional transfers, ADC, SBC, ROL, ROR, NOT, RND, ADDR and
// SUBR, scaled rounding and the serial port are added here.
//
// Model choices: an address register loaded by a move can be used by the next
// instruction (the chip needs one in between; neither the boot PROM's nor
// IRIX 5.3's program depends on the old value). The port B host interface,
// the SCI beyond its timer, STOP recovery times and trace mode are not
// modelled. Clock counts are those of the manual's instruction tables plus
// two clocks for each data access that competes with an external fetch.

import Foundation

final class MotorolaDSP56001 {
    /// What the chip is wired to.
    protocol Board: AnyObject {
        /// Program and data words that are not on the chip.
        func readExternal(space: Space, address: Int) -> UInt32
        func writeExternal(space: Space, address: Int, value: UInt32)
        /// The pins of ports B and C, read as X:$FFE4 and X:$FFE5.
        func readParallelPort(offset: Int) -> UInt32
        func parallelPortChanged(offset: Int, value: UInt32)
    }

    enum Space: Int { case x = 0, y = 1, program = 2 }

    /// Register numbers of the instruction set.
    enum Register {
        static let x0 = 4, x1 = 5, y0 = 6, y1 = 7
        static let a0 = 8, b0 = 9, a2 = 10, b2 = 11, a1 = 12, b1 = 13, a = 14, b = 15
        static let r0 = 16, n0 = 24, m0 = 32
        static let sr = 57, omr = 58, sp = 59, ssh = 60, ssl = 61, la = 62, lc = 63
    }

    enum Status {
        static let carry: UInt32 = 1, overflow: UInt32 = 2, zero: UInt32 = 4, negative: UInt32 = 8
        static let unnormalized: UInt32 = 0x10, extended: UInt32 = 0x20, limited: UInt32 = 0x40
        static let interruptMask: UInt32 = 0x300, scaling: UInt32 = 0xc00
        static let trace: UInt32 = 0x2000, loop: UInt32 = 0x8000
    }

    /// Offsets of on-chip registers from X:$FFC0.
    enum Peripheral {
        static let portBData = 0x24, portCData = 0x25
        static let serialControlA = 0x2c, serialControlB = 0x2d, serialStatus = 0x2e, serialData = 0x2f
        static let asynchronousControl = 0x30, asynchronousClock = 0x32
        static let interruptPriority = 0x3f
    }

    /// It owns the processor and outlives it. Checked references cost much here.
    unowned(unsafe) var board: Board

    // MARK: State

    private(set) var programCounter = 0
    /// Clocks since reset.
    private(set) var clock: UInt64 = 0
    private(set) var executedInstructionCount: UInt64 = 0
    private(set) var memoryWriteCount: UInt64 = 0
    /// Set when the program does something this model cannot; the chip stops.
    private(set) var fault: String?
    private(set) var isRunning = false
    /// Waiting for an interrupt (WAIT), or in a loop only an event can end.
    private(set) var isIdle = false
    private var isWaiting = false

    /// x0...y1 at 4...7, r at 16, n at 24, m at 32, control registers at 57.
    private let registers = UnsafeMutablePointer<UInt32>.allocate(capacity: 64)
    /// Sign-extended from 56 bits.
    private let accumulators = UnsafeMutablePointer<Int64>.allocate(capacity: 2)
    private let programRAM = UnsafeMutablePointer<UInt32>.allocate(capacity: 512)
    private let xRAM = UnsafeMutablePointer<UInt32>.allocate(capacity: 512)
    private let yRAM = UnsafeMutablePointer<UInt32>.allocate(capacity: 512)
    private let peripherals = UnsafeMutablePointer<UInt32>.allocate(capacity: 64)
    private let stackHigh = UnsafeMutablePointer<UInt32>.allocate(capacity: 16)
    private let stackLow = UnsafeMutablePointer<UInt32>.allocate(capacity: 16)

    private var lastInstructionWord = 0
    private var cycles = 2
    private var repeatCount = 0, repeatAddress = 0, repeatSavedCounter: UInt32 = 0

    /// Level-sensitive external interrupt inputs, true while asserted.
    var interruptRequestA = false { didSet { if interruptRequestA { noteEvent() } } }
    var interruptRequestB = false { didSet { if interruptRequestB { noteEvent() } } }
    private var softwareInterruptPending = false
    private var stackErrorPending = false
    private var timerPending = false
    private var clocksUntilTimer = 0
    private var mightInterrupt = false

    // Serial interface: one word deep in both directions.
    private var transmitWord: UInt32 = 0
    private var receiveWord: UInt32 = 0

    init(board: Board) {
        self.board = board
        registers.initialize(repeating: 0, count: 64)
        accumulators.initialize(repeating: 0, count: 2)
        programRAM.initialize(repeating: 0, count: 512)
        xRAM.initialize(repeating: 0, count: 512)
        yRAM.initialize(repeating: 0, count: 512)
        peripherals.initialize(repeating: 0, count: 64)
        stackHigh.initialize(repeating: 0, count: 16)
        stackLow.initialize(repeating: 0, count: 16)
        // The data ROMs, seen at $100...$1FF while OMR bit 2 is set.
        for index in 0..<256 {
            xRAM[256 + index] = Self.compandingTable[index]
            yRAM[256 + index] = Self.sineTable[index]
        }
        reset()
    }

    deinit {
        registers.deallocate(); accumulators.deallocate(); programRAM.deallocate(); xRAM.deallocate()
        yRAM.deallocate(); peripherals.deallocate(); stackHigh.deallocate(); stackLow.deallocate()
    }

    /// Hardware reset; memories and data registers keep their contents.
    func reset() {
        isRunning = false; isWaiting = false; isIdle = false; fault = nil
        for index in 0..<8 { registers[Register.m0 + index] = 0xffff }
        registers[Register.sp] = 0; registers[Register.omr] = 0
        registers[Register.sr] = Status.interruptMask
        repeatCount = 0
        softwareInterruptPending = false; stackErrorPending = false
        resetPeripherals()
        peripherals[0x3e] = 0xffff
    }

    /// Leaves reset in mode 2, normal expanded: execution starts at P:$E000.
    func startInNormalExpandedMode() {
        registers[Register.omr] = 2
        programCounter = 0xe000
        clock = 0
        isRunning = true
    }

    private func resetPeripherals() {
        for offset in 0..<64 where offset != 0x3e { peripherals[offset] = 0 }
        peripherals[Peripheral.serialStatus] = 0x40
        timerPending = false
        clocksUntilTimer = 0
        noteEvent()
    }

    private func stop(_ reason: String) {
        fault = reason + String(format: " at P:%04x", programCounter)
        isRunning = false
    }

    private func noteEvent() { mightInterrupt = true; isIdle = false }

    // MARK: Running

    /// Runs for about this many clocks; the last instruction may exceed them.
    func run(clocks: Int) {
        runEnd = clock + UInt64(clocks)
        while clock < runEnd, isRunning {
            if mightInterrupt { takeInterrupt() }
            if isWaiting || isIdle {
                skip(Int(runEnd - clock))
                if isWaiting || isIdle { continue }
            } else {
                step()
            }
        }
    }

    /// Ends the present `run` early, for something the board now has to do.
    func shortenRun(to end: UInt64) { runEnd = min(runEnd, end) }
    private var runEnd: UInt64 = 0

    /// Lets time pass without executing, up to the next timer interrupt.
    func skip(_ clocks: Int) {
        guard clocks > 0 else { return }
        if clocksUntilTimer > 0, clocksUntilTimer <= clocks {
            let passed = clocksUntilTimer
            advance(passed)
        } else {
            advance(clocks)
        }
    }

    /// Makes the instruction in progress take longer.
    func stall(_ clocks: Int) { cycles += clocks }

    @inline(__always) private func advance(_ clocks: Int) {
        clock += UInt64(clocks)
        if clocksUntilTimer > 0 {
            clocksUntilTimer -= clocks
            if clocksUntilTimer <= 0 { timerElapsed() }
        }
    }

    private func timerElapsed() {
        guard peripherals[Peripheral.asynchronousControl] & 0x2000 != 0 else { clocksUntilTimer = 0; return }
        clocksUntilTimer = max(1, clocksUntilTimer + timerPeriod)
        timerPending = true
        noteEvent()
    }

    /// The SCI timer interrupts at the rate the clock divider gives an
    /// asynchronous transfer.
    private var timerPeriod: Int {
        let control = Int(peripherals[Peripheral.asynchronousClock])
        return 64 * (control & 0x2000 != 0 ? 8 : 1) * ((control & 0xfff) + 1)
    }

    /// One instruction outside interrupts, with loop and repeat handling.
    private func step() {
        let origin = programCounter
        lastInstructionWord = origin
        programCounter = (origin + 1) & 0xffff
        cycles = 2
        execute(fetch(origin))
        executedInstructionCount &+= 1
        if repeatCount > 0, origin == repeatAddress {
            repeatCount -= 1
            registers[Register.lc] = UInt32(repeatCount & 0xffff)
            if repeatCount > 0 { programCounter = origin } else { registers[Register.lc] = repeatSavedCounter }
        }
        if repeatCount == 0, registers[Register.sr] & Status.loop != 0, lastInstructionWord == Int(registers[Register.la]) {
            if registers[Register.lc] == 1 {
                endLoop()
            } else {
                registers[Register.lc] = (registers[Register.lc] &- 1) & 0xffff
                programCounter = Int(stackHigh[Int(registers[Register.sp] & 15)])
            }
        }
        advance(cycles)
    }

    // MARK: Interrupts

    /// Interrupt levels count from 0; nil for a disabled source.
    @inline(__always) private func level(_ shift: UInt32) -> Int? {
        let field = Int((peripherals[Peripheral.interruptPriority] >> shift) & 3)
        return field == 0 ? nil : field - 1
    }

    private func takeInterrupt() {
        guard repeatCount == 0 else { return }
        var vector = -1, best = -1
        let mask = Int((registers[Register.sr] >> 8) & 3)
        func consider(_ number: Int, _ sourceLevel: Int?) {
            guard let sourceLevel, sourceLevel >= mask, sourceLevel > best else { return }
            best = sourceLevel; vector = number
        }
        if stackErrorPending { consider(0x02, 3) }
        if softwareInterruptPending { consider(0x06, 3) }
        if interruptRequestA { consider(0x08, level(0)) }
        if interruptRequestB { consider(0x0a, level(3)) }
        let control = peripherals[Peripheral.serialControlB], status = peripherals[Peripheral.serialStatus]
        // Overrun and underrun have vectors of their own.
        if control & 0x8000 != 0, status & 0x80 != 0 { consider(status & 0x20 != 0 ? 0x0e : 0x0c, level(12)) }
        if control & 0x4000 != 0, status & 0x40 != 0 { consider(status & 0x10 != 0 ? 0x12 : 0x10, level(12)) }
        if timerPending { consider(0x1c, level(14)) }
        guard vector >= 0 else {
            // Requests held back by the mask are looked at again when the
            // mask, the priorities or a source changes.
            mightInterrupt = false
            return
        }
        switch vector {
        case 0x02: stackErrorPending = false
        case 0x06: softwareInterruptPending = false
        case 0x1c: timerPending = false
        default: break
        }
        isWaiting = false; isIdle = false
        // Two words at the vector run between two instructions; a jump to a
        // subroutine among them makes the interrupt a long one.
        let interrupted = programCounter
        var address = vector
        while address < vector + 2 {
            lastInstructionWord = address
            programCounter = address + 1
            cycles = 2
            let depth = registers[Register.sp]
            execute(fetch(address))
            advance(cycles)
            let next = lastInstructionWord + 1
            if programCounter != next {
                if registers[Register.sp] != depth {
                    let top = Int(registers[Register.sp] & 15)
                    stackHigh[top] = UInt32(interrupted)
                    registers[Register.sr] &= ~(Status.loop | Status.trace | Status.scaling | Status.interruptMask)
                    registers[Register.sr] |= UInt32(min(best + 1, 3)) << 8
                }
                return
            }
            address = next
        }
        programCounter = interrupted
    }

    // MARK: Serial interface

    /// The transmitter's word clock: the word the program supplied since the
    /// last one, or nil after an underrun or with the transmitter off.
    func transmitSerialWord() -> UInt32? {
        guard isRunning, peripherals[Peripheral.serialControlB] & 0x1000 != 0 else { return nil }
        let hasWord = peripherals[Peripheral.serialStatus] & 0x40 == 0
        peripherals[Peripheral.serialStatus] |= hasWord ? 0x40 : 0x50
        noteEvent()
        return hasWord ? transmitWord : nil
    }

    func receiveSerialWord(_ word: UInt32) {
        guard isRunning, peripherals[Peripheral.serialControlB] & 0x2000 != 0 else { return }
        if peripherals[Peripheral.serialStatus] & 0x80 != 0 {
            peripherals[Peripheral.serialStatus] |= 0x20
        } else {
            receiveWord = word & 0xff_ffff
            peripherals[Peripheral.serialStatus] |= 0x80
        }
        noteEvent()
    }

    // MARK: Memory

    @inline(__always) private func fetch(_ address: Int) -> UInt32 {
        address < 512 ? programRAM[address] : board.readExternal(space: .program, address: address)
    }

    func readWord(_ space: Space, _ address: Int) -> UInt32 {
        let address = address & 0xffff
        if space == .program { return fetch(address) }
        if address < 256 || (address < 512 && registers[Register.omr] & 4 != 0) {
            return space == .x ? xRAM[address] : yRAM[address]
        }
        if space == .x, address >= 0xffc0 { return readPeripheral(address - 0xffc0) }
        if programCounter >= 512 { cycles += 2 }
        return board.readExternal(space: space, address: address)
    }

    func writeWord(_ space: Space, _ address: Int, _ value: UInt32) {
        let address = address & 0xffff, value = value & 0xff_ffff
        memoryWriteCount &+= 1
        if space == .program {
            if address < 512 { programRAM[address] = value } else {
                board.writeExternal(space: .program, address: address, value: value)
            }
            return
        }
        if address < 256 {
            if space == .x { xRAM[address] = value } else { yRAM[address] = value }
            return
        }
        if address < 512, registers[Register.omr] & 4 != 0 { return }
        if space == .x, address >= 0xffc0 { writePeripheral(address - 0xffc0, value); return }
        if programCounter >= 512 { cycles += 2 }
        board.writeExternal(space: space, address: address, value: value)
    }

    private func readPeripheral(_ offset: Int) -> UInt32 {
        switch offset {
        case Peripheral.serialData:
            peripherals[Peripheral.serialStatus] &= ~0xa0
            return receiveWord
        case Peripheral.portBData, Peripheral.portCData:
            return board.readParallelPort(offset: offset)
        default:
            return peripherals[offset]
        }
    }

    /// The last value written to an on-chip register.
    func peripheralValue(_ offset: Int) -> UInt32 { peripherals[offset] }

    private func writePeripheral(_ offset: Int, _ value: UInt32) {
        switch offset {
        case Peripheral.serialData:
            transmitWord = value
            peripherals[Peripheral.serialStatus] &= ~0x50
            return
        case Peripheral.serialStatus:
            return
        case Peripheral.serialControlB:
            // Disabling a direction clears its flags.
            if value & 0x1000 == 0 { peripherals[Peripheral.serialStatus] = peripherals[Peripheral.serialStatus] & ~0x10 | 0x40 }
            if value & 0x2000 == 0 { peripherals[Peripheral.serialStatus] &= ~0xa0 }
        case Peripheral.asynchronousControl:
            peripherals[offset] = value & 0xffff
            if value & 0x2000 != 0 {
                if clocksUntilTimer <= 0 { clocksUntilTimer = timerPeriod }
            } else {
                clocksUntilTimer = 0
                timerPending = false
            }
            noteEvent()
            return
        default:
            break
        }
        peripherals[offset] = value & 0xffff
        if offset == Peripheral.portBData || offset == Peripheral.portCData {
            board.parallelPortChanged(offset: offset, value: value & 0xffff)
        }
        mightInterrupt = true
    }

    // MARK: Registers

    @inline(__always) private static func signed24(_ value: UInt32) -> Int64 {
        Int64(Int32(bitPattern: value << 8) >> 8)
    }
    @inline(__always) private static func signed56(_ value: Int64) -> Int64 { (value << 8) >> 8 }

    /// An accumulator as a move sees it: scaled and limited to 24 bits.
    private func limitedAccumulator(_ n: Int) -> UInt32 {
        var value = accumulators[n]
        switch registers[Register.sr] & Status.scaling {
        case 0x400: value >>= 1
        case 0x800: value <<= 1
        default: break
        }
        let high = value >> 24
        if high > 0x7f_ffff { registers[Register.sr] |= Status.limited; return 0x7f_ffff }
        if high < -0x80_0000 { registers[Register.sr] |= Status.limited; return 0x80_0000 }
        return UInt32(truncatingIfNeeded: high) & 0xff_ffff
    }

    func readRegister(_ code: Int) -> UInt32 {
        switch code {
        case Register.a, Register.b: return limitedAccumulator(code - Register.a)
        case Register.a0, Register.b0: return UInt32(truncatingIfNeeded: accumulators[code - Register.a0]) & 0xff_ffff
        case Register.a1, Register.b1: return UInt32(truncatingIfNeeded: accumulators[code - Register.a1] >> 24) & 0xff_ffff
        case Register.a2, Register.b2: return UInt32(truncatingIfNeeded: accumulators[code - Register.a2] >> 48) & 0xff_ffff
        case Register.ssh: return pop().high
        case Register.ssl: return stackLow[Int(registers[Register.sp] & 15)]
        default: return registers[code]
        }
    }

    func writeRegister(_ code: Int, _ value: UInt32) {
        let value = value & 0xff_ffff
        switch code {
        case Register.x0...Register.y1: registers[code] = value
        case Register.a, Register.b: accumulators[code - Register.a] = Self.signed24(value) << 24
        case Register.a0, Register.b0:
            let n = code - Register.a0
            accumulators[n] = accumulators[n] & ~0xff_ffff | Int64(value)
        case Register.a1, Register.b1:
            let n = code - Register.a1
            accumulators[n] = accumulators[n] & ~0xffff_ff00_0000 | Int64(value) << 24
        case Register.a2, Register.b2:
            let n = code - Register.a2
            accumulators[n] = Self.signed56(accumulators[n] & 0xffff_ffff_ffff | Int64(value & 0xff) << 48)
        case Register.sr:
            registers[code] = value & 0xbf7f
            mightInterrupt = true
        case Register.omr: registers[code] = value & 0xc7
        case Register.sp: registers[code] = value & 0x3f
        case Register.ssh: push(value, stackLow[Int((registers[Register.sp] + 1) & 15)])
        case Register.ssl: stackLow[Int(registers[Register.sp] & 15)] = value & 0xffff
        default: registers[code] = value & 0xffff
        }
    }

    // MARK: Stack and jumps

    private func push(_ high: UInt32, _ low: UInt32) {
        let next = (registers[Register.sp] + 1) & 15
        registers[Register.sp] = registers[Register.sp] & 0x30 | next
        guard next != 0 else {
            registers[Register.sp] |= 0x10
            stackErrorPending = true; mightInterrupt = true
            return
        }
        stackHigh[Int(next)] = high & 0xffff
        stackLow[Int(next)] = low & 0xffff
    }

    @discardableResult private func pop() -> (high: UInt32, low: UInt32) {
        let index = Int(registers[Register.sp] & 15)
        let result = (stackHigh[index], stackLow[index])
        registers[Register.sp] = registers[Register.sp] & 0x30 | (registers[Register.sp] &- 1) & 15
        if index == 0 {
            registers[Register.sp] |= 0x30
            stackErrorPending = true; mightInterrupt = true
        }
        return result
    }

    private func endLoop() {
        let status = pop().low
        registers[Register.sr] = registers[Register.sr] & ~Status.loop | status & Status.loop
        let loop = pop()
        registers[Register.la] = loop.high
        registers[Register.lc] = loop.low
    }

    @inline(__always) private func jump(to address: UInt32, isSubroutine: Bool) {
        if isSubroutine { push(UInt32(programCounter), registers[Register.sr]) }
        programCounter = Int(address & 0xffff)
    }

    @inline(__always) private func nextWord() -> UInt32 {
        let word = fetch(programCounter)
        lastInstructionWord = programCounter
        programCounter = (programCounter + 1) & 0xffff
        return word
    }

    private func condition(_ code: UInt32) -> Bool {
        let sr = registers[Register.sr]
        let n = sr & Status.negative != 0, v = sr & Status.overflow != 0, z = sr & Status.zero != 0
        let holds: Bool
        switch code & 7 {
        case 0: holds = sr & Status.carry == 0
        case 1: holds = n == v
        case 2: holds = !z
        case 3: holds = !n
        case 4: holds = !(z || sr & (Status.unnormalized | Status.extended) == 0)
        case 5: holds = sr & Status.extended == 0
        case 6: holds = sr & Status.limited == 0
        default: holds = !z && n == v
        }
        return holds != (code & 8 != 0)
    }

    // MARK: Addresses

    @inline(__always) private func stepped(_ n: Int, _ offset: Int) -> UInt32 {
        let current = Int(registers[Register.r0 + n]), modifier = Int(registers[Register.m0 + n])
        if modifier == 0xffff { return UInt32(truncatingIfNeeded: current + offset) & 0xffff }
        return steppedModulo(current, modifier, offset)
    }

    private func steppedModulo(_ current: Int, _ modifier: Int, _ offset: Int) -> UInt32 {
        if modifier == 0 {
            // Reverse carry, for transforms.
            func reversed(_ value: Int) -> Int { Int(UInt16(truncatingIfNeeded: value).bitSwapped) }
            return UInt32(reversed((reversed(current) + reversed(offset)) & 0xffff))
        }
        let length = modifier + 1
        var block = 1
        while block < length { block <<= 1 }
        let base = current & ~(block - 1)
        if abs(offset) >= length, offset % block == 0 { return UInt32(truncatingIfNeeded: current + offset) & 0xffff }
        var position = (current - base + offset) % length
        if position < 0 { position += length }
        return UInt32((base + position) & 0xffff)
    }

    @inline(__always) private func signedOffset(_ n: Int) -> Int {
        Int(Int16(truncatingIfNeeded: registers[Register.n0 + n]))
    }

    /// The MMMRRR field. Mode 6 is an absolute address or, for R = 4, an
    /// immediate operand.
    @inline(__always) private func effectiveAddress(_ field: UInt32) -> Int {
        let n = Int(field & 7), register = Register.r0 + n
        let address = registers[register]
        switch (field >> 3) & 7 {
        case 0: registers[register] = stepped(n, -signedOffset(n))
        case 1: registers[register] = stepped(n, signedOffset(n))
        case 2: registers[register] = stepped(n, -1)
        case 3: registers[register] = stepped(n, 1)
        case 4: break
        case 5: cycles += 2; return Int(stepped(n, signedOffset(n)))
        case 6: cycles += 2; return Int(nextWord())
        default:
            cycles += 2
            registers[register] = stepped(n, -1)
            return Int(registers[register])
        }
        return Int(address)
    }

    @inline(__always) private func readOperand(_ space: Space, _ field: UInt32) -> UInt32 {
        let address = effectiveAddress(field)
        return field == 0x34 ? UInt32(address) : readWord(space, address)
    }

    // MARK: Decoding

    private func execute(_ word: UInt32) {
        if word >= 0x10_0000 { parallelInstruction(word); return }
        let field = (word >> 8) & 0x3f
        switch word >> 16 {
        case 0x00: miscellaneous(word)
        case 0x01: divideOrNormalize(word)
        case 0x02, 0x03:
            // Tcc: an accumulator transfer and, for 03, an address register too.
            guard condition(word >> 12) else { return }
            let n = Int((word >> 3) & 1), source = (word >> 4) & 7
            switch source {
            case 0: accumulators[n] = accumulators[1 - n]
            case 4...7: accumulators[n] = Self.signed24(registers[Self.sourceRegister(source)]) << 24
            default: stop(String(format: "reserved transfer %06x", word))
            }
            if word & 0x1_0000 != 0 { registers[Register.r0 + Int(word & 7)] = registers[Register.r0 + Int((word >> 8) & 7)] }
        case 0x04, 0x05: controlMove(word)
        case 0x06: loopOrRepeat(word)
        case 0x07:
            guard word & 0x80 != 0 || word & 0x4000 == 0 else { stop(String(format: "unknown word %06x", word)); return }
            let register = Int(word & 0x3f)
            cycles = 6
            if word & 0x8000 != 0 {
                let address = word & 0x4000 != 0 ? effectiveAddress(field) : Int(field)
                writeRegister(register, fetch(address & 0xffff))
            } else {
                let value = readRegister(register)
                writeWord(.program, word & 0x4000 != 0 ? effectiveAddress(field) : Int(field), value)
            }
        case 0x08, 0x09:
            if word & 0x4000 != 0 { peripheralMove(word) } else { parallelInstruction(word) }
        case 0x0a, 0x0b:
            if word & 0xc0ff == 0xc080 {
                let origin = lastInstructionWord
                jump(to: UInt32(effectiveAddress(field)), isSubroutine: word & 0x1_0000 != 0)
                cycles = 4
                if programCounter == origin { isIdle = true }
            } else if word & 0xc0f0 == 0xc0a0 {
                let target = UInt32(effectiveAddress(field))
                if condition(word) {
                    jump(to: target, isSubroutine: word & 0x1_0000 != 0)
                }
                cycles = 4
            } else {
                bitInstruction(word)
            }
        case 0x0c, 0x0d:
            let origin = lastInstructionWord
            jump(to: word & 0xfff, isSubroutine: word & 0x1_0000 != 0)
            cycles = 4
            if programCounter == origin { isIdle = true }
        case 0x0e, 0x0f:
            if condition(word >> 12) { jump(to: word & 0xfff, isSubroutine: word & 0x1_0000 != 0) }
            cycles = 4
        default:
            stop(String(format: "unknown word %06x", word))
        }
    }

    private func miscellaneous(_ word: UInt32) {
        switch word {
        case 0x00: return
        case 0x04, 0x0c:
            let frame = pop()
            programCounter = Int(frame.high)
            if word == 0x04 { registers[Register.sr] = frame.low; mightInterrupt = true }
            cycles = 4
        case 0x06: softwareInterruptPending = true; mightInterrupt = true; cycles = 8
        case 0x84: resetPeripherals(); cycles = 4
        case 0x86: isWaiting = true
        case 0x87: stop("STOP instruction")
        case 0x8c: endLoop()
        default:
            guard word & 0xff00fc == 0xf8 || word & 0xff00fc == 0xb8, word & 3 != 3 else {
                stop(String(format: "unknown word %06x", word)); return
            }
            // ORI and ANDI to the two halves of SR and to OMR.
            let register = word & 3 == 2 ? Register.omr : Register.sr
            let shift: UInt32 = word & 3 == 0 ? 8 : 0
            let immediate = ((word >> 8) & 0xff) << shift
            let kept = ~(UInt32(0xff) << shift)
            writeRegister(register, word & 0x40 != 0 ? registers[register] | immediate : registers[register] & (immediate | kept))
        }
    }

    private func divideOrNormalize(_ word: UInt32) {
        let n = Int((word >> 3) & 1), before = accumulators[n]
        if word & 0xffffc7 == 0x01_8040 {
            // One step of a nonrestoring division.
            let divisor = Self.signed24(registers[Self.sourceRegister(4 + ((word >> 4) & 3))]) << 24
            let shifted = before << 1 | Int64(registers[Register.sr] & Status.carry)
            let value = (before < 0) != (divisor < 0) ? shifted + divisor : shifted - divisor
            accumulators[n] = Self.signed56(value)
            var sr = registers[Register.sr] & ~(Status.carry | Status.overflow)
            if value & (1 << 55) == 0 { sr |= Status.carry }
            if (before ^ shifted) & (1 << 55) != 0 { sr |= Status.overflow | Status.limited }
            registers[Register.sr] = sr
        } else if word & 0xfff8f7 == 0x01_d815 {
            let sr = registers[Register.sr], register = Register.r0 + Int((word >> 8) & 7)
            cycles = 4
            if sr & Status.extended != 0 {
                registers[register] = (registers[register] &+ 1) & 0xffff
                setResult(n, before >> 1)
            } else if sr & (Status.unnormalized | Status.zero) == Status.unnormalized {
                registers[register] = (registers[register] &- 1) & 0xffff
                setResult(n, before << 1)
            }
        } else {
            stop(String(format: "unknown word %06x", word))
        }
    }

    private func controlMove(_ word: UInt32) {
        let field = (word >> 8) & 0x3f, control = Int(word & 0x1f) + 32
        if word & 0xffe0f0 == 0x04_4010 || word & 0xffe0f0 == 0x04_4000 {
            // LUA: an updated address without the update.
            let n = Int(field & 7), register = Register.r0 + Int(word & 15)
            switch (word >> 11) & 3 {
            case 0: registers[register] = stepped(n, -signedOffset(n))
            case 1: registers[register] = stepped(n, signedOffset(n))
            case 2: registers[register] = stepped(n, -1)
            default: registers[register] = stepped(n, 1)
            }
            cycles = 4
        } else if word & 0xff00e0 == 0x05_00a0 {
            writeRegister(control, (word >> 8) & 0xff)
        } else if word & 0xff40e0 == 0x04_40a0 {
            if word & 0x8000 != 0 { writeRegister(control, readRegister(Int(field))) }
            else { writeRegister(Int(field), readRegister(control)) }
        } else if word & 0xff00a0 == 0x05_0020 {
            let space: Space = word & 0x40 != 0 ? .y : .x
            if word & 0x8000 != 0 {
                writeRegister(control, word & 0x4000 != 0 ? readOperand(space, field) : readWord(space, Int(field)))
            } else {
                let value = readRegister(control)
                writeWord(space, word & 0x4000 != 0 ? effectiveAddress(field) : Int(field), value)
            }
        } else {
            stop(String(format: "unknown word %06x", word))
        }
    }

    private func loopOrRepeat(_ word: UInt32) {
        let field = (word >> 8) & 0x3f, space: Space = word & 0x40 != 0 ? .y : .x
        let count: UInt32
        if word & 0x80 != 0 { count = (word >> 8) & 0xff | (word & 15) << 8 }
        else if word & 0xc000 == 0xc000 { count = readRegister(Int(field)) & 0xffff }
        else { count = readWord(space, word & 0x4000 != 0 ? effectiveAddress(field) : Int(field)) & 0xffff }
        if word & 0x20 != 0 {
            repeatSavedCounter = registers[Register.lc]
            repeatAddress = programCounter
            repeatCount = count == 0 ? 0x1_0000 : Int(count)
            registers[Register.lc] = count
            cycles = 4
        } else {
            let end = nextWord() & 0xffff
            push(registers[Register.la], registers[Register.lc])
            push(UInt32(programCounter), registers[Register.sr])
            registers[Register.la] = end
            registers[Register.lc] = count
            registers[Register.sr] |= Status.loop
            cycles = 6
        }
    }

    private func peripheralMove(_ word: UInt32) {
        let field = (word >> 8) & 0x3f, isWrite = word & 0x8000 != 0
        let space: Space = word & 0x1_0000 != 0 ? .y : .x, address = 0xffc0 | Int(word & 0x3f)
        switch (word >> 6) & 3 {
        case 0:
            if isWrite { writeWord(space, address, readRegister(Int(field))) }
            else { writeRegister(Int(field), readWord(space, address)) }
            cycles = 4
        case 1:
            let other = effectiveAddress(field)
            if isWrite { writeWord(space, address, fetch(other & 0xffff)) }
            else { writeWord(.program, other, readWord(space, address)) }
            cycles = 8
        case let form:
            let otherSpace: Space = form & 1 != 0 ? .y : .x
            if isWrite { writeWord(space, address, readOperand(otherSpace, field)) }
            else { let other = effectiveAddress(field); writeWord(otherSpace, other, readWord(space, address)) }
            cycles = 4
        }
    }

    private func bitInstruction(_ word: UInt32) {
        let origin = lastInstructionWord
        let form = (word >> 14) & 3, field = (word >> 8) & 0x3f, bit = word & 31
        let space: Space = word & 0x40 != 0 ? .y : .x
        let isJump = form == 3 ? word & 0xc0 == 0 : word & 0x80 != 0
        guard bit < 24 else { stop(String(format: "reserved bit number in %06x", word)); return }
        let mask = UInt32(1) << bit
        let address: Int
        switch form {
        case 0: address = Int(field)
        case 1: address = effectiveAddress(field)
        case 2: address = 0xffc0 | Int(field)
        default: address = 0
        }
        if isJump {
            let value = form == 3 ? readRegister(Int(field)) : readWord(space, address)
            let target = nextWord()
            cycles = 6
            guard (value & mask != 0) == (word & 0x20 != 0) else { return }
            jump(to: target, isSubroutine: word & 0x1_0000 != 0)
            // Waiting for an on-chip flag: only an event can change it.
            if programCounter == origin, form == 2, space == .x { isIdle = true }
            return
        }
        cycles = 4
        // SSH as a bit operand does not move the stack pointer.
        let top = Int(registers[Register.sp] & 15)
        let isStackHigh = form == 3 && Int(field) == Register.ssh
        let value = form == 3 ? (isStackHigh ? stackHigh[top] : readRegister(Int(field))) : readWord(space, address)
        let result: UInt32
        let testsOnly = word & 0x1_0020 == 0x1_0020
        switch (word & 0x1_0000 != 0, word & 0x20 != 0) {
        case (false, false): result = value & ~mask
        case (false, true): result = value | mask
        case (true, false): result = value ^ mask
        default: result = value
        }
        if !testsOnly {
            if isStackHigh { stackHigh[top] = result & 0xffff }
            else if form == 3 { writeRegister(Int(field), result) }
            else { writeWord(space, address, result) }
        }
        if !(form == 3 && Int(field) == Register.sr && !testsOnly) {
            registers[Register.sr] = registers[Register.sr] & ~Status.carry | (value & mask != 0 ? Status.carry : 0)
        }
    }

    // MARK: Parallel moves

    @inline(__always) private static func sourceRegister(_ code: UInt32) -> Int {
        switch code & 3 { case 0: return Register.x0; case 1: return Register.y0; case 2: return Register.x1; default: return Register.y1 }
    }

    /// Operands are read and memory is written before the arithmetic result
    /// is stored; loaded registers are written after it.
    private func parallelInstruction(_ word: UInt32) {
        let operation = word & 0xff
        var firstTarget = -1, secondTarget = -1
        var first: UInt32 = 0, second: UInt32 = 0
        let field = (word >> 8) & 0x3f
        if word & 0x80_0000 != 0 {
            // X and Y memory at once.
            let xCode = (word >> 18) & 3, yCode = (word >> 16) & 3
            let xRegister = xCode < 2 ? Register.x0 + Int(xCode) : Register.a + Int(xCode & 1)
            let yRegister = yCode < 2 ? Register.y0 + Int(yCode) : Register.a + Int(yCode & 1)
            let xn = (word >> 8) & 7, yn = (word >> 13) & 3 | (xn ^ 4) & 4
            let xMode = (word >> 11) & 3, yMode = (word >> 20) & 3
            let loadsX = word & 0x8000 != 0, loadsY = word & 0x40_0000 != 0
            let xValue = loadsX ? 0 : readRegister(xRegister), yValue = loadsY ? 0 : readRegister(yRegister)
            let xAddress = effectiveAddress((xMode == 0 ? 4 : xMode) << 3 | xn)
            let yAddress = effectiveAddress((yMode == 0 ? 4 : yMode) << 3 | yn)
            if loadsX { firstTarget = xRegister; first = readWord(.x, xAddress) } else { writeWord(.x, xAddress, xValue) }
            if loadsY { secondTarget = yRegister; second = readWord(.y, yAddress) } else { writeWord(.y, yAddress, yValue) }
        } else if word & 0xffff00 == 0x20_0000 {
            // No move.
        } else if word & 0xffe000 == 0x20_4000 {
            _ = effectiveAddress((word >> 8) & 0x1f)
        } else if word & 0xfc0000 == 0x20_0000 {
            firstTarget = Int((word >> 8) & 0x1f)
            first = readRegister(Int((word >> 13) & 0x1f))
        } else if word & 0xe00000 == 0x20_0000 {
            // A short immediate is a fraction in the data registers.
            firstTarget = Int((word >> 16) & 0x1f)
            first = (word >> 8) & 0xff
            if firstTarget < Register.a0 || firstTarget == Register.a || firstTarget == Register.b { first <<= 16 }
        } else if word & 0xf40000 == 0x40_0000 {
            longMove(word, operation: operation)
            return
        } else if word & 0xc00000 == 0x40_0000 {
            let register = Int((word >> 17) & 24 | (word >> 16) & 7)
            let space: Space = word & 0x8_0000 != 0 ? .y : .x
            if word & 0x8000 != 0 {
                firstTarget = register
                first = word & 0x4000 != 0 ? readOperand(space, field) : readWord(space, Int(field))
            } else {
                let value = readRegister(register)
                writeWord(space, word & 0x4000 != 0 ? effectiveAddress(field) : Int(field), value)
            }
        } else if word & 0xf00000 == 0x10_0000 {
            // One memory move and one register move.
            let isY = word & 0x4000 != 0
            let code = (word >> (isY ? 16 : 18)) & 3
            let memoryRegister = code < 2 ? (isY ? Register.y0 : Register.x0) + Int(code) : Register.a + Int(code & 1)
            let accumulator = Int((word >> (isY ? 19 : 17)) & 1)
            secondTarget = (isY ? Register.x0 : Register.y0) + Int((word >> (isY ? 18 : 16)) & 1)
            second = limitedAccumulator(accumulator)
            if word & 0x8000 != 0 {
                firstTarget = memoryRegister
                first = readOperand(isY ? .y : .x, field)
            } else {
                let value = readRegister(memoryRegister)
                writeWord(isY ? .y : .x, effectiveAddress(field), value)
            }
        } else if word & 0xfe4000 == 0x08_0000 {
            // An accumulator to memory while x0 or y0 replaces it.
            let isY = word & 0x8000 != 0, accumulator = Register.a + Int((word >> 16) & 1)
            let value = readRegister(accumulator)
            firstTarget = accumulator
            first = registers[isY ? Register.y0 : Register.x0]
            writeWord(isY ? .y : .x, effectiveAddress(field), value)
        } else {
            stop(String(format: "unknown word %06x", word))
            return
        }
        if operation != 0 { arithmetic(operation) }
        if firstTarget >= 0 { writeRegister(firstTarget, first) }
        if secondTarget >= 0 { writeRegister(secondTarget, second) }
    }

    /// Forty-eight bits, the high half in X memory and the low half in Y.
    private func longMove(_ word: UInt32, operation: UInt32) {
        let pair = Int((word >> 17) & 4 | (word >> 16) & 3), field = (word >> 8) & 0x3f
        if word & 0x8000 != 0 {
            let address = word & 0x4000 != 0 ? effectiveAddress(field) : Int(field)
            let high = readWord(.x, address), low = readWord(.y, address)
            if operation != 0 { arithmetic(operation) }
            switch pair {
            case 0, 1: writeRegister(Register.a1 + pair, high); writeRegister(Register.a0 + pair, low)
            case 2, 3:
                registers[(pair == 2 ? Register.x0 : Register.y0) + 1] = high
                registers[pair == 2 ? Register.x0 : Register.y0] = low
            case 4, 5: accumulators[pair - 4] = Self.signed24(high) << 24 | Int64(low)
            default:
                writeRegister(pair == 6 ? Register.a : Register.b, high)
                writeRegister(pair == 6 ? Register.b : Register.a, low)
            }
            return
        }
        let high: UInt32, low: UInt32
        switch pair {
        case 0, 1: high = readRegister(Register.a1 + pair); low = readRegister(Register.a0 + pair)
        case 2, 3: high = registers[(pair == 2 ? Register.x0 : Register.y0) + 1]; low = registers[pair == 2 ? Register.x0 : Register.y0]
        case 4, 5:
            var value = accumulators[pair - 4]
            switch registers[Register.sr] & Status.scaling {
            case 0x400: value >>= 1
            case 0x800: value <<= 1
            default: break
            }
            if value > 0x7fff_ffff_ffff { value = 0x7fff_ffff_ffff; registers[Register.sr] |= Status.limited }
            if value < -0x8000_0000_0000 { value = -0x8000_0000_0000; registers[Register.sr] |= Status.limited }
            high = UInt32(truncatingIfNeeded: value >> 24) & 0xff_ffff
            low = UInt32(truncatingIfNeeded: value) & 0xff_ffff
        default:
            high = limitedAccumulator(pair - 6); low = limitedAccumulator(7 - pair)
        }
        let address = word & 0x4000 != 0 ? effectiveAddress(field) : Int(field)
        writeWord(.x, address, high)
        writeWord(.y, address, low)
        if operation != 0 { arithmetic(operation) }
    }

    // MARK: Arithmetic

    /// Stores a result and sets E, U, N, Z, V and, given one, C.
    @inline(__always) private func setResult(_ n: Int, _ value: Int64, carry: Bool? = nil, overflow extraOverflow: Bool = false,
                                             isStored: Bool = true) {
        let result = Self.signed56(value)
        var sr = registers[Register.sr] & ~UInt32(0x3e)
        if result == 0 { sr |= Status.zero } else if result < 0 { sr |= Status.negative }
        let position: Int64
        switch sr & Status.scaling {
        case 0x400: position = 48
        case 0x800: position = 46
        default: position = 47
        }
        let integer = result >> position
        if integer != 0, integer != -1 { sr |= Status.extended }
        if (integer ^ (result >> (position - 1))) & 1 == 0 { sr |= Status.unnormalized }
        if result != value || extraOverflow { sr |= Status.overflow | Status.limited }
        if let carry { sr = sr & ~Status.carry | (carry ? Status.carry : 0) }
        registers[Register.sr] = sr
        if isStored { accumulators[n] = result }
    }

    /// Convergent rounding to the upper 24 bits, moved by the scaling mode.
    private func rounded(_ value: Int64) -> Int64 {
        let position: Int64
        switch registers[Register.sr] & Status.scaling {
        case 0x400: position = 24
        case 0x800: position = 22
        default: position = 23
        }
        let half = Int64(1) << position, unit = half << 1
        var result = value + half
        if result & (unit - 1) == 0 { result &= ~unit }
        return result & ~(unit - 1)
    }

    @inline(__always) private func add(_ n: Int, _ left: Int64, _ right: Int64, carryIn: Int64 = 0) {
        let mask: UInt64 = 0xff_ffff_ffff_ffff
        let carry = (UInt64(bitPattern: left) & mask) + (UInt64(bitPattern: right) & mask) + UInt64(carryIn) > mask
        setResult(n, left + right + carryIn, carry: carry)
    }

    @inline(__always) private func subtract(_ n: Int, _ left: Int64, _ right: Int64, borrow: Int64 = 0, isStored: Bool = true) {
        let mask: UInt64 = 0xff_ffff_ffff_ffff
        let carry = UInt64(bitPattern: left) & mask < (UInt64(bitPattern: right) & mask) + UInt64(borrow)
        setResult(n, left - right - borrow, carry: carry, isStored: isStored)
    }

    @inline(__always) private func setLogicResult(_ n: Int, _ result: UInt32) {
        accumulators[n] = accumulators[n] & ~0xffff_ff00_0000 | Int64(result) << 24
        var sr = registers[Register.sr] & ~(Status.overflow | Status.zero | Status.negative)
        if result == 0 { sr |= Status.zero }
        if result & 0x80_0000 != 0 { sr |= Status.negative }
        registers[Register.sr] = sr
    }

    private func longOperand(_ base: Int) -> Int64 {
        Self.signed24(registers[base + 1]) << 24 | Int64(registers[base])
    }

    private func arithmetic(_ operation: UInt32) {
        let n = Int((operation >> 3) & 1)
        let destination = accumulators[n]
        if operation & 0x80 != 0 {
            let left: Int, right: Int
            switch (operation >> 4) & 7 {
            case 0: (left, right) = (Register.x0, Register.x0)
            case 1: (left, right) = (Register.y0, Register.y0)
            case 2: (left, right) = (Register.x1, Register.x0)
            case 3: (left, right) = (Register.y1, Register.y0)
            case 4: (left, right) = (Register.x0, Register.y1)
            case 5: (left, right) = (Register.y0, Register.x0)
            case 6: (left, right) = (Register.x1, Register.y0)
            default: (left, right) = (Register.y1, Register.x1)
            }
            var value = Self.signed24(registers[left]) * Self.signed24(registers[right]) * 2
            if operation & 4 != 0 { value = -value }
            if operation & 2 != 0 { value += destination }
            if operation & 1 != 0 {
                let overflowed = Self.signed56(value) != value
                setResult(n, rounded(value), overflow: overflowed)
            } else {
                setResult(n, value)
            }
            return
        }
        let other = accumulators[1 - n]
        let carry = Int64(registers[Register.sr] & Status.carry)
        let sr = registers[Register.sr]
        let group = (operation >> 4) & 7
        switch operation & 0xf7 {
        case 0x01: accumulators[n] = other
        case 0x02: add(n, destination >> 1, other)
        case 0x03: setResult(n, destination, isStored: false)
        case 0x05: subtract(n, destination, other, isStored: false)
        case 0x06: subtract(n, destination >> 1, other)
        case 0x07: subtract(n, abs(destination), abs(other), isStored: false)
        case 0x10: add(n, destination, other)
        case 0x11: setResult(n, rounded(destination))
        case 0x12, 0x16:
            // The shift alone can overflow.
            let shifted = Self.signed56(destination << 1)
            if operation & 4 == 0 { add(n, shifted, other) } else { subtract(n, shifted, other) }
            if (shifted ^ destination) < 0 { registers[Register.sr] |= Status.overflow | Status.limited }
        case 0x13: setResult(n, 0)
        case 0x14: subtract(n, destination, other)
        case 0x17: setLogicResult(n, UInt32(truncatingIfNeeded: ~destination >> 24) & 0xff_ffff)
        case 0x20: add(n, destination, longOperand(Register.x0))
        case 0x21: add(n, destination, longOperand(Register.x0), carryIn: carry)
        case 0x24: subtract(n, destination, longOperand(Register.x0))
        case 0x25: subtract(n, destination, longOperand(Register.x0), borrow: carry)
        case 0x30: add(n, destination, longOperand(Register.y0))
        case 0x31: add(n, destination, longOperand(Register.y0), carryIn: carry)
        case 0x34: subtract(n, destination, longOperand(Register.y0))
        case 0x35: subtract(n, destination, longOperand(Register.y0), borrow: carry)
        case 0x22: setResult(n, destination >> 1, carry: destination & 1 != 0)
        case 0x32:
            let shifted = destination << 1
            setResult(n, shifted, carry: destination < 0)
        case 0x26: setResult(n, abs(destination))
        case 0x36: setResult(n, -destination)
        case 0x23, 0x27, 0x33, 0x37:
            // Shifts and rotations of the middle word.
            let word = UInt32(truncatingIfNeeded: destination >> 24) & 0xff_ffff
            let isLeft = operation & 0x10 != 0, rotates = operation & 4 != 0
            let carriedIn: UInt32 = rotates && sr & Status.carry != 0 ? (isLeft ? 1 : 0x80_0000) : 0
            let result = (isLeft ? (word << 1) & 0xff_ffff : word >> 1) | carriedIn
            setLogicResult(n, result)
            let carriedOut = word & (isLeft ? 0x80_0000 : 1) != 0
            registers[Register.sr] = registers[Register.sr] & ~Status.carry | (carriedOut ? Status.carry : 0)
        default:
            guard group >= 4 else { stop("unknown arithmetic \(String(operation, radix: 16))"); return }
            let source = registers[Self.sourceRegister(group)]
            let middle = UInt32(truncatingIfNeeded: destination >> 24) & 0xff_ffff
            switch operation & 7 {
            case 0: add(n, destination, Self.signed24(source) << 24)
            case 1: accumulators[n] = Self.signed24(source) << 24
            case 2: setLogicResult(n, middle | source)
            case 3: setLogicResult(n, middle ^ source)
            case 4: subtract(n, destination, Self.signed24(source) << 24)
            case 5: subtract(n, destination, Self.signed24(source) << 24, isStored: false)
            case 6: setLogicResult(n, middle & source)
            default: subtract(n, abs(destination), abs(Self.signed24(source) << 24), isStored: false)
            }
        }
    }

    // MARK: Data ROMs

    /// Expansion of mu-law and A-law samples, DSP56001/D appendix C.
    static let compandingTable: [UInt32] = (0..<256).map { index in
        let sample: Int
        if index < 128 {
            let code = 127 - index
            sample = (((code & 15) * 8 + 132) << (code >> 4)) - 132
        } else {
            let code = index ^ 0x55, exponent = (code >> 4) & 7
            let fraction = (code & 15) * 16 + 8
            sample = exponent == 0 ? fraction : (fraction + 256) << (exponent - 1)
        }
        return UInt32(sample << 8)
    }

    /// One period of a sine.
    static let sineTable: [UInt32] = (0..<256).map { index in
        let value = (sin(Double(index) * .pi / 128) * 8_388_608).rounded()
        return UInt32(truncatingIfNeeded: Int64(min(8_388_607, value))) & 0xff_ffff
    }
}

extension UInt16 {
    fileprivate var bitSwapped: UInt16 {
        var value = self
        value = (value & 0x5555) << 1 | (value >> 1) & 0x5555
        value = (value & 0x3333) << 2 | (value >> 2) & 0x3333
        value = (value & 0x0f0f) << 4 | (value >> 4) & 0x0f0f
        return value << 8 | value >> 8
    }
}

// MARK: Saved states

extension MotorolaDSP56001 {
    func transferState(_ state: MachineState) {
        for (name, memory, count) in [("registers", registers, 64), ("programRAM", programRAM, 512), ("xRAM", xRAM, 512), ("yRAM", yRAM, 512),
                                      ("peripherals", peripherals, 64), ("stackHigh", stackHigh, 16), ("stackLow", stackLow, 16)] {
            state.memory(name, memory, count: count)
        }
        state.memory("accumulators", accumulators, count: 2)
        // Setting the requests has effects; the last two are among them.
        var requestA = interruptRequestA, requestB = interruptRequestB
        state("interruptRequestA", &requestA); state("interruptRequestB", &requestB)
        if state.isLoading { (interruptRequestA, interruptRequestB) = (requestA, requestB) }
        state("isIdle", &isIdle); state("mightInterrupt", &mightInterrupt)
        state("programCounter", &programCounter)
        state("clock", &clock)
        state("executedInstructionCount", &executedInstructionCount)
        state("memoryWriteCount", &memoryWriteCount)
        state("fault", &fault)
        state("isRunning", &isRunning)
        state("isWaiting", &isWaiting)
        state("lastInstructionWord", &lastInstructionWord)
        state("cycles", &cycles)
        state("repeatCount", &repeatCount)
        state("repeatAddress", &repeatAddress)
        state("repeatSavedCounter", &repeatSavedCounter)
        state("softwareInterruptPending", &softwareInterruptPending)
        state("stackErrorPending", &stackErrorPending)
        state("timerPending", &timerPending)
        state("clocksUntilTimer", &clocksUntilTimer)
        state("transmitWord", &transmitWord)
        state("receiveWord", &receiveWord)
        state("runEnd", &runEnd)
    }
}
