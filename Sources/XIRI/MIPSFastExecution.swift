// MIPSFastExecution.swift — the common instructions, executed quickly.
//
// The loop here does only what cannot go wrong: arithmetic, branches, and
// loads and stores in main memory. It stops *before* any other instruction
// (exceptions, devices, CP0 writes, a page without an entry in the TLB), which
// executeSingleInstruction then does exactly as the manual says. So nothing
// here can raise an exception, and interrupts and the timer, which only those
// other instructions or the devices between two runs can change, need to be
// looked at once per run instead of at every instruction.

import Foundation

/// Where a virtual page lies in the host's memory. A tag is the page number
/// plus one, 0 for none; `hostOffset` leads from a virtual to a host address.
struct HostPage {
    var loadTag: UInt32 = 0, storeTag: UInt32 = 0
    var hostOffset = 0
}

/// Notices a guest that only waits, so that its waiting can be passed over.
struct IdleLoopDetector {
    static let longestLoop = 32
    var lastStart: UInt32 = 0
    /// Runs until the next try, after one that found no such loop.
    var pause = 0
}

extension MIPSProcessor {
    static let hostPageCount = 4096

    // MARK: Pages

    @inline(__always)
    private func hostAddress(_ virtualAddress: UInt32, _ pages: UnsafeMutablePointer<HostPage>, limit: UInt32, isStore: Bool) -> UnsafeMutableRawPointer? {
        guard virtualAddress <= limit else { return nil }
        let page = pages + Int((virtualAddress >> 12) & UInt32(MIPSProcessor.hostPageCount - 1)), tag = (virtualAddress >> 12) &+ 1
        if _fastPath((isStore ? page.pointee.storeTag : page.pointee.loadTag) == tag) {
            return UnsafeMutableRawPointer(bitPattern: page.pointee.hostOffset &+ Int(virtualAddress))
        }
        return findHostPage(virtualAddress, page, isStore: isStore)
    }

    /// nil where the exact way has to be taken: a device, no entry in the TLB.
    @inline(never)
    private func findHostPage(_ virtualAddress: UInt32, _ page: UnsafeMutablePointer<HostPage>, isStore: Bool) -> UnsafeMutableRawPointer? {
        guard let physicalAddress = try? translateVirtualAddress(virtualAddress, isStore: isStore) else { return nil }
        let virtualPage = virtualAddress & ~0xfff, tag = (virtualAddress >> 12) &+ 1
        let host: UnsafeMutablePointer<UInt8>
        if let offset = physicalAddressSpace.mainMemoryOffset(forPhysicalAddress: physicalAddress & ~0xfff) {
            host = physicalAddressSpace.mainMemoryBytes + Int(offset)
        } else {
            let offset = (physicalAddress & ~0xfff) &- PhysicalAddressSpace.bootPROMPhysicalBase
            guard !isStore, offset < physicalAddressSpace.bootPROMSizeInBytes, physicalAddressSpace.bootPROMSizeInBytes - offset >= 0x1000 else { return nil }
            host = physicalAddressSpace.bootPROMBytes + Int(offset)
        }
        if page.pointee.loadTag != tag { page.pointee.storeTag = 0 }
        page.pointee.loadTag = tag
        if isStore { page.pointee.storeTag = tag }
        page.pointee.hostOffset = Int(bitPattern: host) &- Int(virtualPage)
        return UnsafeMutableRawPointer(bitPattern: page.pointee.hostOffset &+ Int(virtualAddress))
    }

    func flushHostPages() { hostPages.update(repeating: HostPage(), count: MIPSProcessor.hostPageCount) }

    /// Forgets the two pages of a TLB entry; all if they are larger ones.
    func forgetPages(of entry: TranslationLookasideEntry) {
        guard entry.pageMask == 0 else { return flushTranslationCache() }
        let pair = UInt32(truncatingIfNeeded: entry.virtualPageNumberPairAndAddressSpace) &>> 12 & ~1
        for page in [pair, pair | 1] {
            let slot = Int(page) & (MIPSProcessor.translationCacheSlotCount - 1), hostSlot = Int(page) & (MIPSProcessor.hostPageCount - 1)
            if translationCacheVirtualPageTags[slot] == page &+ 1 { translationCacheVirtualPageTags[slot] = 0 }
            if hostPages[hostSlot].loadTag == page &+ 1 { hostPages[hostSlot] = HostPage() }
        }
    }

    // MARK: Runs

    public func executeInstructions(_ instructionBudget: Int) {
        guard !recordsInstructionHistory, !executesExactly else { return executeInstructionsExactly(instructionBudget) }
        var remaining = instructionBudget
        remaining -= passIdleLoop(remaining)
        while remaining > 0 {
            remaining -= executeQuickly(remaining).count
            guard remaining > 0 else { return }
            executeSingleInstruction()
            remaining -= 1
        }
    }

    /// One instruction after the other as the manual describes them.
    public func executeInstructionsExactly(_ instructionBudget: Int) {
        var remaining = instructionBudget
        while remaining > 0 {
            remaining -= 1
            executeSingleInstruction()
        }
    }

    /// Instructions that can pass before the one with which Count reaches Compare.
    private var instructionsBeforeTimer: Int {
        let distance = cp0Compare &- cp0Count, ticks = distance == 0 ? 1 << 32 : Int(distance)
        return 2 * ticks - (countRegisterHalfCycleToggle ? 1 : 2)
    }

    private func passTime(instructions: Int) {
        executedInstructionCount &+= UInt64(instructions)
        cp0Count &+= UInt32(truncatingIfNeeded: (instructions + (countRegisterHalfCycleToggle ? 0 : 1)) / 2)
        if instructions & 1 != 0 { countRegisterHalfCycleToggle.toggle() }
    }

    /// A loop that comes back to its start with every register as before, and
    /// has only read memory, goes on like that until a device or the timer
    /// changes something: whole rounds of it make no difference but in time.
    private func passIdleLoop(_ budget: Int) -> Int {
        let start = programCounter
        defer { idleLoop.lastStart = start }
        guard start &- idleLoop.lastStart &+ 128 <= 256, budget > 4 * IdleLoopDetector.longestLoop else { return 0 }
        guard idleLoop.pause == 0 else { idleLoop.pause -= 1; return 0 }
        let next = nextProgramCounter, isDelaySlot = nextInstructionIsInDelaySlot, high = multiplyDivideHigh, low = multiplyDivideLow
        return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 32) { before in
            before.baseAddress!.initialize(from: generalRegisters, count: 32)
            var length = 0
            while length < IdleLoopDetector.longestLoop {
                let step = executeQuickly(1)
                length += step.count
                guard step.count == 1, step.hasOnlyRead else { break }
                if programCounter == start, nextProgramCounter == next, nextInstructionIsInDelaySlot == isDelaySlot,
                   multiplyDivideHigh == high, multiplyDivideLow == low, memcmp(before.baseAddress!, generalRegisters, 32 * 8) == 0 {
                    let rounds = max(0, min(budget - length, instructionsBeforeTimer)) / length
                    passTime(instructions: rounds * length)
                    idleInstructionCount &+= UInt64(length + rounds * length)
                    return length + rounds * length
                }
            }
            idleLoop.pause = 16
            return length
        }
    }

    /// Stops after `budget` instructions or before the first that needs the exact way.
    private func executeQuickly(_ budget: Int) -> (count: Int, hasOnlyRead: Bool) {
        // Not with an interrupt to take, in supervisor mode or with ERL set.
        let status = cp0Status, mode = status & 0x1e
        guard !((status & 7) == 1 && (status & cp0Cause & 0xff00) != 0), status & 4 == 0, mode != 0x08, mode != 0x18 else { return (0, true) }
        let isKernel = mode != 0x10
        let limit: UInt32 = isKernel ? .max : 0x7fff_ffff
        var budget = min(budget, instructionsBeforeTimer), delayCycles = 0
        let r = generalRegisters, pages = hostPages
        var pc = programCounter, next = nextProgramCounter, isDelaySlot = nextInstructionIsInDelaySlot
        var last = currentInstructionAddress, lastWasDelaySlot = currentInstructionIsInDelaySlot
        // No page yet: bit 2 is never set in what this is compared with, whatever the address.
        var codePage: UInt32 = 4, codeOffset = 0
        var count = 0, hasOnlyRead = true

        @inline(__always) func swapped(_ pointer: UnsafeMutableRawPointer) -> UInt32 { UInt32(bigEndian: pointer.load(as: UInt32.self)) }
        @inline(__always) func extended(_ value: UInt32) -> UInt64 { UInt64(bitPattern: Int64(Int32(bitPattern: value))) }
        @inline(__always) func extendedLow(_ value: UInt64) -> UInt64 { UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: value))) }

        /// The time of a loop that counts down, if it ends before the timer.
        @inline(__always) func passBranchDelay() -> Bool {
            guard count &+ 1 &+ MIPSProcessor.branchDelayCycles <= budget else { return false }
            budget &-= MIPSProcessor.branchDelayCycles
            delayCycles &+= MIPSProcessor.branchDelayCycles
            return true
        }

        loop: while count < budget {
            if _slowPath(pc & 0xffff_f003 != codePage) {
                guard pc & 3 == 0, let host = hostAddress(pc, pages, limit: limit, isStore: false) else { break }
                codePage = pc & ~0xfff
                codeOffset = Int(bitPattern: host) &- Int(pc)
            }
            let word = UInt32(bigEndian: UnsafePointer<UInt32>(bitPattern: codeOffset &+ Int(pc)).unsafelyUnwrapped.pointee)
            let s = Int(truncatingIfNeeded: (word &>> 21) & 31), t = Int(truncatingIfNeeded: (word &>> 16) & 31)
            let immediate = UInt64(bitPattern: Int64(Int16(truncatingIfNeeded: word)))
            var target = next &+ 4, branches = false

            @inline(__always) func branch(_ condition: Bool) {
                if condition { target = next &+ UInt32(truncatingIfNeeded: immediate) &<< 2 }
                branches = true
            }
            /// Not taken, its delay slot is passed over.
            @inline(__always) func branchLikely(_ condition: Bool) {
                if condition { branch(true) } else { next = next &+ 4; target = next &+ 4 }
            }
            @inline(__always) func address(alignment: UInt32, isStore: Bool = false) -> UnsafeMutableRawPointer? {
                let place = UInt32(truncatingIfNeeded: r[s] &+ immediate)
                guard place & (alignment - 1) == 0 else { return nil }
                return hostAddress(place, pages, limit: limit, isStore: isStore)
            }

            switch word &>> 26 {
            case 0x00:
                let a = r[s], b = r[t], d = Int(truncatingIfNeeded: (word &>> 11) & 31), shift = (word &>> 6) & 31
                switch word & 0x3f {
                case 0x00: r[d] = extended(UInt32(truncatingIfNeeded: b) &<< shift)
                case 0x02: r[d] = extended(UInt32(truncatingIfNeeded: b) &>> shift)
                case 0x03: r[d] = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: b) &>> Int32(bitPattern: shift)))
                case 0x04: r[d] = extended(UInt32(truncatingIfNeeded: b) &<< UInt32(truncatingIfNeeded: a))
                case 0x06: r[d] = extended(UInt32(truncatingIfNeeded: b) &>> UInt32(truncatingIfNeeded: a))
                case 0x07: r[d] = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: b) &>> Int32(truncatingIfNeeded: a)))
                case 0x08: target = UInt32(truncatingIfNeeded: a); branches = true
                case 0x09: target = UInt32(truncatingIfNeeded: a); branches = true; r[d] = extended(next &+ 4)
                case 0x0f: break
                case 0x10: r[d] = multiplyDivideHigh
                case 0x11: multiplyDivideHigh = a
                case 0x12: r[d] = multiplyDivideLow
                case 0x13: multiplyDivideLow = a
                case 0x14: r[d] = b &<< a
                case 0x16: r[d] = b &>> a
                case 0x17: r[d] = UInt64(bitPattern: Int64(bitPattern: b) &>> Int64(bitPattern: a))
                case 0x18:
                    let product = Int64(Int32(truncatingIfNeeded: a)) &* Int64(Int32(truncatingIfNeeded: b))
                    multiplyDivideLow = extendedLow(UInt64(bitPattern: product))
                    multiplyDivideHigh = UInt64(bitPattern: product &>> 32)
                case 0x19:
                    let product = (a & 0xffff_ffff) &* (b & 0xffff_ffff)
                    multiplyDivideLow = extendedLow(product)
                    multiplyDivideHigh = extendedLow(product &>> 32)
                case 0x1a:
                    let divisor = Int32(truncatingIfNeeded: b)
                    // The largest negative number by -1 overflows.
                    guard divisor != 0, divisor != -1 else { break loop }
                    let dividend = Int32(truncatingIfNeeded: a)
                    multiplyDivideLow = UInt64(bitPattern: Int64(dividend / divisor))
                    multiplyDivideHigh = UInt64(bitPattern: Int64(dividend % divisor))
                case 0x1b:
                    let divisor = UInt32(truncatingIfNeeded: b), dividend = UInt32(truncatingIfNeeded: a)
                    guard divisor != 0 else { break loop }
                    multiplyDivideLow = extended(dividend / divisor)
                    multiplyDivideHigh = extended(dividend % divisor)
                case 0x20:
                    let (sum, overflow) = Int32(truncatingIfNeeded: a).addingReportingOverflow(Int32(truncatingIfNeeded: b))
                    guard !overflow else { break loop }
                    r[d] = UInt64(bitPattern: Int64(sum))
                case 0x21: r[d] = extendedLow(a &+ b)
                case 0x22:
                    let (difference, overflow) = Int32(truncatingIfNeeded: a).subtractingReportingOverflow(Int32(truncatingIfNeeded: b))
                    guard !overflow else { break loop }
                    r[d] = UInt64(bitPattern: Int64(difference))
                case 0x23: r[d] = extendedLow(a &- b)
                case 0x24: r[d] = a & b
                case 0x25: r[d] = a | b
                case 0x26: r[d] = a ^ b
                case 0x27: r[d] = ~(a | b)
                case 0x2a: r[d] = Int64(bitPattern: a) < Int64(bitPattern: b) ? 1 : 0
                case 0x2b: r[d] = a < b ? 1 : 0
                case 0x2d: r[d] = a &+ b
                case 0x2f: r[d] = a &- b
                case 0x38: r[d] = b &<< UInt64(shift)
                case 0x3a: r[d] = b &>> UInt64(shift)
                case 0x3b: r[d] = UInt64(bitPattern: Int64(bitPattern: b) &>> Int64(shift))
                case 0x3c: r[d] = b &<< UInt64(shift &+ 32)
                case 0x3e: r[d] = b &>> UInt64(shift &+ 32)
                case 0x3f: r[d] = UInt64(bitPattern: Int64(bitPattern: b) &>> Int64(shift &+ 32))
                default: break loop
                }
            case 0x01:
                let isNegative = Int64(bitPattern: r[s]) < 0
                switch t {
                case 0x00: branch(isNegative)
                case 0x01: branch(!isNegative)
                case 0x02: branchLikely(isNegative)
                case 0x03: branchLikely(!isNegative)
                case 0x10: r[31] = extended(next &+ 4); branch(isNegative)
                case 0x11: r[31] = extended(next &+ 4); branch(!isNegative)
                default: break loop
                }
            case 0x02: target = next & 0xf000_0000 | (word & 0x03ff_ffff) &<< 2; branches = true
            case 0x03: r[31] = extended(next &+ 4); target = next & 0xf000_0000 | (word & 0x03ff_ffff) &<< 2; branches = true
            case 0x04: branch(r[s] == r[t])
            case 0x05:
                let isTaken = r[s] != r[t]
                if _slowPath(isTaken && word & 0xffff == 0xffff) { guard passBranchDelay() else { break loop } }
                branch(isTaken)
            case 0x06: branch(Int64(bitPattern: r[s]) <= 0)
            case 0x07:
                let isTaken = Int64(bitPattern: r[s]) > 0
                if _slowPath(isTaken && word & 0xffff == 0xffff) { guard passBranchDelay() else { break loop } }
                branch(isTaken)
            case 0x08:
                let (sum, overflow) = Int32(truncatingIfNeeded: r[s]).addingReportingOverflow(Int32(truncatingIfNeeded: immediate))
                guard !overflow else { break loop }
                r[t] = UInt64(bitPattern: Int64(sum))
            case 0x09: r[t] = extendedLow(r[s] &+ immediate)
            case 0x0a: r[t] = Int64(bitPattern: r[s]) < Int64(bitPattern: immediate) ? 1 : 0
            case 0x0b: r[t] = r[s] < immediate ? 1 : 0
            case 0x0c: r[t] = r[s] & UInt64(word & 0xffff)
            case 0x0d: r[t] = r[s] | UInt64(word & 0xffff)
            case 0x0e: r[t] = r[s] ^ UInt64(word & 0xffff)
            case 0x0f: r[t] = extended(word &<< 16)
            case 0x10:
                // MFC0, but for Random and Count, which move with every instruction.
                let register = Int((word &>> 11) & 31)
                guard isKernel, s == 0, register != 1, register != 9 else { break loop }
                r[t] = extended(readCoprocessorZeroRegister(register))
            case 0x11:
                hasOnlyRead = false
                if s == 8 {
                    guard status & 0x2000_0000 != 0 else { break loop }
                    let condition = floatingPointConditionFlag == (t & 1 != 0)
                    if t & 2 == 0 { branch(condition) } else { branchLikely(condition) }
                } else {
                    // What it throws, it throws before it has changed anything but the
                    // cause bits, which the exact way then sets to the same again.
                    do { try executeFloatingPointInstruction(word) } catch { break loop }
                }
            case 0x14: branchLikely(r[s] == r[t])
            case 0x15: branchLikely(r[s] != r[t])
            case 0x16: branchLikely(Int64(bitPattern: r[s]) <= 0)
            case 0x17: branchLikely(Int64(bitPattern: r[s]) > 0)
            case 0x19: r[t] = r[s] &+ immediate
            case 0x20:
                guard let place = address(alignment: 1) else { break loop }
                r[t] = UInt64(bitPattern: Int64(place.load(as: Int8.self)))
            case 0x21:
                guard let place = address(alignment: 2) else { break loop }
                r[t] = UInt64(bitPattern: Int64(Int16(bigEndian: place.load(as: Int16.self))))
            case 0x22:
                let start = UInt32(truncatingIfNeeded: r[s] &+ immediate), shift = UInt64(start & 3) &* 8
                guard let place = hostAddress(start & ~3, pages, limit: limit, isStore: false) else { break loop }
                r[t] = extendedLow(r[t] & (1 &<< shift &- 1) | UInt64(swapped(place)) &<< shift)
            case 0x23:
                guard let place = address(alignment: 4) else { break loop }
                r[t] = extended(swapped(place))
            case 0x24:
                guard let place = address(alignment: 1) else { break loop }
                r[t] = UInt64(place.load(as: UInt8.self))
            case 0x25:
                guard let place = address(alignment: 2) else { break loop }
                r[t] = UInt64(UInt16(bigEndian: place.load(as: UInt16.self)))
            case 0x26:
                let start = UInt32(truncatingIfNeeded: r[s] &+ immediate), shift = UInt64(3 &- start & 3) &* 8
                guard let place = hostAddress(start & ~3, pages, limit: limit, isStore: false) else { break loop }
                r[t] = extendedLow(r[t] & ~(0xffff_ffff &>> shift) | UInt64(swapped(place)) &>> shift)
            case 0x27:
                guard let place = address(alignment: 4) else { break loop }
                r[t] = UInt64(swapped(place))
            case 0x28:
                guard let place = address(alignment: 1, isStore: true) else { break loop }
                place.storeBytes(of: UInt8(truncatingIfNeeded: r[t]), as: UInt8.self)
                hasOnlyRead = false
            case 0x29:
                guard let place = address(alignment: 2, isStore: true) else { break loop }
                place.storeBytes(of: UInt16(truncatingIfNeeded: r[t]).bigEndian, as: UInt16.self)
                hasOnlyRead = false
            case 0x2a:
                let start = UInt32(truncatingIfNeeded: r[s] &+ immediate), shift = (start & 3) &* 8
                guard let place = hostAddress(start & ~3, pages, limit: limit, isStore: true) else { break loop }
                let merged = swapped(place) & ~(UInt32.max &>> shift) | UInt32(truncatingIfNeeded: r[t]) &>> shift
                place.storeBytes(of: merged.bigEndian, as: UInt32.self)
                hasOnlyRead = false
            case 0x2b:
                guard let place = address(alignment: 4, isStore: true) else { break loop }
                place.storeBytes(of: UInt32(truncatingIfNeeded: r[t]).bigEndian, as: UInt32.self)
                hasOnlyRead = false
            case 0x2e:
                let start = UInt32(truncatingIfNeeded: r[s] &+ immediate), shift = (3 &- start & 3) &* 8
                guard let place = hostAddress(start & ~3, pages, limit: limit, isStore: true) else { break loop }
                let merged = swapped(place) & (1 &<< shift &- 1) | UInt32(truncatingIfNeeded: r[t]) &<< shift
                place.storeBytes(of: merged.bigEndian, as: UInt32.self)
                hasOnlyRead = false
            case 0x31:
                guard status & 0x2000_0000 != 0, let place = address(alignment: 4) else { break loop }
                writeSingleWordToFloatingRegister(t, swapped(place))
                hasOnlyRead = false
            case 0x35:
                guard status & 0x2000_0000 != 0, let place = address(alignment: 8) else { break loop }
                writeDoublewordToFloatingRegister(t, UInt64(bigEndian: place.load(as: UInt64.self)))
                hasOnlyRead = false
            case 0x37:
                guard let place = address(alignment: 8) else { break loop }
                r[t] = UInt64(bigEndian: place.load(as: UInt64.self))
            case 0x39:
                guard status & 0x2000_0000 != 0, let place = address(alignment: 4, isStore: true) else { break loop }
                place.storeBytes(of: readSingleWordFromFloatingRegister(t).bigEndian, as: UInt32.self)
                hasOnlyRead = false
            case 0x3d:
                guard status & 0x2000_0000 != 0, let place = address(alignment: 8, isStore: true) else { break loop }
                place.storeBytes(of: readDoublewordFromFloatingRegister(t).bigEndian, as: UInt64.self)
                hasOnlyRead = false
            case 0x3f:
                guard let place = address(alignment: 8, isStore: true) else { break loop }
                place.storeBytes(of: r[t].bigEndian, as: UInt64.self)
                hasOnlyRead = false
            default: break loop
            }
            r[0] = 0
            (last, lastWasDelaySlot) = (pc, isDelaySlot)
            (pc, next, isDelaySlot) = (next, target, branches)
            count &+= 1
        }
        (programCounter, nextProgramCounter, nextInstructionIsInDelaySlot) = (pc, next, isDelaySlot)
        (currentInstructionAddress, currentInstructionIsInDelaySlot) = (last, lastWasDelaySlot)
        passTime(instructions: count &+ delayCycles)
        return (count, hasOnlyRead)
    }
}
