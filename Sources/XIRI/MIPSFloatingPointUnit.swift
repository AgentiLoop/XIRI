// MIPSFloatingPointUnit.swift
// The R4000 floating-point coprocessor (CP1): register file in both FR modes,
// moves, loads/stores, arithmetic, conversions and comparisons
// (R4000 User's Manual, chapters 6 and 7, appendix B).
//
// Arithmetic follows IEEE 754 with the control/status register's rounding
// mode, and reports its five exceptions there: cause bits for the last
// operation, sticky flags, and a Floating-Point exception where the enable
// bit is set, leaving the destination as it was. The Mac's own floating
// point does the work and tells which exceptions arose.
//
// Not-a-numbers are MIPS's: the top fraction bit marks the signaling ones,
// the reverse of the Mac's, and an invalid operation gives 0x7fbfffff or
// 0x7ff7ffffffffffff. A quiet one that goes in comes out unchanged.
//
// A real R4000 leaves denormalized numbers, not-a-numbers and conversions
// out of range to the operating system through its Unimplemented Operation
// exception. Here they are answered at once with the result IEEE asks for,
// so that exception is raised only by a write to the register. Tininess is
// found the way the Mac's processor finds it.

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
        UInt32(truncatingIfNeeded: floatingPointRegisters[index])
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
                // Cause bits written together with their enable bits, or the
                // Unimplemented Operation bit, interrupt at once.
                let enabledAndUnimplemented = ((floatingPointControlStatus >> 7) & 0x1f) | 0x20
                if (floatingPointControlStatus >> 12) & enabledAndUnimplemented != 0 {
                    throw MIPSException(code: .floatingPoint)
                }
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

    // MARK: Exceptions

    /// The five IEEE exceptions, as they stand side by side in each field of
    /// the control/status register: flags from bit 2, enables from bit 7 and
    /// causes from bit 12.
    static let inexactException: UInt32 = 1
    static let underflowException: UInt32 = 2
    static let overflowException: UInt32 = 4
    static let divisionByZeroException: UInt32 = 8
    static let invalidOperationException: UInt32 = 16

    /// Ends an arithmetic instruction before it writes its result: the cause
    /// bits say what it raised. What is enabled interrupts and leaves the
    /// flags alone; the rest is added to the flags.
    @inline(__always) func recordFloatingPointExceptions(_ raisedExceptions: UInt32) throws(MIPSException) {
        let controlStatus = (floatingPointControlStatus & ~0x0003_f000) | (raisedExceptions << 12)
        if raisedExceptions & (controlStatus >> 7) & 0x1f != 0 {
            floatingPointControlStatus = controlStatus
            throw MIPSException(code: .floatingPoint)
        }
        floatingPointControlStatus = controlStatus | (raisedExceptions << 2)
    }

    // MARK: Not-a-numbers

    static let quietSingleNotANumber: UInt32 = 0x7fbf_ffff
    static let quietDoubleNotANumber: UInt64 = 0x7ff7_ffff_ffff_ffff
    @inline(__always) static func isSignalingSingle(_ bits: UInt32) -> Bool { bits & 0x7fc0_0000 == 0x7fc0_0000 }
    @inline(__always) static func isSignalingDouble(_ bits: UInt64) -> Bool { bits & 0x7ff8_0000_0000_0000 == 0x7ff8_0000_0000_0000 }
    @inline(__always) static func isNotANumberSingle(_ bits: UInt32) -> Bool { bits & 0x7fff_ffff > 0x7f80_0000 }
    @inline(__always) static func isNotANumberDouble(_ bits: UInt64) -> Bool { bits & 0x7fff_ffff_ffff_ffff > 0x7ff0_0000_0000_0000 }

    // MARK: Operations carried out by the Mac

    enum HostFloatingPointOperation {
        case addDoubles, subtractDoubles, multiplyDoubles, divideDoubles, squareRootOfDouble
        case addSingles, subtractSingles, multiplySingles, divideSingles, squareRootOfSingle
        case singleFromDouble, singleFromInteger, doubleFromInteger
    }

    static let hostRoundingModes: [Int32] = [FE_TONEAREST, FE_TOWARDZERO, FE_UPWARD, FE_DOWNWARD]

    /// Carries out one operation with the guest's rounding mode and returns
    /// the exceptions it raised. Operands are taken from, and the result left
    /// in, floatingPointHostDoubles, -Singles ([0] and [1], result [2]) and
    /// -Integer: memory the calls on either side may look at, which keeps the
    /// operation between them.
    func computeOnHost(_ operation: HostFloatingPointOperation) -> UInt32 {
        let doubles = floatingPointHostDoubles, singles = floatingPointHostSingles, integer = floatingPointHostInteger
        let roundingMode = Int(floatingPointControlStatus & 3)
        if roundingMode != 0 { fesetround(MIPSProcessor.hostRoundingModes[roundingMode]) }
        feclearexcept(FE_ALL_EXCEPT)
        switch operation {
        case .addDoubles: doubles[2] = doubles[0] + doubles[1]
        case .subtractDoubles: doubles[2] = doubles[0] - doubles[1]
        case .multiplyDoubles: doubles[2] = doubles[0] * doubles[1]
        case .divideDoubles: doubles[2] = doubles[0] / doubles[1]
        case .squareRootOfDouble: doubles[2] = doubles[0].squareRoot()
        case .addSingles: singles[2] = singles[0] + singles[1]
        case .subtractSingles: singles[2] = singles[0] - singles[1]
        case .multiplySingles: singles[2] = singles[0] * singles[1]
        case .divideSingles: singles[2] = singles[0] / singles[1]
        case .squareRootOfSingle: singles[2] = singles[0].squareRoot()
        case .singleFromDouble: singles[2] = Float(doubles[0])
        case .singleFromInteger: singles[2] = Float(integer[0])
        case .doubleFromInteger: doubles[2] = Double(integer[0])
        }
        let raisedOnHost = fetestexcept(FE_ALL_EXCEPT)
        if roundingMode != 0 { fesetround(FE_TONEAREST) }
        if raisedOnHost == 0 { return 0 }
        var raisedExceptions: UInt32 = 0
        if raisedOnHost & FE_INEXACT != 0 { raisedExceptions |= MIPSProcessor.inexactException }
        if raisedOnHost & FE_UNDERFLOW != 0 { raisedExceptions |= MIPSProcessor.underflowException }
        if raisedOnHost & FE_OVERFLOW != 0 { raisedExceptions |= MIPSProcessor.overflowException }
        if raisedOnHost & FE_DIVBYZERO != 0 { raisedExceptions |= MIPSProcessor.divisionByZeroException }
        if raisedOnHost & FE_INVALID != 0 { raisedExceptions |= MIPSProcessor.invalidOperationException }
        return raisedExceptions
    }

    /// True when a tiny result is to be replaced (FS bit) rather than kept
    /// denormalized; with underflow enabled it interrupts instead.
    @inline(__always) func noteTinyResult(_ raisedExceptions: inout UInt32) -> Bool {
        if floatingPointControlStatus & (MIPSProcessor.underflowException << 7) != 0 {
            raisedExceptions |= MIPSProcessor.underflowException
            return false
        }
        guard floatingPointControlStatus & 0x0100_0000 != 0 else { return false }
        raisedExceptions |= MIPSProcessor.underflowException | MIPSProcessor.inexactException
        return true
    }

    /// With the FS bit a tiny result becomes zero, or the smallest normalized
    /// number where the rounding mode leads away from zero.
    func roundsTinyResultAwayFromZero(isNegative: Bool) -> Bool {
        switch floatingPointControlStatus & 3 {
        case 2: return !isNegative
        case 3: return isNegative
        default: return false
        }
    }

    /// Finishes an operation whose result is single precision.
    func deliverSingleResult(_ destinationIndex: Int, _ computedBits: UInt32, _ raised: UInt32) throws(MIPSException) {
        var resultBits = computedBits, raisedExceptions = raised
        if raisedExceptions & MIPSProcessor.invalidOperationException != 0 {
            resultBits = MIPSProcessor.quietSingleNotANumber
        } else if resultBits & 0x7f80_0000 == 0, resultBits & 0x007f_ffff != 0, noteTinyResult(&raisedExceptions) {
            let isNegative = resultBits & 0x8000_0000 != 0
            resultBits = (resultBits & 0x8000_0000) | (roundsTinyResultAwayFromZero(isNegative: isNegative) ? 0x0080_0000 : 0)
        }
        try recordFloatingPointExceptions(raisedExceptions)
        writeSingleWordToFloatingRegister(destinationIndex, resultBits)
    }

    /// Finishes an operation whose result is double precision.
    func deliverDoubleResult(_ destinationIndex: Int, _ computedBits: UInt64, _ raised: UInt32) throws(MIPSException) {
        var resultBits = computedBits, raisedExceptions = raised
        if raisedExceptions & MIPSProcessor.invalidOperationException != 0 {
            resultBits = MIPSProcessor.quietDoubleNotANumber
        } else if resultBits & 0x7ff0_0000_0000_0000 == 0, resultBits & 0x000f_ffff_ffff_ffff != 0, noteTinyResult(&raisedExceptions) {
            let isNegative = resultBits >> 63 != 0
            resultBits = (resultBits & 0x8000_0000_0000_0000) | (roundsTinyResultAwayFromZero(isNegative: isNegative) ? 0x0010_0000_0000_0000 : 0)
        }
        try recordFloatingPointExceptions(raisedExceptions)
        writeDoublewordToFloatingRegister(destinationIndex, resultBits)
    }

    // MARK: Conversions to integers

    func roundAccordingToControlRegister(_ value: Double) -> Double {
        switch floatingPointControlStatus & 3 {
        case 0: return value.rounded(.toNearestOrEven)
        case 1: return value.rounded(.towardZero)
        case 2: return value.rounded(.up)
        default: return value.rounded(.down)
        }
    }

    /// What does not fit gives the largest integer and an invalid operation.
    func convertToWordInteger(_ value: Double, rounding: FloatingPointRoundingRule?) -> (integer: UInt32, raisedExceptions: UInt32) {
        let rounded = rounding.map { value.rounded($0) } ?? roundAccordingToControlRegister(value)
        if rounded.isNaN || rounded >= 2147483648.0 || rounded < -2147483648.0 { return (0x7fff_ffff, MIPSProcessor.invalidOperationException) }
        return (UInt32(bitPattern: Int32(rounded)), rounded == value ? 0 : MIPSProcessor.inexactException)
    }

    func convertToDoublewordInteger(_ value: Double, rounding: FloatingPointRoundingRule?) -> (integer: UInt64, raisedExceptions: UInt32) {
        let rounded = rounding.map { value.rounded($0) } ?? roundAccordingToControlRegister(value)
        if rounded.isNaN || rounded >= 9223372036854775808.0 || rounded < -9223372036854775808.0 {
            return (0x7fff_ffff_ffff_ffff, MIPSProcessor.invalidOperationException)
        }
        return (UInt64(bitPattern: Int64(rounded)), rounded == value ? 0 : MIPSProcessor.inexactException)
    }

    static let roundingRulesForConversionFunctions: [FloatingPointRoundingRule] = [.toNearestOrEven, .towardZero, .up, .down]

    /// ROUND, TRUNC, CEIL, FLOOR and CVT to a word or doubleword integer.
    func executeConversionToInteger(_ function: UInt32, _ value: Double, destinationIndex: Int) throws(MIPSException) {
        let rounding = function & 0x20 != 0 ? nil : MIPSProcessor.roundingRulesForConversionFunctions[Int(function & 3)]
        let resultIsDoubleword = function == 0x25 || (function & 0x3c) == 0x08
        if resultIsDoubleword {
            let converted = convertToDoublewordInteger(value, rounding: rounding)
            try recordFloatingPointExceptions(converted.raisedExceptions)
            writeDoublewordToFloatingRegister(destinationIndex, converted.integer)
        } else {
            let converted = convertToWordInteger(value, rounding: rounding)
            try recordFloatingPointExceptions(converted.raisedExceptions)
            writeSingleWordToFloatingRegister(destinationIndex, converted.integer)
        }
    }

    // MARK: Arithmetic

    func executeSinglePrecisionOperation(_ word: UInt32) throws(MIPSException) {
        let firstBits = readSingleWordFromFloatingRegister(Int((word >> 11) & 31))
        let secondBits = readSingleWordFromFloatingRegister(registerTargetIndex(word))
        let destinationIndex = Int((word >> 6) & 31)
        let function = word & 0x3f
        let firstIsNotANumber = MIPSProcessor.isNotANumberSingle(firstBits)
        switch function {
        case 0x00...0x04:
            let secondIsNotANumber = function != 4 && MIPSProcessor.isNotANumberSingle(secondBits)
            if firstIsNotANumber || secondIsNotANumber {
                let isSignaling = (firstIsNotANumber && MIPSProcessor.isSignalingSingle(firstBits))
                    || (secondIsNotANumber && MIPSProcessor.isSignalingSingle(secondBits))
                try deliverSingleResult(destinationIndex, firstIsNotANumber ? firstBits : secondBits,
                                        isSignaling ? MIPSProcessor.invalidOperationException : 0)
                return
            }
            floatingPointHostSingles[0] = Float(bitPattern: firstBits)
            floatingPointHostSingles[1] = Float(bitPattern: secondBits)
            let operation: HostFloatingPointOperation
            switch function {
            case 0: operation = .addSingles
            case 1: operation = .subtractSingles
            case 2: operation = .multiplySingles
            case 3: operation = .divideSingles
            default: operation = .squareRootOfSingle
            }
            let raisedExceptions = computeOnHost(operation)
            try deliverSingleResult(destinationIndex, floatingPointHostSingles[2].bitPattern, raisedExceptions)
        case 0x05, 0x07:
            if firstIsNotANumber {
                try deliverSingleResult(destinationIndex, firstBits, MIPSProcessor.isSignalingSingle(firstBits) ? MIPSProcessor.invalidOperationException : 0)
            } else {
                try recordFloatingPointExceptions(0)
                writeSingleWordToFloatingRegister(destinationIndex, function == 5 ? firstBits & 0x7fff_ffff : firstBits ^ 0x8000_0000)
            }
        case 0x06: writeSingleWordToFloatingRegister(destinationIndex, firstBits)
        case 0x08...0x0f, 0x24, 0x25:
            try executeConversionToInteger(function, Double(Float(bitPattern: firstBits)), destinationIndex: destinationIndex)
        case 0x21:
            if firstIsNotANumber {
                try deliverDoubleResult(destinationIndex, MIPSProcessor.quietDoubleNotANumber,
                                        MIPSProcessor.isSignalingSingle(firstBits) ? MIPSProcessor.invalidOperationException : 0)
            } else {
                try recordFloatingPointExceptions(0)
                writeDoublePrecision(destinationIndex, Double(Float(bitPattern: firstBits)))
            }
        case 0x30...0x3f:
            let isSignaling = (firstIsNotANumber && MIPSProcessor.isSignalingSingle(firstBits)) || MIPSProcessor.isSignalingSingle(secondBits)
            try executeComparison(Double(Float(bitPattern: firstBits)), Double(Float(bitPattern: secondBits)),
                                  conditionField: function & 0xf, hasSignalingOperand: isSignaling)
        default: throw MIPSException(code: .reservedInstruction)
        }
    }

    func executeDoublePrecisionOperation(_ word: UInt32) throws(MIPSException) {
        let firstBits = readDoublewordFromFloatingRegister(Int((word >> 11) & 31))
        let secondBits = readDoublewordFromFloatingRegister(registerTargetIndex(word))
        let destinationIndex = Int((word >> 6) & 31)
        let function = word & 0x3f
        let firstIsNotANumber = MIPSProcessor.isNotANumberDouble(firstBits)
        switch function {
        case 0x00...0x04:
            let secondIsNotANumber = function != 4 && MIPSProcessor.isNotANumberDouble(secondBits)
            if firstIsNotANumber || secondIsNotANumber {
                let isSignaling = (firstIsNotANumber && MIPSProcessor.isSignalingDouble(firstBits))
                    || (secondIsNotANumber && MIPSProcessor.isSignalingDouble(secondBits))
                try deliverDoubleResult(destinationIndex, firstIsNotANumber ? firstBits : secondBits,
                                        isSignaling ? MIPSProcessor.invalidOperationException : 0)
                return
            }
            floatingPointHostDoubles[0] = Double(bitPattern: firstBits)
            floatingPointHostDoubles[1] = Double(bitPattern: secondBits)
            let operation: HostFloatingPointOperation
            switch function {
            case 0: operation = .addDoubles
            case 1: operation = .subtractDoubles
            case 2: operation = .multiplyDoubles
            case 3: operation = .divideDoubles
            default: operation = .squareRootOfDouble
            }
            let raisedExceptions = computeOnHost(operation)
            try deliverDoubleResult(destinationIndex, floatingPointHostDoubles[2].bitPattern, raisedExceptions)
        case 0x05, 0x07:
            if firstIsNotANumber {
                try deliverDoubleResult(destinationIndex, firstBits, MIPSProcessor.isSignalingDouble(firstBits) ? MIPSProcessor.invalidOperationException : 0)
            } else {
                try recordFloatingPointExceptions(0)
                writeDoublewordToFloatingRegister(destinationIndex, function == 5 ? firstBits & 0x7fff_ffff_ffff_ffff : firstBits ^ 0x8000_0000_0000_0000)
            }
        case 0x06: writeDoublewordToFloatingRegister(destinationIndex, firstBits)
        case 0x08...0x0f, 0x24, 0x25:
            try executeConversionToInteger(function, Double(bitPattern: firstBits), destinationIndex: destinationIndex)
        case 0x20:
            if firstIsNotANumber {
                try deliverSingleResult(destinationIndex, MIPSProcessor.quietSingleNotANumber,
                                        MIPSProcessor.isSignalingDouble(firstBits) ? MIPSProcessor.invalidOperationException : 0)
            } else {
                floatingPointHostDoubles[0] = Double(bitPattern: firstBits)
                let raisedExceptions = computeOnHost(.singleFromDouble)
                try deliverSingleResult(destinationIndex, floatingPointHostSingles[2].bitPattern, raisedExceptions)
            }
        case 0x30...0x3f:
            let isSignaling = (firstIsNotANumber && MIPSProcessor.isSignalingDouble(firstBits)) || MIPSProcessor.isSignalingDouble(secondBits)
            try executeComparison(Double(bitPattern: firstBits), Double(bitPattern: secondBits),
                                  conditionField: function & 0xf, hasSignalingOperand: isSignaling)
        default: throw MIPSException(code: .reservedInstruction)
        }
    }

    func executeFixedPointConversion(_ word: UInt32, sourceIsDoublewordInteger: Bool) throws(MIPSException) {
        let sourceIndex = Int((word >> 11) & 31)
        let destinationIndex = Int((word >> 6) & 31)
        let integerValue = sourceIsDoublewordInteger
            ? Int64(bitPattern: readDoublewordFromFloatingRegister(sourceIndex))
            : Int64(Int32(bitPattern: readSingleWordFromFloatingRegister(sourceIndex)))
        switch word & 0x3f {
        case 0x20:
            floatingPointHostInteger[0] = integerValue
            let raisedExceptions = computeOnHost(.singleFromInteger)
            try deliverSingleResult(destinationIndex, floatingPointHostSingles[2].bitPattern, raisedExceptions)
        case 0x21:
            floatingPointHostInteger[0] = integerValue
            let raisedExceptions = sourceIsDoublewordInteger ? computeOnHost(.doubleFromInteger) : 0
            try deliverDoubleResult(destinationIndex, sourceIsDoublewordInteger ? floatingPointHostDoubles[2].bitPattern : Double(integerValue).bitPattern,
                                    raisedExceptions)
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

    /// Bit 3 of the condition makes every not-a-number an invalid operation;
    /// a signaling one always is.
    func executeComparison(_ first: Double, _ second: Double, conditionField: UInt32, hasSignalingOperand: Bool) throws(MIPSException) {
        let isUnordered = first.isNaN || second.isNaN
        let isInvalid = hasSignalingOperand || (isUnordered && conditionField & 8 != 0)
        try recordFloatingPointExceptions(isInvalid ? MIPSProcessor.invalidOperationException : 0)
        setFloatingPointCondition(compareFloatingValues(first, second, conditionField: conditionField))
    }
}
