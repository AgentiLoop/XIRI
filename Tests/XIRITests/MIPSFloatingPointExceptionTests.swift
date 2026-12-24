import XCTest
@testable import XIRI

/// IEEE exceptions, rounding modes and not-a-numbers of the floating-point
/// unit, each both in the fast loop and in the exact one.
final class MIPSFloatingPointExceptionTests: XCTestCase {
    static let single: UInt32 = 0x10, double: UInt32 = 0x11, wordInteger: UInt32 = 0x14, doublewordInteger: UInt32 = 0x15
    static let causeInexact: UInt32 = 0x1000, causeUnderflow: UInt32 = 0x2000, causeOverflow: UInt32 = 0x4000
    static let causeDivisionByZero: UInt32 = 0x8000, causeInvalid: UInt32 = 0x1_0000
    static let flagInexact: UInt32 = 0x04, flagUnderflow: UInt32 = 0x08, flagOverflow: UInt32 = 0x10
    static let flagDivisionByZero: UInt32 = 0x20, flagInvalid: UInt32 = 0x40
    static let quietDouble: UInt64 = 0x7ff4_0000_0000_1234, signalingDouble: UInt64 = 0x7ff8_0000_0000_0001

    /// format, second source (ft), first source (fs), destination (fd), function.
    static func operation(_ format: UInt32, _ secondSource: UInt32, _ firstSource: UInt32, _ destination: UInt32, _ function: UInt32) -> UInt32 {
        0x4400_0000 | (format << 21) | (secondSource << 16) | (firstSource << 11) | (destination << 6) | function
    }

    /// Runs the words with 64-bit floating-point registers, the first source
    /// in f0, the second in f2, and a mark in the destination f4.
    private func run(_ words: [UInt32], controlStatus: UInt32 = 0, _ first: UInt64, _ second: UInt64 = 0, exactly: Bool,
                     steps: Int? = nil) -> MIPSProcessor {
        let harness = ProcessorTestHarness()
        harness.load(words)
        let processor = harness.processor
        processor.cp0Status |= 0x0400_0000
        processor.executesExactly = exactly
        processor.floatingPointControlStatus = controlStatus
        processor.floatingPointRegisters[0] = first
        processor.floatingPointRegisters[2] = second
        processor.floatingPointRegisters[4] = Self.mark
        processor.executeInstructions(steps ?? words.count)
        XCTAssertEqual(fegetround(), FE_TONEAREST, "the Mac's rounding mode is left as it was")
        keptHarnesses.append(harness)
        return processor
    }
    private var keptHarnesses = [ProcessorTestHarness]()
    static let mark: UInt64 = 0x1234_5678_9abc_def0

    private func expectFloatingPointException(_ processor: MIPSProcessor, _ label: String) {
        XCTAssertEqual((processor.cp0Cause >> 2) & 0x1f, MIPSExceptionCode.floatingPoint.rawValue, label)
        XCTAssertEqual(UInt32(truncatingIfNeeded: processor.cp0ExceptionProgramCounter), 0x8802_0000, label)
        XCTAssertEqual(processor.programCounter, 0x8000_0180, label)
        XCTAssertEqual(processor.floatingPointRegisters[4], Self.mark, label + ": destination kept")
    }

    func testInexactSetsCauseAndFlagAndAnExactOperationClearsOnlyTheCause() {
        for exactly in [false, true] {
            let divide = Self.operation(Self.double, 2, 0, 4, 3), add = Self.operation(Self.double, 0, 0, 6, 0)
            var processor = run([divide], 1.0.bitPattern, 3.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], 0x3fd5_5555_5555_5555)
            XCTAssertEqual(processor.floatingPointControlStatus, Self.causeInexact | Self.flagInexact)
            processor = run([divide, add], 1.0.bitPattern, 3.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[6], 2.0.bitPattern)
            XCTAssertEqual(processor.floatingPointControlStatus, Self.flagInexact)
        }
    }

    func testAllFourRoundingModesInBothPrecisions() {
        let thirds: [UInt64] = [0x3fd5_5555_5555_5555, 0x3fd5_5555_5555_5555, 0x3fd5_5555_5555_5556, 0x3fd5_5555_5555_5555]
        let negativeThirds: [UInt64] = [0xbfd5_5555_5555_5555, 0xbfd5_5555_5555_5555, 0xbfd5_5555_5555_5555, 0xbfd5_5555_5555_5556]
        let singleThirds: [UInt32] = [0x3eaa_aaab, 0x3eaa_aaaa, 0x3eaa_aaab, 0x3eaa_aaaa]
        for exactly in [false, true] {
            for mode in 0..<4 {
                var processor = run([Self.operation(Self.double, 2, 0, 4, 3)], controlStatus: UInt32(mode), 1.0.bitPattern, 3.0.bitPattern, exactly: exactly)
                XCTAssertEqual(processor.floatingPointRegisters[4], thirds[mode], "1/3, mode \(mode)")
                processor = run([Self.operation(Self.double, 2, 0, 4, 3)], controlStatus: UInt32(mode), (-1.0).bitPattern, 3.0.bitPattern, exactly: exactly)
                XCTAssertEqual(processor.floatingPointRegisters[4], negativeThirds[mode], "-1/3, mode \(mode)")
                processor = run([Self.operation(Self.single, 2, 0, 4, 3)], controlStatus: UInt32(mode),
                                UInt64(Float(1).bitPattern), UInt64(Float(3).bitPattern), exactly: exactly)
                XCTAssertEqual(UInt32(truncatingIfNeeded: processor.floatingPointRegisters[4]), singleThirds[mode], "single 1/3, mode \(mode)")
                XCTAssertEqual(processor.floatingPointControlStatus, UInt32(mode) | Self.causeInexact | Self.flagInexact)
            }
            // Overflow gives infinity, or the largest number where the mode leads away from infinity.
            let multiply = Self.operation(Self.double, 2, 0, 4, 2), largest = Double.greatestFiniteMagnitude.bitPattern
            var processor = run([multiply], largest, 2.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], Double.infinity.bitPattern)
            XCTAssertEqual(processor.floatingPointControlStatus, Self.causeOverflow | Self.causeInexact | Self.flagOverflow | Self.flagInexact)
            processor = run([multiply], controlStatus: 1, largest, 2.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], largest)
            XCTAssertEqual(processor.floatingPointControlStatus, 1 | Self.causeOverflow | Self.causeInexact | Self.flagOverflow | Self.flagInexact)
        }
    }

    func testDivisionByZeroGivesInfinityOrInterruptsWhenEnabled() {
        for exactly in [false, true] {
            let divide = Self.operation(Self.double, 2, 0, 4, 3)
            var processor = run([divide], 1.0.bitPattern, 0, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], Double.infinity.bitPattern)
            XCTAssertEqual(processor.floatingPointControlStatus, Self.causeDivisionByZero | Self.flagDivisionByZero)
            processor = run([divide], controlStatus: 0x400, 1.0.bitPattern, 0, exactly: exactly, steps: 1)
            expectFloatingPointException(processor, "division by zero")
            XCTAssertEqual(processor.floatingPointControlStatus, 0x400 | Self.causeDivisionByZero, "flags are not set by what interrupts")
        }
    }

    func testInvalidOperationsGiveTheQuietNotANumberOfMIPS() {
        for exactly in [false, true] {
            var processor = run([Self.operation(Self.double, 2, 0, 4, 3)], 0, 0, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], 0x7ff7_ffff_ffff_ffff)
            XCTAssertEqual(processor.floatingPointControlStatus, Self.causeInvalid | Self.flagInvalid)
            processor = run([Self.operation(Self.single, 0, 0, 4, 4)], UInt64(Float(-1).bitPattern), exactly: exactly)
            XCTAssertEqual(UInt32(truncatingIfNeeded: processor.floatingPointRegisters[4]), 0x7fbf_ffff, "square root of -1")
            XCTAssertEqual(processor.floatingPointControlStatus, Self.causeInvalid | Self.flagInvalid)
            processor = run([Self.operation(Self.double, 2, 0, 4, 3)], controlStatus: 0x800, 0, 0, exactly: exactly, steps: 1)
            expectFloatingPointException(processor, "0/0")
        }
    }

    func testNotANumbersPassThroughQuietAndSignalWhenTheTopFractionBitIsSet() {
        for exactly in [false, true] {
            let add = Self.operation(Self.double, 2, 0, 4, 0)
            var processor = run([add], Self.quietDouble, 1.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], Self.quietDouble)
            XCTAssertEqual(processor.floatingPointControlStatus, 0)
            processor = run([add], 1.0.bitPattern, Self.quietDouble, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], Self.quietDouble)
            processor = run([add], Self.signalingDouble, 1.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], 0x7ff7_ffff_ffff_ffff)
            XCTAssertEqual(processor.floatingPointControlStatus, Self.causeInvalid | Self.flagInvalid)
            // Absolute value leaves a not-a-number alone; a move is no arithmetic and leaves the cause bits.
            processor = run([Self.operation(Self.double, 0, 0, 4, 5)], Self.quietDouble | 0x8000_0000_0000_0000, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], Self.quietDouble | 0x8000_0000_0000_0000)
            processor = run([Self.operation(Self.double, 0, 0, 4, 6)], controlStatus: Self.causeInexact, 1.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointControlStatus, Self.causeInexact)
            processor = run([Self.operation(Self.double, 0, 0, 4, 7)], controlStatus: Self.causeInexact, 1.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], (-1.0).bitPattern)
            XCTAssertEqual(processor.floatingPointControlStatus, 0)
            // To the other precision a quiet one stays quiet.
            processor = run([Self.operation(Self.double, 0, 0, 4, 0x20)], Self.quietDouble, exactly: exactly)
            XCTAssertEqual(UInt32(truncatingIfNeeded: processor.floatingPointRegisters[4]), 0x7fbf_ffff)
            XCTAssertEqual(processor.floatingPointControlStatus, 0)
        }
    }

    func testUnderflowDenormalizedResultsAndFlushToZero() {
        let smallestNormal: UInt64 = 0x0010_0000_0000_0000, flush: UInt32 = 0x0100_0000
        let underflowAndInexact = Self.causeUnderflow | Self.causeInexact | Self.flagUnderflow | Self.flagInexact
        for exactly in [false, true] {
            let divide = Self.operation(Self.double, 2, 0, 4, 3)
            var processor = run([divide], 1, 2.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], 0)
            XCTAssertEqual(processor.floatingPointControlStatus, underflowAndInexact)
            processor = run([divide], smallestNormal, 2.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], 0x0008_0000_0000_0000, "exact and denormalized")
            XCTAssertEqual(processor.floatingPointControlStatus, 0)
            processor = run([divide], controlStatus: flush, smallestNormal | 0x8000_0000_0000_0000, 2.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], 0x8000_0000_0000_0000)
            XCTAssertEqual(processor.floatingPointControlStatus, flush | underflowAndInexact)
            processor = run([divide], controlStatus: flush | 2, smallestNormal, 2.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], smallestNormal, "towards plus infinity")
            processor = run([divide], controlStatus: 0x100, smallestNormal, 2.0.bitPattern, exactly: exactly, steps: 1)
            expectFloatingPointException(processor, "enabled underflow")
            XCTAssertEqual(processor.floatingPointControlStatus, 0x100 | Self.causeUnderflow)
        }
    }

    func testComparisonsSignalNotANumbersByConditionAndKind() {
        let condition: UInt32 = 0x0080_0000
        for exactly in [false, true] {
            var processor = run([Self.operation(Self.double, 2, 0, 0, 0x3c)], controlStatus: condition, Self.quietDouble, 1.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointControlStatus, Self.causeInvalid | Self.flagInvalid, "c.lt")
            processor = run([Self.operation(Self.double, 2, 0, 0, 0x32)], controlStatus: condition, Self.quietDouble, 1.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointControlStatus, 0, "c.eq")
            processor = run([Self.operation(Self.double, 2, 0, 0, 0x33)], 1.0.bitPattern, Self.quietDouble, exactly: exactly)
            XCTAssertEqual(processor.floatingPointControlStatus, condition, "c.ueq")
            processor = run([Self.operation(Self.double, 2, 0, 0, 0x32)], 1.0.bitPattern, Self.signalingDouble, exactly: exactly)
            XCTAssertEqual(processor.floatingPointControlStatus, Self.causeInvalid | Self.flagInvalid, "c.eq, signaling")
            processor = run([Self.operation(Self.double, 2, 0, 0, 0x3c)], controlStatus: condition | 0x800, Self.quietDouble, 1.0.bitPattern,
                            exactly: exactly, steps: 1)
            expectFloatingPointException(processor, "c.lt, enabled")
            XCTAssertEqual(processor.floatingPointControlStatus, condition | 0x800 | Self.causeInvalid, "condition kept")
            processor = run([Self.operation(Self.double, 2, 0, 0, 0x3c)], 1.0.bitPattern, 2.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointControlStatus, condition)
        }
    }

    func testConversionsReportInexactAndWhatDoesNotFit() {
        let inexact = Self.causeInexact | Self.flagInexact, invalid = Self.causeInvalid | Self.flagInvalid
        for exactly in [false, true] {
            var processor = run([Self.operation(Self.double, 0, 0, 4, 0x24)], 2.5.bitPattern, exactly: exactly)
            XCTAssertEqual(UInt32(truncatingIfNeeded: processor.floatingPointRegisters[4]), 2, "cvt.w.d, to nearest even")
            XCTAssertEqual(processor.floatingPointControlStatus, inexact)
            processor = run([Self.operation(Self.double, 0, 0, 4, 0x24)], controlStatus: 2, 2.5.bitPattern, exactly: exactly)
            XCTAssertEqual(UInt32(truncatingIfNeeded: processor.floatingPointRegisters[4]), 3, "cvt.w.d, upwards")
            processor = run([Self.operation(Self.double, 0, 0, 4, 0x0d)], (-1.5).bitPattern, exactly: exactly)
            XCTAssertEqual(UInt32(truncatingIfNeeded: processor.floatingPointRegisters[4]), 0xffff_ffff, "trunc.w.d")
            XCTAssertEqual(processor.floatingPointControlStatus, inexact)
            processor = run([Self.operation(Self.double, 0, 0, 4, 0x24)], 3e10.bitPattern, exactly: exactly)
            XCTAssertEqual(UInt32(truncatingIfNeeded: processor.floatingPointRegisters[4]), 0x7fff_ffff)
            XCTAssertEqual(processor.floatingPointControlStatus, invalid)
            processor = run([Self.operation(Self.double, 0, 0, 4, 0x0b)], (-0.5).bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], 0xffff_ffff_ffff_ffff, "floor.l.d")
            processor = run([Self.operation(Self.double, 0, 0, 4, 0x24)], 7.0.bitPattern, exactly: exactly)
            XCTAssertEqual(processor.floatingPointControlStatus, 0, "exact")
            // An integer of 63 bits goes to single precision in one rounding.
            processor = run([Self.operation(Self.doublewordInteger, 0, 0, 4, 0x20)], (1 << 62) + (1 << 38) + 1, exactly: exactly)
            XCTAssertEqual(UInt32(truncatingIfNeeded: processor.floatingPointRegisters[4]), 0x5e80_0001, "cvt.s.l")
            XCTAssertEqual(processor.floatingPointControlStatus, inexact)
            processor = run([Self.operation(Self.doublewordInteger, 0, 0, 4, 0x21)], (1 << 53) + 1, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], 0x4340_0000_0000_0000, "cvt.d.l")
            XCTAssertEqual(processor.floatingPointControlStatus, inexact)
            processor = run([Self.operation(Self.wordInteger, 0, 0, 4, 0x21)], 0xffff_fffe, exactly: exactly)
            XCTAssertEqual(processor.floatingPointRegisters[4], (-2.0).bitPattern, "cvt.d.w")
            XCTAssertEqual(processor.floatingPointControlStatus, 0)
            processor = run([Self.operation(Self.double, 0, 0, 4, 0x20)], 0.1.bitPattern, exactly: exactly)
            XCTAssertEqual(UInt32(truncatingIfNeeded: processor.floatingPointRegisters[4]), 0x3dcc_cccd, "cvt.s.d")
            XCTAssertEqual(processor.floatingPointControlStatus, inexact)
            processor = run([Self.operation(Self.double, 0, 0, 4, 0x20)], 1e300.bitPattern, exactly: exactly)
            XCTAssertEqual(UInt32(truncatingIfNeeded: processor.floatingPointRegisters[4]), 0x7f80_0000)
            XCTAssertEqual(processor.floatingPointControlStatus, Self.causeOverflow | Self.causeInexact | Self.flagOverflow | Self.flagInexact)
        }
    }

    func testWritingCauseBitsWithTheirEnablesInterruptsAtOnce() {
        let moveToControlStatus: UInt32 = 0x4400_0000 | (6 << 21) | (8 << 16) | (31 << 11)
        for exactly in [false, true] {
            for (value, interrupts) in [(UInt64(0x1080), true), (0x2_0000, true), (0x1000, false), (0x0f80, false)] {
                let harness = ProcessorTestHarness()
                harness.load([moveToControlStatus])
                harness.processor.executesExactly = exactly
                harness.processor.writeGeneralRegister(8, value)
                harness.processor.executeInstructions(1)
                XCTAssertEqual(harness.processor.floatingPointControlStatus, UInt32(value))
                XCTAssertEqual(harness.processor.programCounter, interrupts ? 0x8000_0180 : 0x8802_0004, String(value, radix: 16))
                if interrupts { XCTAssertEqual((harness.processor.cp0Cause >> 2) & 0x1f, MIPSExceptionCode.floatingPoint.rawValue) }
            }
        }
    }
}
