// MIPSFloatingPointUnit.swift
// The R4000 floating-point coprocessor (CP1): register file in both FR modes,
// moves, loads/stores, arithmetic, conversions and comparisons
// (R4000 User's Manual, chapters 6 and 7, appendix B).

import Foundation

extension MIPSProcessor {
    var floatingPointRegistersAre64Bit: Bool { (cp0Status & 0x0400_0000) != 0 }
    var floatingPointConditionFlag: Bool { (floatingPointControlStatus & 0x0080_0000) != 0 }

    @inline(__always) func requireFloatingPointUsable() throws(MIPSException) {
        if (cp0Status & 0x2000_0000) == 0 {
            throw MIPSException(code: .coprocessorUnusable, coprocessorNumber: 1)
        }
    }

    // MARK: Register file views

    func readSingleWordFromFloatingRegister(_ index: Int) -> UInt32 {
        if floatingPointRegistersAre64Bit { return UInt32(truncatingIfNeeded: floatingPointRegisters[index]) }
        return UInt32(truncatingIfNeeded: floatingPointRegisters[index])
    }

    func writeSingleWordToFloatingRegister(_ index: Int, _ value: UInt32) {
        floatingPointRegisters[index] = (floatingPointRegisters[index] & 0xffff_ffff_0000_0000) | UInt64(value)
    }

    func readDoublewordFromFloatingRegister(_ index: Int) -> UInt64 {
        if floatingPointRegistersAre64Bit { return floatingPointRegisters[index] }
        let evenIndex = index & ~1
        return (floatingPointRegisters[evenIndex + 1] << 32) | (floatingPointRegisters[evenIndex] & 0xffff_ffff)
    }

    func writeDoublewordToFloatingRegister(_ index: Int, _ value: UInt64) {
        if floatingPointRegistersAre64Bit { floatingPointRegisters[index] = value; return }
        let evenIndex = index & ~1
        floatingPointRegisters[evenIndex] = value & 0xffff_ffff
        floatingPointRegisters[evenIndex + 1] = value >> 32
    }

    func readSinglePrecision(_ index: Int) -> Float { Float(bitPattern: readSingleWordFromFloatingRegister(index)) }
    func writeSinglePrecision(_ index: Int, _ value: Float) { writeSingleWordToFloatingRegister(index, value.bitPattern) }
    func readDoublePrecision(_ index: Int) -> Double { Double(bitPattern: readDoublewordFromFloatingRegister(index)) }
    func writeDoublePrecision(_ index: Int, _ value: Double) { writeDoublewordToFloatingRegister(index, value.bitPattern) }

    // MARK: Loads and stores

    func executeLoadWordToFloatingPoint(_ word: UInt32) throws(MIPSException) {
        try requireFloatingPointUsable()
        writeSingleWordToFloatingRegister(registerTargetIndex(word), try loadWord(effectiveAddress(word)))
    }

    func executeLoadDoublewordToFloatingPoint(_ word: UInt32) throws(MIPSException) {
        try requireFloatingPointUsable()
        writeDoublewordToFloatingRegister(registerTargetIndex(word), try loadDoubleword(effectiveAddress(word)))
    }

    func executeStoreWordFromFloatingPoint(_ word: UInt32) throws(MIPSException) {
        try requireFloatingPointUsable()
        try storeWord(effectiveAddress(word), readSingleWordFromFloatingRegister(registerTargetIndex(word)))
    }

    func executeStoreDoublewordFromFloatingPoint(_ word: UInt32) throws(MIPSException) {
        try requireFloatingPointUsable()
        try storeDoubleword(effectiveAddress(word), readDoublewordFromFloatingRegister(registerTargetIndex(word)))
    }

    // MARK: COP1 dispatch

    func executeFloatingPointInstruction(_ word: UInt32) throws(MIPSException) {
        try requireFloatingPointUsable()
        let targetIndex = registerTargetIndex(word)
        let floatingSourceIndex = Int((word >> 11) & 31)
        switch (word >> 21) & 31 {
        case 0x00: generalRegisters[targetIndex] = MIPSProcessor.signExtendWord(readSingleWordFromFloatingRegister(floatingSourceIndex))
        case 0x01: generalRegisters[targetIndex] = readDoublewordFromFloatingRegister(floatingSourceIndex)
        case 0x02: generalRegisters[targetIndex] = MIPSProcessor.signExtendWord(readFloatingPointControlRegister(floatingSourceIndex))
        case 0x04: writeSingleWordToFloatingRegister(floatingSourceIndex, UInt32(truncatingIfNeeded: generalRegisters[targetIndex]))
        case 0x05: writeDoublewordToFloatingRegister(floatingSourceIndex, generalRegisters[targetIndex])
        case 0x06:
            if floatingSourceIndex == 31 {
                floatingPointControlStatus = UInt32(truncatingIfNeeded: generalRegisters[targetIndex]) & 0x0183_ffff
            }
        case 0x08:
            switch (word >> 16) & 3 {
            case 0: branchConditionally(!floatingPointConditionFlag, word)
            case 1: branchConditionally(floatingPointConditionFlag, word)
            case 2: branchLikely(!floatingPointConditionFlag, word)
            default: branchLikely(floatingPointConditionFlag, word)
            }
        case 0x10: try executeSinglePrecisionOperation(word)
        case 0x11: try executeDoublePrecisionOperation(word)
        case 0x14: try executeFixedPointConversion(word, sourceIsDoublewordInteger: false)
        case 0x15: try executeFixedPointConversion(word, sourceIsDoublewordInteger: true)
        default: throw MIPSException(code: .reservedInstruction)
        }
    }

    func readFloatingPointControlRegister(_ index: Int) -> UInt32 {
        switch index {
        case 0: return floatingPointImplementationRevision
        case 31: return floatingPointControlStatus
        default: return 0
        }
    }

    func setFloatingPointCondition(_ condition: Bool) {
        if condition { floatingPointControlStatus |= 0x0080_0000 } else { floatingPointControlStatus &= ~0x0080_0000 }
    }

    // MARK: Rounding helpers

    func roundAccordingToControlRegister(_ value: Double) -> Double {
        switch floatingPointControlStatus & 3 {
        case 0: return value.rounded(.toNearestOrEven)
        case 1: return value.rounded(.towardZero)
        case 2: return value.rounded(.up)
        default: return value.rounded(.down)
        }
    }

    func convertToWordInteger(_ value: Double, rounding: FloatingPointRoundingRule?) -> UInt32 {
        let rounded = rounding.map { value.rounded($0) } ?? roundAccordingToControlRegister(value)
        if rounded.isNaN || rounded >= 2147483648.0 || rounded < -2147483648.0 { return 0x7fff_ffff }
        return UInt32(bitPattern: Int32(rounded))
    }

    func convertToDoublewordInteger(_ value: Double, rounding: FloatingPointRoundingRule?) -> UInt64 {
        let rounded = rounding.map { value.rounded($0) } ?? roundAccordingToControlRegister(value)
        if rounded.isNaN || rounded >= 9223372036854775808.0 || rounded < -9223372036854775808.0 { return 0x7fff_ffff_ffff_ffff }
        return UInt64(bitPattern: Int64(rounded))
    }

    static let roundingRulesForConversionFunctions: [FloatingPointRoundingRule] = [.toNearestOrEven, .towardZero, .up, .down]

    // MARK: Arithmetic

    func executeSinglePrecisionOperation(_ word: UInt32) throws(MIPSException) {
        let firstSource = readSinglePrecision(Int((word >> 11) & 31))
        let secondSource = readSinglePrecision(registerTargetIndex(word))
        let destinationIndex = Int((word >> 6) & 31)
        let function = word & 0x3f
        switch function {
        case 0x00: writeSinglePrecision(destinationIndex, firstSource + secondSource)
        case 0x01: writeSinglePrecision(destinationIndex, firstSource - secondSource)
        case 0x02: writeSinglePrecision(destinationIndex, firstSource * secondSource)
        case 0x03: writeSinglePrecision(destinationIndex, firstSource / secondSource)
        case 0x04: writeSinglePrecision(destinationIndex, firstSource.squareRoot())
        case 0x05: writeSinglePrecision(destinationIndex, abs(firstSource))
        case 0x06: writeSingleWordToFloatingRegister(destinationIndex, readSingleWordFromFloatingRegister(Int((word >> 11) & 31)))
        case 0x07: writeSinglePrecision(destinationIndex, -firstSource)
        case 0x08...0x0b:
            writeDoublewordToFloatingRegister(destinationIndex, convertToDoublewordInteger(Double(firstSource), rounding: MIPSProcessor.roundingRulesForConversionFunctions[Int(function & 3)]))
        case 0x0c...0x0f:
            writeSingleWordToFloatingRegister(destinationIndex, convertToWordInteger(Double(firstSource), rounding: MIPSProcessor.roundingRulesForConversionFunctions[Int(function & 3)]))
        case 0x21: writeDoublePrecision(destinationIndex, Double(firstSource))
        case 0x24: writeSingleWordToFloatingRegister(destinationIndex, convertToWordInteger(Double(firstSource), rounding: nil))
        case 0x25: writeDoublewordToFloatingRegister(destinationIndex, convertToDoublewordInteger(Double(firstSource), rounding: nil))
        case 0x30...0x3f:
            setFloatingPointCondition(compareFloatingValues(Double(firstSource), Double(secondSource), conditionField: function & 0xf))
        default: throw MIPSException(code: .reservedInstruction)
        }
    }

    func executeDoublePrecisionOperation(_ word: UInt32) throws(MIPSException) {
        let firstSource = readDoublePrecision(Int((word >> 11) & 31))
        let secondSource = readDoublePrecision(registerTargetIndex(word))
        let destinationIndex = Int((word >> 6) & 31)
        let function = word & 0x3f
        switch function {
        case 0x00: writeDoublePrecision(destinationIndex, firstSource + secondSource)
        case 0x01: writeDoublePrecision(destinationIndex, firstSource - secondSource)
        case 0x02: writeDoublePrecision(destinationIndex, firstSource * secondSource)
        case 0x03: writeDoublePrecision(destinationIndex, firstSource / secondSource)
        case 0x04: writeDoublePrecision(destinationIndex, firstSource.squareRoot())
        case 0x05: writeDoublePrecision(destinationIndex, abs(firstSource))
        case 0x06: writeDoublewordToFloatingRegister(destinationIndex, readDoublewordFromFloatingRegister(Int((word >> 11) & 31)))
        case 0x07: writeDoublePrecision(destinationIndex, -firstSource)
        case 0x08...0x0b:
            writeDoublewordToFloatingRegister(destinationIndex, convertToDoublewordInteger(firstSource, rounding: MIPSProcessor.roundingRulesForConversionFunctions[Int(function & 3)]))
        case 0x0c...0x0f:
            writeSingleWordToFloatingRegister(destinationIndex, convertToWordInteger(firstSource, rounding: MIPSProcessor.roundingRulesForConversionFunctions[Int(function & 3)]))
        case 0x20: writeSinglePrecision(destinationIndex, Float(firstSource))
        case 0x24: writeSingleWordToFloatingRegister(destinationIndex, convertToWordInteger(firstSource, rounding: nil))
        case 0x25: writeDoublewordToFloatingRegister(destinationIndex, convertToDoublewordInteger(firstSource, rounding: nil))
        case 0x30...0x3f:
            setFloatingPointCondition(compareFloatingValues(firstSource, secondSource, conditionField: function & 0xf))
        default: throw MIPSException(code: .reservedInstruction)
        }
    }

    func executeFixedPointConversion(_ word: UInt32, sourceIsDoublewordInteger: Bool) throws(MIPSException) {
        let sourceIndex = Int((word >> 11) & 31)
        let destinationIndex = Int((word >> 6) & 31)
        let integerValue: Double = sourceIsDoublewordInteger
            ? Double(Int64(bitPattern: readDoublewordFromFloatingRegister(sourceIndex)))
            : Double(Int32(bitPattern: readSingleWordFromFloatingRegister(sourceIndex)))
        switch word & 0x3f {
        case 0x20: writeSinglePrecision(destinationIndex, Float(integerValue))
        case 0x21: writeDoublePrecision(destinationIndex, integerValue)
        default: throw MIPSException(code: .reservedInstruction)
        }
    }

    /// The c.cond.fmt predicate: bit 0 unordered, bit 1 equal, bit 2 less than.
    func compareFloatingValues(_ first: Double, _ second: Double, conditionField: UInt32) -> Bool {
        if first.isNaN || second.isNaN { return (conditionField & 1) != 0 }
        if first < second { return (conditionField & 4) != 0 }
        if first == second { return (conditionField & 2) != 0 }
        return false
    }
}
