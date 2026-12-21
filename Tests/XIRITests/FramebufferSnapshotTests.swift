import XCTest
import Dispatch
@testable import XIRI

final class FramebufferSnapshotTests: XCTestCase {
    // One MMIO producer; readers only use the public snapshot API.
    private final class Fixture: @unchecked Sendable {
        let graphics = LightEntryGraphics()
        func write(_ register: UInt32, _ value: UInt32) {
            _ = graphics.writeRegister(offset: 0x003f_0000 + register, byteCount: 4, value: UInt64(value))
        }
        func fill(_ color: UInt32) {
            write(0x38, color)
            write(0x800, 0x3000_0309)
        }
    }

    func testSnapshotWaitsForDrawingLock() {
        let fixture = Fixture()
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        fixture.graphics.frameBufferLock.lock()
        DispatchQueue.global().async {
            started.signal()
            XCTAssertEqual(fixture.graphics.frameBuffer.count, 1024 * 768)
            finished.signal()
        }
        let didStart = started.wait(timeout: .now() + 5)
        let whileLocked = finished.wait(timeout: .now() + 0.2)
        fixture.graphics.frameBufferLock.unlock()
        let afterUnlock = whileLocked == .success ? .success : finished.wait(timeout: .now() + 5)
        XCTAssertEqual(didStart, .success)
        XCTAssertEqual(whileLocked, .timedOut)
        XCTAssertEqual(afterUnlock, .success)
    }

    func testSnapshotsRemainIndependentOfDrawingAndLocalMutation() {
        let fixture = Fixture()
        let initial = fixture.graphics.frameBuffer
        fixture.fill(1)
        var snapshot = fixture.graphics.frameBuffer
        fixture.fill(2)
        XCTAssertEqual(initial[0], 0)
        XCTAssertEqual(snapshot[0], 1)
        XCTAssertEqual(fixture.graphics.frameBuffer[0], 2)
        let generation = fixture.graphics.frameBufferGeneration
        snapshot[0] = 7
        XCTAssertEqual(fixture.graphics.frameBuffer[0], 2)
        XCTAssertEqual(fixture.graphics.frameBufferGeneration, generation)
        XCTAssertEqual(fixture.graphics.renderTrueColorPixels()[0], 0xff00_ff00)
    }

    func testConcurrentReadersRetainUntornSnapshotsAcrossDrawing() {
        let fixture = Fixture()
        fixture.write(0x84, 1023)
        fixture.write(0x88, 767)
        let rounds = 16
        let group = DispatchGroup()
        let captured = DispatchSemaphore(value: 0)
        let inspected = DispatchSemaphore(value: 0)
        let starts = (0..<2).map { _ in DispatchSemaphore(value: 0) }
        let releases = (0..<2).map { _ in DispatchSemaphore(value: 0) }
        for reader in 0..<2 {
            let start = starts[reader], release = releases[reader]
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                for round in 0..<rounds {
                    guard start.wait(timeout: .now() + 30) == .success else {
                        XCTFail("Timed out starting snapshot round"); return
                    }
                    let snapshot = fixture.graphics.frameBuffer
                    let first = snapshot[0]
                    captured.signal()
                    guard release.wait(timeout: .now() + 30) == .success else {
                        XCTFail("Timed out waiting for subsequent drawing"); return
                    }
                    XCTAssertEqual(snapshot.count, 1024 * 768)
                    XCTAssertTrue([UInt8(round), UInt8(round + 1)].contains(first))
                    XCTAssertTrue(snapshot.allSatisfy { $0 == first }, "Torn or mutated retained snapshot")
                    inspected.signal()
                }
            }
        }
        for round in 0..<rounds {
            for start in starts { start.signal() }
            fixture.fill(UInt32(round + 1))
            for _ in starts { XCTAssertEqual(captured.wait(timeout: .now() + 30), .success) }
            // Both readers retain their arrays across another device write.
            fixture.fill(UInt32(round + 1))
            for release in releases { release.signal() }
            for _ in starts { XCTAssertEqual(inspected.wait(timeout: .now() + 30), .success) }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success)
        XCTAssertTrue(fixture.graphics.frameBuffer.allSatisfy { $0 == UInt8(rounds) })
        XCTAssertEqual(fixture.graphics.frameBufferGeneration, UInt64(rounds * 2))
    }
}
