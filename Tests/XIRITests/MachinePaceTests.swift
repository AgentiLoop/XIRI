import XCTest
@testable import XIRI

final class MachinePaceTests: XCTestCase {
    /// Runs pieces of 10 ms on a host that needs `cost` seconds for each; returns the host's time for them.
    private func run(_ pace: inout MachinePace, from start: Double, pieces: Int, idle: UInt64, cost: Double) -> Double {
        var now = start
        for _ in 0..<pieces {
            now += cost
            now += pace.pause(afterInstructions: 1_000_000, idle: idle, now: now)
        }
        return now - start
    }

    func testRealSpeedKeepsToTheClockWhateverTheGuestDoes() {
        for idle in [0, 1_000_000] as [UInt64] {
            var pace = MachinePace(isFullSpeed: false, now: 5)
            XCTAssertEqual(run(&pace, from: 5, pieces: 1000, idle: idle, cost: 0.002), 10, accuracy: 0.02)
        }
    }

    func testFullSpeedHurriesWorkButNotWaiting() {
        var pace = MachinePace(isFullSpeed: true, now: 0)
        XCTAssertEqual(run(&pace, from: 0, pieces: 1000, idle: 0, cost: 0.002), 2, accuracy: 0.001)
        XCTAssertEqual(run(&pace, from: 2, pieces: 1000, idle: 1_000_000, cost: 0.001), 10, accuracy: 0.02)
        XCTAssertEqual(run(&pace, from: 12, pieces: 1000, idle: 500_000, cost: 0.001), 5, accuracy: 0.02)
    }

    func testChangingTheSpeedLeavesNothingToMakeUpFor() {
        var pace = MachinePace(isFullSpeed: true, now: 0)
        let end = run(&pace, from: 0, pieces: 10_000, idle: 0, cost: 0.002)
        pace.isFullSpeed = false
        XCTAssertEqual(run(&pace, from: end, pieces: 100, idle: 0, cost: 0.002), 1, accuracy: 0.02)
    }

    func testAShortDelayIsCaughtUpWithAndALongOneIsNot() {
        for (delay, expected) in [(0.3, 1.0), (4.0, 5.0)] {
            var pace = MachinePace(isFullSpeed: false, now: 0)
            _ = pace.pause(afterInstructions: 0, idle: 0, now: delay)
            XCTAssertEqual(delay + run(&pace, from: delay, pieces: 100, idle: 0, cost: 0.002), expected, accuracy: 0.02)
        }
    }
}
