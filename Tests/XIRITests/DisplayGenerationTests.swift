import XCTest
import Dispatch
@testable import XIRI

final class DisplayGenerationTests: XCTestCase {
    // Only the producer accesses MMIO; readers use the synchronized public API.
    private final class Fixture: @unchecked Sendable {
        let graphics = LightEntryGraphics()
        func write(_ register: UInt32, _ value: UInt32) {
            _ = graphics.writeRegister(offset: 0x003f_0000 + register, byteCount: 4, value: UInt64(value))
        }
        func port(_ register: UInt32, _ function: UInt32, _ value: UInt32) {
            write(0x47ec, function)
            write(register, value)
        }
    }

    func testGenerationReadWaitsForFramebufferLock() {
        let fixture = Fixture()
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        fixture.graphics.frameBufferLock.lock()
        DispatchQueue.global().async {
            started.signal()
            _ = fixture.graphics.frameBufferGeneration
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

    func testConcurrentReadersObserveDrawingAndConfigurationGenerations() {
        let fixture = Fixture()
        let graphics = fixture.graphics
        let iterations = 1_000
        let group = DispatchGroup()
        let ready = DispatchSemaphore(value: 0)
        let start = DispatchSemaphore(value: 0)
        fixture.write(0x38, 7)
        XCTAssertEqual(graphics.frameBufferGeneration, 0)
        group.enter()
        DispatchQueue.global().async {
            ready.signal()
            start.wait()
            for _ in 0..<iterations {
                fixture.write(0x800, 0x3000_0121) // Drawing.
                fixture.port(0x4ff0, 6, 4) // VC1 system control.
                fixture.port(0x4ff0, 5, 0)
                fixture.port(0x4ff0, 4, 0x26)
                fixture.port(0x4ff0, 0, 0) // VC1 register.
                fixture.port(0x4fe8, 0, 7)
                fixture.port(0x4fe8, 1, 0x12)
                fixture.port(0x4fe8, 1, 0x34)
                fixture.port(0x4fe8, 1, 0x56) // Complete palette triple.
                fixture.port(0x4fe8, 2, 0xff) // Pixel mask.
                fixture.port(0x4fe8, 0, 0x82)
                fixture.port(0x4fe8, 6, 3) // DAC control.
            }
            group.leave()
        }
        for _ in 0..<3 {
            group.enter()
            DispatchQueue.global().async {
                ready.signal()
                start.wait()
                var previous: UInt64 = 0
                for _ in 0..<(iterations * 6) {
                    let current = fixture.graphics.frameBufferGeneration
                    XCTAssertGreaterThanOrEqual(current, previous)
                    XCTAssertLessThanOrEqual(current, UInt64(iterations * 6))
                    previous = current
                }
                group.leave()
            }
        }
        for _ in 0..<4 { XCTAssertEqual(ready.wait(timeout: .now() + 5), .success) }
        for _ in 0..<4 { start.signal() }
        XCTAssertEqual(group.wait(timeout: .now() + 20), .success)
        XCTAssertEqual(graphics.frameBufferGeneration, UInt64(iterations * 6))
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff12_3456)
    }
}
