// RealTimeClock.swift
// The National Semiconductor DP8573A real-time clock of the Indigo, mapped
// at physical 0x1fb80e00. Register n lives at byte offset (n << 2) + 3
// (NetBSD sgimips dpclock.c). The register map and BCD encoding follow the
// DP8573A data sheet; the time is taken from the host clock and the battery
// backed RAM (registers 0x1f and up in the clock's address window) is
// kept in memory.

import Foundation

public final class RealTimeClock: MemoryMappedDevice {
    var clockRegisters = [UInt8](repeating: 0, count: 32)
    var batteryBackedRAM = [UInt8](repeating: 0, count: 0x200)
    /// The unpatched IRIX 5.3 IP20 clock uses years since 1970.
    static let irixYearBase = 1970
    /// Another one makes two machines the same (Tests/ProcessorComparison).
    public var hostClock: () -> Date = Date.init

    public init() {
        clockRegisters[0x01] = 0x04 // real-time mode: 24-hour clock running
    }

    static func binaryCodedDecimal(_ value: Int) -> UInt8 {
        UInt8(((value / 10) % 10) << 4 | (value % 10))
    }

    func latchHostTimeIntoRegisters() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = hostClock()
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday, .nanosecond], from: now)
        let hundredths = (parts.nanosecond ?? 0) / 10_000_000
        clockRegisters[0x05] = RealTimeClock.binaryCodedDecimal(hundredths)
        clockRegisters[0x06] = RealTimeClock.binaryCodedDecimal(parts.second ?? 0)
        clockRegisters[0x07] = RealTimeClock.binaryCodedDecimal(parts.minute ?? 0)
        clockRegisters[0x08] = RealTimeClock.binaryCodedDecimal(parts.hour ?? 0)
        clockRegisters[0x09] = RealTimeClock.binaryCodedDecimal(parts.day ?? 1)
        clockRegisters[0x0a] = RealTimeClock.binaryCodedDecimal(parts.month ?? 1)
        clockRegisters[0x0b] = RealTimeClock.binaryCodedDecimal(((parts.year ?? 2000) - RealTimeClock.irixYearBase) % 100)
        clockRegisters[0x0e] = RealTimeClock.binaryCodedDecimal(parts.weekday ?? 1)
        // Time-save registers.
        clockRegisters[0x19] = clockRegisters[0x06]
        clockRegisters[0x1a] = clockRegisters[0x07]
        clockRegisters[0x1b] = clockRegisters[0x08]
        clockRegisters[0x1c] = clockRegisters[0x09]
        clockRegisters[0x1d] = clockRegisters[0x0a]
    }

    public func readRegister(offset: UInt32, byteCount: Int) -> UInt64? {
        let registerIndex = Int(offset >> 2)
        if registerIndex < 32 {
            if registerIndex >= 0x05 && registerIndex <= 0x1d { latchHostTimeIntoRegisters() }
            return UInt64(clockRegisters[registerIndex])
        }
        return UInt64(batteryBackedRAM[registerIndex % batteryBackedRAM.count])
    }

    public func writeRegister(offset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        let registerIndex = Int(offset >> 2)
        let byteValue = UInt8(truncatingIfNeeded: value)
        if registerIndex < 32 {
            clockRegisters[registerIndex] = byteValue
        } else {
            batteryBackedRAM[registerIndex % batteryBackedRAM.count] = byteValue
        }
        return true
    }
}

// MARK: Saved states

extension RealTimeClock {
    func transferState(_ state: MachineState) {
        state("clockRegisters", &clockRegisters)
        state("batteryBackedRAM", &batteryBackedRAM)
    }
}
