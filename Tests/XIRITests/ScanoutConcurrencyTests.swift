import XCTest
import Dispatch
@testable import XIRI

final class ScanoutConcurrencyTests: XCTestCase {
    // One MMIO producer; consumers only call the locked scanout API.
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

    func testScanoutWaitsForFramebufferLock() {
        let fixture = Fixture()
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        fixture.graphics.frameBufferLock.lock()
        DispatchQueue.global().async {
            started.signal()
            let pixels = fixture.graphics.renderTrueColorPixels()
            XCTAssertEqual(pixels.count, LightEntryGraphics.screenWidth * LightEntryGraphics.screenHeight)
            finished.signal()
        }
        let didStart = started.wait(timeout: .now() + 5)
        let whileLocked = finished.wait(timeout: .now() + 0.2)
        fixture.graphics.frameBufferLock.unlock()
        let afterUnlock = whileLocked == .success ? .success : finished.wait(timeout: .now() + 10)
        XCTAssertEqual(didStart, .success)
        XCTAssertEqual(whileLocked, .timedOut)
        XCTAssertEqual(afterUnlock, .success)
    }

    func testConcurrentScanoutNeverTearsDrawingPaletteMaskOrBlankingUpdates() {
        let fixture = Fixture()
        let iterations = 16
        let readerCount = 2
        let group = DispatchGroup()
        let ready = DispatchSemaphore(value: 0)
        let rendered = DispatchSemaphore(value: 0)
        let starts = (0..<readerCount).map { _ in DispatchSemaphore(value: 0) }
        fixture.write(0x84, UInt32(LightEntryGraphics.screenWidth - 1))
        fixture.write(0x88, UInt32(LightEntryGraphics.screenHeight - 1))
        for start in starts {
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                ready.signal()
                for _ in 0..<iterations {
                    guard start.wait(timeout: .now() + 30) == .success else {
                        XCTFail("Timed out waiting for scanout round")
                        return
                    }
                    let pixels = fixture.graphics.renderTrueColorPixels()
                    XCTAssertEqual(pixels.count, LightEntryGraphics.screenWidth * LightEntryGraphics.screenHeight)
                    let color = pixels[0]
                    // Every individual MMIO update leaves a uniform frame. A
                    // snapshot may observe any such state, but never a mixture
                    // or a partially transferred palette triple.
                    XCTAssertTrue([UInt32(0xff00_0000), 0xffff_0000, 0xff00_ff00,
                                   0xff12_3456, 0xffab_cdef].contains(color))
                    XCTAssertTrue(pixels.allSatisfy { $0 == color }, "Torn scanout")
                    rendered.signal()
                }
            }
        }
        for _ in starts { XCTAssertEqual(ready.wait(timeout: .now() + 5), .success) }
        for round in 0..<iterations {
            for start in starts { start.signal() }
            fixture.write(0x38, round.isMultiple(of: 2) ? 1 : 2)
            fixture.write(0x800, 0x3000_0309) // Whole-screen source-copy fill.
            fixture.port(0x4fe8, 0, 1)
            let components: [UInt32] = round.isMultiple(of: 2) ? [0x12, 0x34, 0x56] : [0xab, 0xcd, 0xef]
            for component in components { fixture.port(0x4fe8, 1, component) }
            fixture.port(0x4fe8, 2, 0)
            fixture.port(0x4fe8, 2, 0xff)
            fixture.port(0x4ff0, 6, 0)
            fixture.port(0x4ff0, 6, 4)
            for _ in starts { XCTAssertEqual(rendered.wait(timeout: .now() + 30), .success) }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(fixture.graphics.frameBufferGeneration, UInt64(iterations * 6))
        XCTAssertTrue(fixture.graphics.renderTrueColorPixels().allSatisfy { $0 == 0xff00_ff00 })
    }
}
