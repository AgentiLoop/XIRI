// InterruptControllerAndIntervalTimer.swift
// The INT2 interrupt controller of the Indigo (IP20) with its Intel 8254
// programmable interval timer, mapped at physical 0x1fb801c0.
//
// Register layout (8-bit registers, one per 32-bit word, value in the low
// byte), as published in NetBSD's sgimips int2reg.h:
//   0x03 local 0 status   0x07 local 0 mask
//   0x0b local 1 status   0x0f local 1 mask
//   0x13 mappable status  0x17 map mask 0   0x1b map mask 1   0x1f map polarity
//   0x23 timer clear      0x27 error status
// On the IP20 bit 3 of register 0x1f gates the vertical retrace interrupt
// (local 1 bit 7): the IRIX graphics drivers set it to arm the latch and
// pulse it low to acknowledge a retrace.
//   0x33/0x37/0x3b counters 0/1/2           0x3f 8254 control word
// Local 0 drives processor interrupt pin 0 (Cause.IP2), local 1 pin 1 (IP3).
// Counter 2 is clocked by a 1 MHz master clock and in turn clocks counters
// 0 and 1, whose outputs drive pins 2 and 3 (IP4, IP5).
// The 8254 behaviour follows Intel's 8254 data sheet (order 231164).

import Foundation

public final class ProgrammableIntervalCounter {
    public var reloadValue: UInt32 = 0x10000
    public var countingMode: UInt8 = 0
    public var accessMode: UInt8 = 3          // 1 = LSB only, 2 = MSB only, 3 = LSB then MSB
    var writeExpectsMostSignificantByte = false
    var readReturnsMostSignificantByte = false
    var pendingLeastSignificantByte: UInt8 = 0
    var latchedCountValue: UInt16?
    public var isCounting = false
    /// Input clock ticks elapsed since the counter was loaded.
    var inputTicksAtLoad: UInt64 = 0
    var expiredPeriodsReported: UInt64 = 0

    func currentCount(atInputTick inputTick: UInt64) -> UInt16 {
        guard isCounting else { return UInt16(truncatingIfNeeded: reloadValue) }
        let elapsedTicks = inputTick &- inputTicksAtLoad
        let period = UInt64(max(reloadValue, 1))
        switch countingMode {
        case 2, 3, 6, 7:
            return UInt16(truncatingIfNeeded: period - (elapsedTicks % period))
        default:
            return UInt16(truncatingIfNeeded: (period &- elapsedTicks) & 0xffff)
        }
    }

    /// Number of times the output has signalled terminal count since loading.
    func completedPeriods(atInputTick inputTick: UInt64) -> UInt64 {
        guard isCounting else { return 0 }
        let elapsedTicks = inputTick &- inputTicksAtLoad
        let period = UInt64(max(reloadValue, 1))
        switch countingMode {
        case 2, 3, 6, 7: return elapsedTicks / period
        default: return elapsedTicks >= period ? 1 : 0
        }
    }
}

public final class InterruptControllerAndIntervalTimer: MemoryMappedDevice, TimedDevice {
    public var localZeroStatus: UInt8 = 0
    public var localZeroMask: UInt8 = 0
    public var localOneStatus: UInt8 = 0
    public var localOneMask: UInt8 = 0
    public var mappableStatus: UInt8 = 0
    public var mapMaskZero: UInt8 = 0
    public var mapMaskOne: UInt8 = 0
    public var mapPolarity: UInt8 = 0
    public var errorStatus: UInt8 = 0
    public var timerZeroInterruptPending = false
    public var timerOneInterruptPending = false

    public let counters = [ProgrammableIntervalCounter(), ProgrammableIntervalCounter(), ProgrammableIntervalCounter()]
    var currentInstructionCount: UInt64 = 0

    /// Wired by the machine: (processor pin index, asserted).
    public var processorInterruptLineSetter: ((Int, Bool) -> Void)?
    /// The time of the access under way. Devices are otherwise told the time
    /// only every 1000 instructions, ten ticks of the master clock.
    public var currentTimeProvider: (() -> UInt64)?

    public static let masterClockHertz: UInt64 = 1_000_000

    public init() {}

    var masterClockTicks: UInt64 {
        currentInstructionCount / EmulatedTimeBase.processorInstructionsPerMicrosecond
    }

    var cascadedClockTickBase: UInt64 = 0

    /// Counters 0 and 1 see a continuous clock even when counter 2 is reloaded.
    var cascadedClockTicks: UInt64 {
        cascadedClockTickBase &+ counters[2].completedPeriods(atInputTick: masterClockTicks)
    }

    func inputTicks(forCounter counterIndex: Int) -> UInt64 {
        counterIndex == 2 ? masterClockTicks : cascadedClockTicks
    }

    // MARK: Device sources

    /// Raises or lowers one of the local 0 / local 1 interrupt sources.
    public func setLocalInterruptSource(group: Int, bit: Int, asserted: Bool) {
        let bitMask = UInt8(1 << bit)
        if group == 0 {
            if asserted { localZeroStatus |= bitMask } else { localZeroStatus &= ~bitMask }
        } else {
            if asserted { localOneStatus |= bitMask } else { localOneStatus &= ~bitMask }
        }
        updateProcessorInterruptLines()
    }

    /// Local 1 bit 7: vertical retrace of the graphics board (GIO interrupt 2).
    public static let verticalRetraceLocalOneBit: UInt8 = 0x80
    static let verticalRetraceEnableBit: UInt8 = 0x08
    /// Mappable status bit 0: the vertical status level of an Express graphics
    /// board, low during vertical blanking. The IP20 -005 PROM waits at
    /// 0xbfc068f4...0xbfc06914 for this bit to read 0 and then 1 before it
    /// goes on to the board's colour maps. The same wait on the Indigo2's
    /// signal is described in techomancer/gr2 GR2.h ("Vertical status level").
    public static let graphicsVerticalStatusMappableBit: UInt8 = 0x01

    public func setGraphicsVerticalStatusLevel(isHigh: Bool) {
        if isHigh { mappableStatus |= InterruptControllerAndIntervalTimer.graphicsVerticalStatusMappableBit }
        else { mappableStatus &= ~InterruptControllerAndIntervalTimer.graphicsVerticalStatusMappableBit }
    }

    /// The graphics board reached vertical blanking; latched while armed.
    public func signalVerticalRetrace() {
        guard mapPolarity & InterruptControllerAndIntervalTimer.verticalRetraceEnableBit != 0 else { return }
        localOneStatus |= InterruptControllerAndIntervalTimer.verticalRetraceLocalOneBit
        updateProcessorInterruptLines()
    }

    public func updateProcessorInterruptLines() {
        guard let setLine = processorInterruptLineSetter else { return }
        setLine(0, (localZeroStatus & localZeroMask) != 0)
        setLine(1, (localOneStatus & localOneMask) != 0)
        setLine(2, timerZeroInterruptPending)
        setLine(3, timerOneInterruptPending)
    }

    public func advanceEmulatedTime(toInstructionCount currentInstructionCount: UInt64) {
        self.currentInstructionCount = currentInstructionCount
        for (counterIndex, counter) in counters.enumerated() where counterIndex < 2 && counter.isCounting {
            let periods = counter.completedPeriods(atInputTick: inputTicks(forCounter: counterIndex))
            if periods > counter.expiredPeriodsReported {
                counter.expiredPeriodsReported = periods
                if counterIndex == 0 { timerZeroInterruptPending = true } else { timerOneInterruptPending = true }
            }
        }
        updateProcessorInterruptLines()
    }

    // MARK: Registers

    private func noteCurrentTime() {
        if let now = currentTimeProvider?(), now > currentInstructionCount { currentInstructionCount = now }
    }

    public func readRegister(offset: UInt32, byteCount: Int) -> UInt64? {
        let registerOffset = offset | 3
        if registerOffset >= 0x33 { noteCurrentTime() }
        let value: UInt8
        switch registerOffset {
        case 0x03: value = localZeroStatus
        case 0x07: value = localZeroMask
        case 0x0b: value = localOneStatus
        case 0x0f: value = localOneMask
        case 0x13: value = mappableStatus
        case 0x17: value = mapMaskZero
        case 0x1b: value = mapMaskOne
        case 0x1f: value = mapPolarity
        case 0x27: value = errorStatus
        case 0x33, 0x37, 0x3b: value = readCounter(Int((registerOffset - 0x33) / 4))
        default: value = 0
        }
        return UInt64(value)
    }

    public func writeRegister(offset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        let byteValue = UInt8(truncatingIfNeeded: value)
        if offset | 3 >= 0x33 { noteCurrentTime() }
        switch offset | 3 {
        case 0x07: localZeroMask = byteValue
        case 0x0f: localOneMask = byteValue
        case 0x17: mapMaskZero = byteValue
        case 0x1b: mapMaskOne = byteValue
        case 0x1f:
            mapPolarity = byteValue
            if byteValue & InterruptControllerAndIntervalTimer.verticalRetraceEnableBit == 0 {
                localOneStatus &= ~InterruptControllerAndIntervalTimer.verticalRetraceLocalOneBit
            }
        case 0x23:
            if (byteValue & 1) != 0 { timerZeroInterruptPending = false }
            if (byteValue & 2) != 0 { timerOneInterruptPending = false }
        case 0x27: errorStatus = 0
        case 0x33, 0x37, 0x3b: writeCounter(Int(((offset | 3) - 0x33) / 4), byteValue)
        case 0x3f: writeControlWord(byteValue)
        default: break
        }
        updateProcessorInterruptLines()
        return true
    }

    func writeControlWord(_ controlWord: UInt8) {
        let counterIndex = Int(controlWord >> 6)
        guard counterIndex < 3 else { return } // read-back command is not used by SGI software
        let counter = counters[counterIndex]
        let requestedAccess = (controlWord >> 4) & 3
        if requestedAccess == 0 {
            counter.latchedCountValue = counter.currentCount(atInputTick: inputTicks(forCounter: counterIndex))
            return
        }
        if counterIndex == 2 { cascadedClockTickBase = cascadedClockTicks }
        counter.accessMode = requestedAccess
        counter.countingMode = (controlWord >> 1) & 7
        counter.writeExpectsMostSignificantByte = false
        counter.readReturnsMostSignificantByte = false
        counter.latchedCountValue = nil
        counter.isCounting = false
    }

    func writeCounter(_ counterIndex: Int, _ byteValue: UInt8) {
        let counter = counters[counterIndex]
        var completedValue: UInt32?
        switch counter.accessMode {
        case 1: completedValue = UInt32(byteValue)
        case 2: completedValue = UInt32(byteValue) << 8
        default:
            if counter.writeExpectsMostSignificantByte {
                completedValue = (UInt32(byteValue) << 8) | UInt32(counter.pendingLeastSignificantByte)
                counter.writeExpectsMostSignificantByte = false
            } else {
                counter.pendingLeastSignificantByte = byteValue
                counter.writeExpectsMostSignificantByte = true
            }
        }
        if let newReload = completedValue {
            if counterIndex == 2 { cascadedClockTickBase = cascadedClockTicks }
            counter.reloadValue = newReload == 0 ? 0x10000 : newReload
            counter.inputTicksAtLoad = inputTicks(forCounter: counterIndex)
            counter.expiredPeriodsReported = 0
            counter.isCounting = true
        }
    }

    func readCounter(_ counterIndex: Int) -> UInt8 {
        let counter = counters[counterIndex]
        let countValue = counter.latchedCountValue ?? counter.currentCount(atInputTick: inputTicks(forCounter: counterIndex))
        switch counter.accessMode {
        case 1:
            counter.latchedCountValue = nil
            return UInt8(truncatingIfNeeded: countValue)
        case 2:
            counter.latchedCountValue = nil
            return UInt8(truncatingIfNeeded: countValue >> 8)
        default:
            if counter.readReturnsMostSignificantByte {
                counter.readReturnsMostSignificantByte = false
                counter.latchedCountValue = nil
                return UInt8(truncatingIfNeeded: countValue >> 8)
            }
            counter.readReturnsMostSignificantByte = true
            if counter.latchedCountValue == nil { counter.latchedCountValue = countValue }
            return UInt8(truncatingIfNeeded: countValue)
        }
    }
}

// MARK: Saved states

extension ProgrammableIntervalCounter {
    func transferState(_ state: MachineState) {
        state("reloadValue", &reloadValue)
        state("countingMode", &countingMode)
        state("accessMode", &accessMode)
        state("writeExpectsMostSignificantByte", &writeExpectsMostSignificantByte)
        state("readReturnsMostSignificantByte", &readReturnsMostSignificantByte)
        state("pendingLeastSignificantByte", &pendingLeastSignificantByte)
        state("latchedCountValue", &latchedCountValue)
        state("isCounting", &isCounting)
        state("inputTicksAtLoad", &inputTicksAtLoad)
        state("expiredPeriodsReported", &expiredPeriodsReported)
    }
}

// MARK: Saved states

extension InterruptControllerAndIntervalTimer {
    func transferState(_ state: MachineState) {
        state("localZeroStatus", &localZeroStatus)
        state("localZeroMask", &localZeroMask)
        state("localOneStatus", &localOneStatus)
        state("localOneMask", &localOneMask)
        state("mappableStatus", &mappableStatus)
        state("mapMaskZero", &mapMaskZero)
        state("mapMaskOne", &mapMaskOne)
        state("mapPolarity", &mapPolarity)
        state("errorStatus", &errorStatus)
        state("timerZeroInterruptPending", &timerZeroInterruptPending)
        state("timerOneInterruptPending", &timerOneInterruptPending)
        state("currentInstructionCount", &currentInstructionCount)
        state("cascadedClockTickBase", &cascadedClockTickBase)
        for (index, counter) in counters.enumerated() { state.group("counters\(index)") { counter.transferState(state) } }
    }
}
