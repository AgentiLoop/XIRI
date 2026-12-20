// EmulatedTimeBase.swift
// The machine clock. Every device measures time in executed processor
// instructions; the Indigo R4000 runs its pipeline at 100 MHz, so one
// emulated microsecond is 100 instructions.

public enum EmulatedTimeBase {
    public static let processorInstructionsPerMicrosecond: UInt64 = 100
    public static let processorClockHertz: UInt64 = 100_000_000
}

/// A device that needs to see time pass (timers, serial lines, DMA).
public protocol TimedDevice: AnyObject {
    func advanceEmulatedTime(toInstructionCount currentInstructionCount: UInt64)
}
