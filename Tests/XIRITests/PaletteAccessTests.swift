import XCTest
@testable import XIRI

final class PaletteAccessTests: XCTestCase {
    private final class Fixture: @unchecked Sendable {
        let graphics = LightEntryGraphics()
    }

    func testDirectMutationInvalidatesAndSnapshotsRemainIndependent() {
        let graphics = LightEntryGraphics()
        let original = graphics.palette
        XCTAssertEqual(graphics.frameBufferGeneration, 0)
        graphics.palette[0] = 0x123456
        XCTAssertEqual(graphics.frameBufferGeneration, 1)
        XCTAssertEqual(original[0], 0)
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff123456)
        graphics.palette = [UInt32](repeating: 0xabcdef, count: 1024)
        XCTAssertEqual(graphics.frameBufferGeneration, 2)
        XCTAssertTrue(graphics.renderTrueColorPixels().allSatisfy { $0 == 0xffabcdef })
        var snapshot = graphics.palette
        snapshot[0] = 0
        XCTAssertEqual(graphics.palette[0], 0xabcdef)
        XCTAssertEqual(graphics.frameBufferGeneration, 2)
    }

    func testThrowingInoutMutationReleasesLockAndInvalidates() {
        enum Stop: Error { case requested }
        func change(_ palette: inout [UInt32]) throws {
            palette[0] = 0x654321
            throw Stop.requested
        }
        let graphics = LightEntryGraphics()
        XCTAssertThrowsError(try change(&graphics.palette))
        let unlocked = graphics.frameBufferLock.try()
        XCTAssertTrue(unlocked)
        if unlocked { graphics.frameBufferLock.unlock() }
        guard unlocked else { return }
        XCTAssertEqual(graphics.frameBufferGeneration, 1)
        XCTAssertEqual(graphics.palette[0], 0x654321)
    }

    func testConcurrentSubscriptMutationsMMIOAndScanout() {
        let fixture = Fixture()
        let graphics = fixture.graphics
        graphics.palette = [UInt32](repeating: 0, count: 1024)
        let start = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        let rounds = 16
        for worker in 0..<4 {
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                start.wait()
                for iteration in 1...rounds {
                    switch worker {
                    case 0, 1:
                        // Holding the lock across the inout access must prevent
                        // lost updates, not merely protect separate get/set calls.
                        fixture.graphics.palette[worker] += 1
                    case 2:
                        func write(_ register: UInt32, _ value: UInt64) {
                            XCTAssertTrue(fixture.graphics.writeRegister(offset: 0x003f0000 + register, byteCount: 4, value: value))
                        }
                        write(0x4fec, 0)
                        write(0x4fe8, 9)
                        write(0x4fec, 1)
                        for _ in 0..<3 { write(0x4fe8, UInt64(iteration)) }
                    default:
                        let snapshot = fixture.graphics.palette
                        XCTAssertEqual(snapshot.count, 1024)
                        XCTAssertLessThanOrEqual(snapshot[0], UInt32(rounds))
                        XCTAssertLessThanOrEqual(snapshot[1], UInt32(rounds))
                        XCTAssertEqual(snapshot[9] & 0xff, (snapshot[9] >> 8) & 0xff)
                        XCTAssertEqual(snapshot[9] & 0xff, snapshot[9] >> 16)
                        let pixels = fixture.graphics.renderTrueColorPixels()
                        XCTAssertEqual(pixels.count, 1024 * 768)
                        XCTAssertTrue(pixels.allSatisfy { $0 == pixels[0] })
                        XCTAssertLessThanOrEqual(pixels[0] & 0xffffff, UInt32(rounds))
                    }
                }
            }
        }
        for _ in 0..<4 { start.signal() }
        guard group.wait(timeout: .now() + 60) == .success else {
            XCTFail("palette workers failed to complete")
            return
        }
        XCTAssertEqual(graphics.palette[0], UInt32(rounds))
        XCTAssertEqual(graphics.palette[1], UInt32(rounds))
        XCTAssertEqual(graphics.palette[9], UInt32(rounds) * 0x010101)
        XCTAssertEqual(graphics.frameBufferGeneration, UInt64(1 + rounds * 3))
    }
}
