// MachinePace.swift — how far a machine's time may run ahead of the host's.
//
// At its real speed the guest's time keeps to the clock. At full speed only
// the time the guest waits does: work is done as fast as the host can, and yet
// the guest's clocks, key repeat and screen saver do not race while it is idle.

public struct MachinePace {
    public var isFullSpeed: Bool
    /// Seconds of the guest that the host still owes.
    private var ahead = 0.0
    private var lastTime: Double

    /// Times are seconds of a clock that cannot be set back.
    public init(isFullSpeed: Bool, now: Double) {
        self.isFullSpeed = isFullSpeed
        lastTime = now
    }

    /// After a piece of work: how long to sleep before the next.
    public mutating func pause(afterInstructions instructions: UInt64, idle: UInt64, now: Double) -> Double {
        let counted = isFullSpeed ? min(idle, instructions) : instructions
        ahead += Double(counted) / Double(EmulatedTimeBase.processorClockHertz) - (now - lastTime)
        lastTime = now
        // What was lost is not caught up with: at real speed beyond half a
        // second, and at full speed there is nothing to catch up with.
        if ahead < (isFullSpeed ? 0 : -0.5) { ahead = 0 }
        return ahead > 0.002 ? min(ahead, 0.05) : 0
    }
}
