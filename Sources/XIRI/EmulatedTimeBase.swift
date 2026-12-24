// EmulatedTimeBase.swift
// The machine clock. Every device measures time in executed processor
// instructions; the Indigo R4000 runs its pipeline at 100 MHz, so one
// emulated microsecond is 100 instructions. Loops that count down to let
// time pass take as many cycles as on the R4000 (MIPSProcessor.passBranchDelay).

public enum EmulatedTimeBase {
    public static let processorInstructionsPerMicrosecond: UInt64 = 100
    public static let processorClockHertz: UInt64 = 100_000_000
}

/// A device that needs to see time pass (timers, serial lines, DMA).
public protocol TimedDevice: AnyObject {
    func advanceEmulatedTime(toInstructionCount currentInstructionCount: UInt64)
}
