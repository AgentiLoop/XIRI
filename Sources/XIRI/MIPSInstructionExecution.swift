// MIPSInstructionExecution.swift
// Integer, branch, load/store and CP0 instructions of the MIPS III set as
// implemented by the R4000 (R4000 User's Manual, appendix A and chapter 5).

import Foundation

extension MIPSProcessor {
    @inline(__always) func registerSourceIndex(_ word: UInt32) -> Int { Int((word >> 21) & 31) }
    @inline(__always) func registerTargetIndex(_ word: UInt32) -> Int { Int((word >> 16) & 31) }
    @inline(__always) func registerDestinationIndex(_ word: UInt32) -> Int { Int((word >> 11) & 31) }
    @inline(__always) func shiftAmountField(_ word: UInt32) -> UInt32 { (word >> 6) & 31 }
    @inline(__always) func signExtendedImmediate(_ word: UInt32) -> UInt64 {
        UInt64(bitPattern: Int64(Int16(truncatingIfNeeded: word)))
    }
    @inline(__always) func zeroExtendedImmediate(_ word: UInt32) -> UInt64 { UInt64(word & 0xffff) }
    @inline(__always) func effectiveAddress(_ word: UInt32) -> UInt32 {
        UInt32(truncatingIfNeeded: generalRegisters[registerSourceIndex(word)] &+ signExtendedImmediate(word))
    }

    @inline(__always) func takeBranch(offsetFrom word: UInt32) {
        // programCounter already holds the delay-slot address.
        nextProgramCounter = programCounter &+ UInt32(truncatingIfNeeded: Int32(Int16(truncatingIfNeeded: word)) << 2)
        nextInstructionIsInDelaySlot = true
    }

    @inline(__always) func branchConditionally(_ condition: Bool, _ word: UInt32) {
        if condition { takeBranch(offsetFrom: word) } else { nextInstructionIsInDelaySlot = true }
    }

    @inline(__always) func branchLikely(_ condition: Bool, _ word: UInt32) {
        if condition {
            takeBranch(offsetFrom: word)
        } else {
            // Not taken: the delay slot instruction is nullified.
            programCounter = nextProgramCounter
            nextProgramCounter = programCounter &+ 4
        }
    }

    /// The R4000's pipeline loses two cycles with a taken branch, besides the
    /// delay slot. Only BNE and BGTZ to themselves are charged for it: loops
    /// that count down to let time pass, by which software measures the clock.
    func passBranchDelay() {
        executedInstructionCount &+= UInt64(MIPSProcessor.branchDelayCycles)
        cp0Count &+= 1
        if cp0Count == cp0Compare { cp0Cause |= 0x8000 }
    }
    static let branchDelayCycles = 2

    @inline(__always) func requireCoprocessorZeroUsable() throws(MIPSException) {
        if !isInKernelMode && (cp0Status & 0x1000_0000) == 0 {
            throw MIPSException(code: .coprocessorUnusable, coprocessorNumber: 0)
        }
    }

    // MARK: Dispatch

    @inline(__always)
    func executeInstruction(_ word: UInt32) throws(MIPSException) {
        let registers = generalRegisters
        let primaryOpcode = word >> 26
        switch primaryOpcode {
        case 0x00: try executeSpecialInstruction(word)
        case 0x01: try executeRegisterImmediateInstruction(word)
        case 0x02: // J
            nextProgramCounter = (programCounter & 0xf000_0000) | ((word & 0x03ff_ffff) << 2)
            nextInstructionIsInDelaySlot = true
        case 0x03: // JAL
            registers[31] = MIPSProcessor.signExtendWord(programCounter &+ 4)
            nextProgramCounter = (programCounter & 0xf000_0000) | ((word & 0x03ff_ffff) << 2)
            nextInstructionIsInDelaySlot = true
        case 0x04: branchConditionally(registers[registerSourceIndex(word)] == registers[registerTargetIndex(word)], word)
        case 0x05:
            let isTaken = registers[registerSourceIndex(word)] != registers[registerTargetIndex(word)]
            branchConditionally(isTaken, word)
            if isTaken, word & 0xffff == 0xffff { passBranchDelay() }
        case 0x06: branchConditionally(Int64(bitPattern: registers[registerSourceIndex(word)]) <= 0, word)
        case 0x07:
            let isTaken = Int64(bitPattern: registers[registerSourceIndex(word)]) > 0
            branchConditionally(isTaken, word)
            if isTaken, word & 0xffff == 0xffff { passBranchDelay() }
        case 0x08: // ADDI
            let (sum, overflow) = Int32(truncatingIfNeeded: registers[registerSourceIndex(word)])
                .addingReportingOverflow(Int32(Int16(truncatingIfNeeded: word)))
            if overflow { throw MIPSException(code: .arithmeticOverflow) }
            registers[registerTargetIndex(word)] = UInt64(bitPattern: Int64(sum))
        case 0x09: // ADDIU
            registers[registerTargetIndex(word)] = MIPSProcessor.signExtendLowWord(registers[registerSourceIndex(word)] &+ signExtendedImmediate(word))
        case 0x0a: // SLTI
            registers[registerTargetIndex(word)] = Int64(bitPattern: registers[registerSourceIndex(word)]) < Int64(bitPattern: signExtendedImmediate(word)) ? 1 : 0
        case 0x0b: // SLTIU
            registers[registerTargetIndex(word)] = registers[registerSourceIndex(word)] < signExtendedImmediate(word) ? 1 : 0
        case 0x0c: registers[registerTargetIndex(word)] = registers[registerSourceIndex(word)] & zeroExtendedImmediate(word)
        case 0x0d: registers[registerTargetIndex(word)] = registers[registerSourceIndex(word)] | zeroExtendedImmediate(word)
        case 0x0e: registers[registerTargetIndex(word)] = registers[registerSourceIndex(word)] ^ zeroExtendedImmediate(word)
        case 0x0f: registers[registerTargetIndex(word)] = MIPSProcessor.signExtendWord(word << 16)
        case 0x10: try executeCoprocessorZeroInstruction(word)
        case 0x11: try executeFloatingPointInstruction(word)
        case 0x12, 0x13:
            throw MIPSException(code: .coprocessorUnusable, coprocessorNumber: primaryOpcode == 0x12 ? 2 : 3)
        case 0x14: branchLikely(registers[registerSourceIndex(word)] == registers[registerTargetIndex(word)], word)
        case 0x15: branchLikely(registers[registerSourceIndex(word)] != registers[registerTargetIndex(word)], word)
        case 0x16: branchLikely(Int64(bitPattern: registers[registerSourceIndex(word)]) <= 0, word)
        case 0x17: branchLikely(Int64(bitPattern: registers[registerSourceIndex(word)]) > 0, word)
        case 0x18: // DADDI
            let (sum, overflow) = Int64(bitPattern: registers[registerSourceIndex(word)])
                .addingReportingOverflow(Int64(Int16(truncatingIfNeeded: word)))
            if overflow { throw MIPSException(code: .arithmeticOverflow) }
            registers[registerTargetIndex(word)] = UInt64(bitPattern: sum)
        case 0x19: registers[registerTargetIndex(word)] = registers[registerSourceIndex(word)] &+ signExtendedImmediate(word)
        case 0x1a: try executeLoadDoublewordLeft(word)
        case 0x1b: try executeLoadDoublewordRight(word)
        case 0x1f:
            if let handler = firmwareServiceCallHandler, handler(self, word & 0x03ff_ffff) { return }
            throw MIPSException(code: .reservedInstruction)
        case 0x20: // LB
            let value = try loadByte(effectiveAddress(word))
            registers[registerTargetIndex(word)] = UInt64(bitPattern: Int64(Int8(bitPattern: value)))
        case 0x21: // LH
            let value = try loadHalfword(effectiveAddress(word))
            registers[registerTargetIndex(word)] = UInt64(bitPattern: Int64(Int16(bitPattern: value)))
        case 0x22: try executeLoadWordLeft(word)
        case 0x23: // LW
            registers[registerTargetIndex(word)] = MIPSProcessor.signExtendWord(try loadWord(effectiveAddress(word)))
        case 0x24: registers[registerTargetIndex(word)] = UInt64(try loadByte(effectiveAddress(word)))
        case 0x25: registers[registerTargetIndex(word)] = UInt64(try loadHalfword(effectiveAddress(word)))
        case 0x26: try executeLoadWordRight(word)
        case 0x27: registers[registerTargetIndex(word)] = UInt64(try loadWord(effectiveAddress(word)))
        case 0x28: try storeByte(effectiveAddress(word), UInt8(truncatingIfNeeded: registers[registerTargetIndex(word)]))
        case 0x29: try storeHalfword(effectiveAddress(word), UInt16(truncatingIfNeeded: registers[registerTargetIndex(word)]))
        case 0x2a: try executeStoreWordLeft(word)
        case 0x2b: try storeWord(effectiveAddress(word), UInt32(truncatingIfNeeded: registers[registerTargetIndex(word)]))
        case 0x2c: try executeStoreDoublewordLeft(word)
        case 0x2d: try executeStoreDoublewordRight(word)
        case 0x2e: try executeStoreWordRight(word)
        case 0x2f: // CACHE: data is never cached, so only secondary tag probes have an effect.
            try requireCoprocessorZeroUsable()
            executeCacheOperation(word)
        case 0x30: // LL
            let address = effectiveAddress(word)
            registers[registerTargetIndex(word)] = MIPSProcessor.signExtendWord(try loadWord(address))
            loadLinkedBit = true
            cp0LoadLinkedAddress = address
        case 0x31: try executeLoadWordToFloatingPoint(word)
        case 0x34: // LLD
            let address = effectiveAddress(word)
            registers[registerTargetIndex(word)] = try loadDoubleword(address)
            loadLinkedBit = true
            cp0LoadLinkedAddress = address
        case 0x35: try executeLoadDoublewordToFloatingPoint(word)
        case 0x37: registers[registerTargetIndex(word)] = try loadDoubleword(effectiveAddress(word))
        case 0x38: // SC
            let targetIndex = registerTargetIndex(word)
            if loadLinkedBit {
                try storeWord(effectiveAddress(word), UInt32(truncatingIfNeeded: registers[targetIndex]))
                registers[targetIndex] = 1
            } else {
                registers[targetIndex] = 0
            }
        case 0x39: try executeStoreWordFromFloatingPoint(word)
        case 0x3c: // SCD
            let targetIndex = registerTargetIndex(word)
            if loadLinkedBit {
                try storeDoubleword(effectiveAddress(word), registers[targetIndex])
                registers[targetIndex] = 1
            } else {
                registers[targetIndex] = 0
            }
        case 0x3d: try executeStoreDoublewordFromFloatingPoint(word)
        case 0x3f: try storeDoubleword(effectiveAddress(word), registers[registerTargetIndex(word)])
        case 0x32, 0x36, 0x3a, 0x3e:
            throw MIPSException(code: .coprocessorUnusable, coprocessorNumber: 2)
        default:
            throw MIPSException(code: .reservedInstruction)
        }
    }

    // MARK: CACHE

    /// Operation field bits 20:18, cache field bits 17:16 (3 = secondary).
    /// Software sizes the secondary cache by storing a zero tag at index 0
    /// and loading tags at increasing power-of-two offsets until the zero
    /// comes back (the index has wrapped), so Index Load Tag and Index Store
    /// Tag on the secondary cache are modelled. Everything else is a no-op.
    func executeCacheOperation(_ word: UInt32) {
        let cacheSelect = (word >> 16) & 3
        let operation = (word >> 18) & 7
        guard cacheSelect == 3 else { return }
        let lineIndex = (effectiveAddress(word) % MIPSProcessor.secondaryCacheSizeInBytes) / MIPSProcessor.secondaryCacheLineSizeInBytes
        switch operation {
        case 1: // Index Load Tag
            cp0TagLow = secondaryCacheStoredTags[lineIndex] ?? 0x0000_1c00 // valid, clean-exclusive
        case 2: // Index Store Tag
            secondaryCacheStoredTags[lineIndex] = cp0TagLow
        default:
            break
        }
    }

    // MARK: SPECIAL

    @inline(__always)
    func executeSpecialInstruction(_ word: UInt32) throws(MIPSException) {
        let registers = generalRegisters
        let sourceValue = registers[registerSourceIndex(word)]
        let targetValue = registers[registerTargetIndex(word)]
        let destinationIndex = registerDestinationIndex(word)
        switch word & 0x3f {
        case 0x00: registers[destinationIndex] = MIPSProcessor.signExtendWord(UInt32(truncatingIfNeeded: targetValue) << shiftAmountField(word))
        case 0x02: registers[destinationIndex] = MIPSProcessor.signExtendWord(UInt32(truncatingIfNeeded: targetValue) >> shiftAmountField(word))
        case 0x03: registers[destinationIndex] = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: targetValue) >> Int32(shiftAmountField(word))))
        case 0x04: registers[destinationIndex] = MIPSProcessor.signExtendWord(UInt32(truncatingIfNeeded: targetValue) << UInt32(sourceValue & 31))
        case 0x06: registers[destinationIndex] = MIPSProcessor.signExtendWord(UInt32(truncatingIfNeeded: targetValue) >> UInt32(sourceValue & 31))
        case 0x07: registers[destinationIndex] = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: targetValue) >> Int32(sourceValue & 31)))
        case 0x08: // JR
            nextProgramCounter = UInt32(truncatingIfNeeded: sourceValue)
            nextInstructionIsInDelaySlot = true
        case 0x09: // JALR
            nextProgramCounter = UInt32(truncatingIfNeeded: sourceValue)
            registers[destinationIndex] = MIPSProcessor.signExtendWord(programCounter &+ 4)
            nextInstructionIsInDelaySlot = true
        case 0x0c: throw MIPSException(code: .systemCall)
        case 0x0d: throw MIPSException(code: .breakpoint)
        case 0x0f: break // SYNC
        case 0x10: registers[destinationIndex] = multiplyDivideHigh
        case 0x11: multiplyDivideHigh = sourceValue
        case 0x12: registers[destinationIndex] = multiplyDivideLow
        case 0x13: multiplyDivideLow = sourceValue
        case 0x14: registers[destinationIndex] = targetValue << (sourceValue & 63)
        case 0x16: registers[destinationIndex] = targetValue >> (sourceValue & 63)
        case 0x17: registers[destinationIndex] = UInt64(bitPattern: Int64(bitPattern: targetValue) >> Int64(sourceValue & 63))
        case 0x18: // MULT
            let product = Int64(Int32(truncatingIfNeeded: sourceValue)) * Int64(Int32(truncatingIfNeeded: targetValue))
            multiplyDivideLow = MIPSProcessor.signExtendLowWord(UInt64(bitPattern: product))
            multiplyDivideHigh = MIPSProcessor.signExtendLowWord(UInt64(bitPattern: product >> 32))
        case 0x19: // MULTU
            let product = UInt64(UInt32(truncatingIfNeeded: sourceValue)) * UInt64(UInt32(truncatingIfNeeded: targetValue))
            multiplyDivideLow = MIPSProcessor.signExtendLowWord(product)
            multiplyDivideHigh = MIPSProcessor.signExtendLowWord(product >> 32)
        case 0x1a: // DIV
            let dividend = Int32(truncatingIfNeeded: sourceValue)
            let divisor = Int32(truncatingIfNeeded: targetValue)
            if divisor != 0 {
                let (quotient, quotientOverflow) = dividend.dividedReportingOverflow(by: divisor)
                let (remainder, _) = dividend.remainderReportingOverflow(dividingBy: divisor)
                multiplyDivideLow = UInt64(bitPattern: Int64(quotientOverflow ? dividend : quotient))
                multiplyDivideHigh = UInt64(bitPattern: Int64(quotientOverflow ? 0 : remainder))
            }
        case 0x1b: // DIVU
            let dividend = UInt32(truncatingIfNeeded: sourceValue)
            let divisor = UInt32(truncatingIfNeeded: targetValue)
            if divisor != 0 {
                multiplyDivideLow = MIPSProcessor.signExtendWord(dividend / divisor)
                multiplyDivideHigh = MIPSProcessor.signExtendWord(dividend % divisor)
            }
        case 0x1c: // DMULT
            let product = Int64(bitPattern: sourceValue).multipliedFullWidth(by: Int64(bitPattern: targetValue))
            multiplyDivideHigh = UInt64(bitPattern: product.high)
            multiplyDivideLow = product.low
        case 0x1d: // DMULTU
            let product = sourceValue.multipliedFullWidth(by: targetValue)
            multiplyDivideHigh = product.high
            multiplyDivideLow = product.low
        case 0x1e: // DDIV
            let dividend = Int64(bitPattern: sourceValue)
            let divisor = Int64(bitPattern: targetValue)
            if divisor != 0 {
                let (quotient, quotientOverflow) = dividend.dividedReportingOverflow(by: divisor)
                let (remainder, _) = dividend.remainderReportingOverflow(dividingBy: divisor)
                multiplyDivideLow = UInt64(bitPattern: quotientOverflow ? dividend : quotient)
                multiplyDivideHigh = UInt64(bitPattern: quotientOverflow ? 0 : remainder)
            }
        case 0x1f: // DDIVU
            if targetValue != 0 {
                multiplyDivideLow = sourceValue / targetValue
                multiplyDivideHigh = sourceValue % targetValue
            }
        case 0x20: // ADD
            let (sum, overflow) = Int32(truncatingIfNeeded: sourceValue).addingReportingOverflow(Int32(truncatingIfNeeded: targetValue))
            if overflow { throw MIPSException(code: .arithmeticOverflow) }
            registers[destinationIndex] = UInt64(bitPattern: Int64(sum))
        case 0x21: registers[destinationIndex] = MIPSProcessor.signExtendLowWord(sourceValue &+ targetValue)
        case 0x22: // SUB
            let (difference, overflow) = Int32(truncatingIfNeeded: sourceValue).subtractingReportingOverflow(Int32(truncatingIfNeeded: targetValue))
            if overflow { throw MIPSException(code: .arithmeticOverflow) }
            registers[destinationIndex] = UInt64(bitPattern: Int64(difference))
        case 0x23: registers[destinationIndex] = MIPSProcessor.signExtendLowWord(sourceValue &- targetValue)
        case 0x24: registers[destinationIndex] = sourceValue & targetValue
        case 0x25: registers[destinationIndex] = sourceValue | targetValue
        case 0x26: registers[destinationIndex] = sourceValue ^ targetValue
        case 0x27: registers[destinationIndex] = ~(sourceValue | targetValue)
        case 0x2a: registers[destinationIndex] = Int64(bitPattern: sourceValue) < Int64(bitPattern: targetValue) ? 1 : 0
        case 0x2b: registers[destinationIndex] = sourceValue < targetValue ? 1 : 0
        case 0x2c: // DADD
            let (sum, overflow) = Int64(bitPattern: sourceValue).addingReportingOverflow(Int64(bitPattern: targetValue))
            if overflow { throw MIPSException(code: .arithmeticOverflow) }
            registers[destinationIndex] = UInt64(bitPattern: sum)
        case 0x2d: registers[destinationIndex] = sourceValue &+ targetValue
        case 0x2e: // DSUB
            let (difference, overflow) = Int64(bitPattern: sourceValue).subtractingReportingOverflow(Int64(bitPattern: targetValue))
            if overflow { throw MIPSException(code: .arithmeticOverflow) }
            registers[destinationIndex] = UInt64(bitPattern: difference)
        case 0x2f: registers[destinationIndex] = sourceValue &- targetValue
        case 0x30: if Int64(bitPattern: sourceValue) >= Int64(bitPattern: targetValue) { throw MIPSException(code: .trap) }
        case 0x31: if sourceValue >= targetValue { throw MIPSException(code: .trap) }
        case 0x32: if Int64(bitPattern: sourceValue) < Int64(bitPattern: targetValue) { throw MIPSException(code: .trap) }
        case 0x33: if sourceValue < targetValue { throw MIPSException(code: .trap) }
        case 0x34: if sourceValue == targetValue { throw MIPSException(code: .trap) }
        case 0x36: if sourceValue != targetValue { throw MIPSException(code: .trap) }
        case 0x38: registers[destinationIndex] = targetValue << UInt64(shiftAmountField(word))
        case 0x3a: registers[destinationIndex] = targetValue >> UInt64(shiftAmountField(word))
        case 0x3b: registers[destinationIndex] = UInt64(bitPattern: Int64(bitPattern: targetValue) >> Int64(shiftAmountField(word)))
        case 0x3c: registers[destinationIndex] = targetValue << UInt64(shiftAmountField(word) + 32)
        case 0x3e: registers[destinationIndex] = targetValue >> UInt64(shiftAmountField(word) + 32)
        case 0x3f: registers[destinationIndex] = UInt64(bitPattern: Int64(bitPattern: targetValue) >> Int64(shiftAmountField(word) + 32))
        default:
            throw MIPSException(code: .reservedInstruction)
        }
    }

    // MARK: REGIMM

    func executeRegisterImmediateInstruction(_ word: UInt32) throws(MIPSException) {
        let sourceValue = generalRegisters[registerSourceIndex(word)]
        let sourceIsNegative = Int64(bitPattern: sourceValue) < 0
        let immediate = signExtendedImmediate(word)
        let returnAddress = MIPSProcessor.signExtendWord(programCounter &+ 4)
        switch (word >> 16) & 31 {
        case 0x00: branchConditionally(sourceIsNegative, word)
        case 0x01: branchConditionally(!sourceIsNegative, word)
        case 0x02: branchLikely(sourceIsNegative, word)
        case 0x03: branchLikely(!sourceIsNegative, word)
        case 0x08: if Int64(bitPattern: sourceValue) >= Int64(bitPattern: immediate) { throw MIPSException(code: .trap) }
        case 0x09: if sourceValue >= immediate { throw MIPSException(code: .trap) }
        case 0x0a: if Int64(bitPattern: sourceValue) < Int64(bitPattern: immediate) { throw MIPSException(code: .trap) }
        case 0x0b: if sourceValue < immediate { throw MIPSException(code: .trap) }
        case 0x0c: if sourceValue == immediate { throw MIPSException(code: .trap) }
        case 0x0e: if sourceValue != immediate { throw MIPSException(code: .trap) }
        case 0x10: generalRegisters[31] = returnAddress; branchConditionally(sourceIsNegative, word)
        case 0x11: generalRegisters[31] = returnAddress; branchConditionally(!sourceIsNegative, word)
        case 0x12: generalRegisters[31] = returnAddress; branchLikely(sourceIsNegative, word)
        case 0x13: generalRegisters[31] = returnAddress; branchLikely(!sourceIsNegative, word)
        default: throw MIPSException(code: .reservedInstruction)
        }
    }

    // MARK: Unaligned loads and stores (big-endian byte order)

    func executeLoadWordLeft(_ word: UInt32) throws(MIPSException) {
        let address = effectiveAddress(word)
        let byteOffset = UInt64(address & 3)
        let memoryWord = UInt64(try loadWord(address & ~3))
        let targetIndex = registerTargetIndex(word)
        let keptLowBytes = generalRegisters[targetIndex] & ((UInt64(1) << (8 * byteOffset)) - 1)
        generalRegisters[targetIndex] = MIPSProcessor.signExtendLowWord(keptLowBytes | ((memoryWord << (8 * byteOffset)) & 0xffff_ffff))
    }

    func executeLoadWordRight(_ word: UInt32) throws(MIPSException) {
        let address = effectiveAddress(word)
        let rightShift = 8 * (3 - UInt64(address & 3))
        let memoryWord = UInt64(try loadWord(address & ~3))
        let targetIndex = registerTargetIndex(word)
        let replacedMask = UInt64(0xffff_ffff) >> rightShift
        let merged = (generalRegisters[targetIndex] & ~replacedMask & 0xffff_ffff) | (memoryWord >> rightShift)
        generalRegisters[targetIndex] = MIPSProcessor.signExtendLowWord(merged)
    }

    func executeStoreWordLeft(_ word: UInt32) throws(MIPSException) {
        let address = effectiveAddress(word)
        let byteOffset = UInt64(address & 3)
        let alignedAddress = address & ~3
        let memoryWord = UInt64(try loadWord(alignedAddress))
        let registerWord = generalRegisters[registerTargetIndex(word)] & 0xffff_ffff
        let storedMask = UInt64(0xffff_ffff) >> (8 * byteOffset)
        let merged = (memoryWord & ~storedMask & 0xffff_ffff) | (registerWord >> (8 * byteOffset))
        try storeWord(alignedAddress, UInt32(truncatingIfNeeded: merged))
    }

    func executeStoreWordRight(_ word: UInt32) throws(MIPSException) {
        let address = effectiveAddress(word)
        let leftShift = 8 * (3 - UInt64(address & 3))
        let alignedAddress = address & ~3
        let memoryWord = UInt64(try loadWord(alignedAddress))
        let registerWord = generalRegisters[registerTargetIndex(word)] & 0xffff_ffff
        let keptMask = (UInt64(1) << leftShift) - 1
        let merged = (memoryWord & keptMask) | ((registerWord << leftShift) & 0xffff_ffff)
        try storeWord(alignedAddress, UInt32(truncatingIfNeeded: merged))
    }

    func executeLoadDoublewordLeft(_ word: UInt32) throws(MIPSException) {
        let address = effectiveAddress(word)
        let byteOffset = UInt64(address & 7)
        let memoryDoubleword = try loadDoubleword(address & ~7)
        let targetIndex = registerTargetIndex(word)
        let keptLowBytes = byteOffset == 0 ? 0 : generalRegisters[targetIndex] & ((UInt64(1) << (8 * byteOffset)) - 1)
        generalRegisters[targetIndex] = keptLowBytes | (memoryDoubleword << (8 * byteOffset))
    }

    func executeLoadDoublewordRight(_ word: UInt32) throws(MIPSException) {
        let address = effectiveAddress(word)
        let rightShift = 8 * (7 - UInt64(address & 7))
        let memoryDoubleword = try loadDoubleword(address & ~7)
        let targetIndex = registerTargetIndex(word)
        let replacedMask = UInt64.max >> rightShift
        generalRegisters[targetIndex] = (generalRegisters[targetIndex] & ~replacedMask) | (memoryDoubleword >> rightShift)
    }

    func executeStoreDoublewordLeft(_ word: UInt32) throws(MIPSException) {
        let address = effectiveAddress(word)
        let byteOffset = UInt64(address & 7)
        let alignedAddress = address & ~7
        let memoryDoubleword = try loadDoubleword(alignedAddress)
        let storedMask = UInt64.max >> (8 * byteOffset)
        let merged = (memoryDoubleword & ~storedMask) | (generalRegisters[registerTargetIndex(word)] >> (8 * byteOffset))
        try storeDoubleword(alignedAddress, merged)
    }

    func executeStoreDoublewordRight(_ word: UInt32) throws(MIPSException) {
        let address = effectiveAddress(word)
        let leftShift = 8 * (7 - UInt64(address & 7))
        let alignedAddress = address & ~7
        let memoryDoubleword = try loadDoubleword(alignedAddress)
        let keptMask = leftShift == 0 ? 0 : (UInt64(1) << leftShift) - 1
        let merged = (memoryDoubleword & keptMask) | (generalRegisters[registerTargetIndex(word)] << leftShift)
        try storeDoubleword(alignedAddress, merged)
    }

    // MARK: CP0

    func executeCoprocessorZeroInstruction(_ word: UInt32) throws(MIPSException) {
        try requireCoprocessorZeroUsable()
        let targetIndex = registerTargetIndex(word)
        let coprocessorRegister = registerDestinationIndex(word)
        switch (word >> 21) & 31 {
        case 0x00: generalRegisters[targetIndex] = MIPSProcessor.signExtendWord(readCoprocessorZeroRegister(coprocessorRegister))
        case 0x01: generalRegisters[targetIndex] = readCoprocessorZeroRegister64(coprocessorRegister)
        case 0x04: writeCoprocessorZeroRegister(coprocessorRegister, MIPSProcessor.signExtendLowWord(generalRegisters[targetIndex]))
        case 0x05: writeCoprocessorZeroRegister(coprocessorRegister, generalRegisters[targetIndex])
        case 0x08: // BC0: the R4000 CpCond(0) input is not connected.
            switch (word >> 16) & 31 {
            case 0: branchConditionally(true, word)
            case 1: branchConditionally(false, word)
            case 2: branchLikely(true, word)
            case 3: branchLikely(false, word)
            default: throw MIPSException(code: .reservedInstruction)
            }
        case 0x10...0x1f:
            switch word & 0x3f {
            case 0x01: readIndexedTranslationEntry()
            case 0x02: writeTranslationEntry(at: Int(cp0Index & 0x3f))
            case 0x06: writeTranslationEntry(at: Int(currentRandomRegisterValue()))
            case 0x08: probeTranslationEntries()
            case 0x18: returnFromException()
            default: throw MIPSException(code: .reservedInstruction)
            }
        default:
            throw MIPSException(code: .reservedInstruction)
        }
    }

    func currentRandomRegisterValue() -> UInt32 {
        let wiredEntries = min(cp0Wired, 47)
        let randomRange = UInt64(48 - wiredEntries)
        return 47 - UInt32(executedInstructionCount % randomRange)
    }

    func readCoprocessorZeroRegister(_ index: Int) -> UInt32 {
        UInt32(truncatingIfNeeded: readCoprocessorZeroRegister64(index))
    }

    func readCoprocessorZeroRegister64(_ index: Int) -> UInt64 {
        switch index {
        case 0: return UInt64(cp0Index)
        case 1: return UInt64(currentRandomRegisterValue())
        case 2: return cp0EntryLow0
        case 3: return cp0EntryLow1
        case 4: return cp0Context
        case 5: return UInt64(cp0PageMask)
        case 6: return UInt64(cp0Wired)
        case 8: return cp0BadVirtualAddress
        case 9: return UInt64(cp0Count)
        case 10: return cp0EntryHigh
        case 11: return UInt64(cp0Compare)
        case 12: return UInt64(cp0Status)
        case 13: return UInt64(cp0Cause)
        case 14: return cp0ExceptionProgramCounter
        case 15: return UInt64(cp0ProcessorIdentification)
        case 16: return UInt64(cp0Configuration)
        case 17: return UInt64(cp0LoadLinkedAddress >> 4)
        case 18: return UInt64(cp0WatchLow)
        case 19: return UInt64(cp0WatchHigh)
        case 20: return cp0ExtendedContext
        case 26: return UInt64(cp0ErrorCorrection)
        case 27: return UInt64(cp0CacheError)
        case 28: return UInt64(cp0TagLow)
        case 29: return UInt64(cp0TagHigh)
        case 30: return cp0ErrorExceptionProgramCounter
        default: return 0
        }
    }

    func writeCoprocessorZeroRegister(_ index: Int, _ value: UInt64) {
        let lowWord = UInt32(truncatingIfNeeded: value)
        switch index {
        case 0: cp0Index = (cp0Index & 0x8000_0000) | (lowWord & 0x3f)
        case 2: cp0EntryLow0 = value & 0x3fff_ffff
        case 3: cp0EntryLow1 = value & 0x3fff_ffff
        case 4: cp0Context = (value & ~0x7f_ffff) | (cp0Context & 0x7f_fff0)
        case 5: cp0PageMask = lowWord & 0x01ff_e000
        case 6: cp0Wired = lowWord & 0x3f
        case 9: cp0Count = lowWord
        case 10:
            let newEntryHigh = value & 0xffff_ffff_ffff_e0ff
            if (newEntryHigh & 0xff) != (cp0EntryHigh & 0xff) { flushTranslationCache() }
            cp0EntryHigh = newEntryHigh
        case 11:
            cp0Compare = lowWord
            cp0Cause &= ~0x8000
        case 12:
            let previousStatus = cp0Status
            cp0Status = lowWord
            if ((previousStatus ^ lowWord) & 0x4) != 0 { flushTranslationCache() }
        case 13: cp0Cause = (cp0Cause & ~0x300) | (lowWord & 0x300)
        case 14: cp0ExceptionProgramCounter = value
        case 16: cp0Configuration = (cp0Configuration & ~0x7) | (lowWord & 0x7)
        case 17: cp0LoadLinkedAddress = lowWord << 4
        case 18: cp0WatchLow = lowWord
        case 19: cp0WatchHigh = lowWord
        case 20: cp0ExtendedContext = (value & ~0x1_ffff_ffff) | (cp0ExtendedContext & 0x1_ffff_fff0)
        case 26: cp0ErrorCorrection = lowWord & 0xff
        case 27: cp0CacheError = lowWord
        case 28: cp0TagLow = lowWord
        case 29: cp0TagHigh = lowWord
        case 30: cp0ErrorExceptionProgramCounter = value
        default: break
        }
    }

    func readIndexedTranslationEntry() {
        let entry = translationEntries[Int(cp0Index & 0x3f) % MIPSProcessor.translationEntryCount]
        cp0PageMask = entry.pageMask
        if (entry.virtualPageNumberPairAndAddressSpace ^ cp0EntryHigh) & 0xff != 0 { flushTranslationCache() }
        cp0EntryHigh = entry.virtualPageNumberPairAndAddressSpace
        let globalBit: UInt64 = entry.isGlobal ? 1 : 0
        cp0EntryLow0 = (entry.evenPageEntryLow & ~1) | globalBit
        cp0EntryLow1 = (entry.oddPageEntryLow & ~1) | globalBit
    }

    func writeTranslationEntry(at index: Int) {
        var entry = TranslationLookasideEntry()
        entry.pageMask = cp0PageMask
        entry.virtualPageNumberPairAndAddressSpace = cp0EntryHigh & ~(UInt64(cp0PageMask) | 0x1f00)
        entry.evenPageEntryLow = cp0EntryLow0
        entry.oddPageEntryLow = cp0EntryLow1
        entry.isGlobal = (cp0EntryLow0 & cp0EntryLow1 & 1) != 0
        // Any page that the old or the new entry covers may now lie elsewhere.
        forgetPages(of: translationEntries[index % MIPSProcessor.translationEntryCount])
        translationEntries[index % MIPSProcessor.translationEntryCount] = entry
        forgetPages(of: entry)
    }

    func probeTranslationEntries() {
        let probedVirtualAddress = UInt32(truncatingIfNeeded: cp0EntryHigh) & 0xffff_e000
        let probedAddressSpace = cp0EntryHigh & 0xff
        for entryIndex in 0..<MIPSProcessor.translationEntryCount {
            let entry = translationEntries[entryIndex]
            let comparisonMask = ~(UInt32(entry.pageMask) | 0x1fff)
            let entryVirtual = UInt32(truncatingIfNeeded: entry.virtualPageNumberPairAndAddressSpace)
            if (entryVirtual & comparisonMask) == (probedVirtualAddress & comparisonMask)
                && (entry.isGlobal || (entry.virtualPageNumberPairAndAddressSpace & 0xff) == probedAddressSpace) {
                cp0Index = UInt32(entryIndex)
                return
            }
        }
        cp0Index = 0x8000_0000
    }

    func returnFromException() {
        if (cp0Status & 0x4) != 0 {
            jump(to: UInt32(truncatingIfNeeded: cp0ErrorExceptionProgramCounter))
            cp0Status &= ~0x4
        } else {
            jump(to: UInt32(truncatingIfNeeded: cp0ExceptionProgramCounter))
            cp0Status &= ~0x2
        }
        loadLinkedBit = false
    }
}
