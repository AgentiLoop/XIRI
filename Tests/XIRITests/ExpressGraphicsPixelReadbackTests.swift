import XCTest
@testable import XIRI

/// The mailbox pixel read (command 0x0ad). IRIX 5.3's interp sent it for the
/// pixel under the pointer and polled finish flag 3 without sending a finish
/// command; unanswered, it spun for good and the desktop stood still.
final class ExpressGraphicsPixelReadbackTests: XCTestCase {
    private let mailbox = UInt32(ExpressGraphicsGeometryCommandInterpreter.readbackMailboxSharedMemoryWord * 4)

    private func write(_ graphics: ExpressGraphics, _ offset: UInt32, _ value: UInt32) {
        XCTAssertTrue(graphics.writeRegister(offset: offset, byteCount: 4, value: UInt64(value)))
    }

    private func send(_ graphics: ExpressGraphics, _ command: UInt32, _ words: [UInt32]) {
        for (index, word) in words.enumerated() {
            write(graphics, 0x40000 + (index == 0 ? command : 0x1df) * 4, word)
        }
    }

    /// A 64 x 64 window with its bottom left corner at 10, 20.
    private func startedGraphics() -> ExpressGraphics {
        let graphics = ExpressGraphics()
        write(graphics, 0x6a078, 0)
        send(graphics, 0x1df, [1])
        send(graphics, 0x1e5, [10, 20, 64, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        write(graphics, 0x6a04c, 0)
        write(graphics, 0x6b000, 0)
        return graphics
    }

    private func finishFlagThree(_ graphics: ExpressGraphics) -> UInt64? {
        graphics.readRegister(offset: 0x6a040, byteCount: 4).map { $0 & 1 }
    }

    private func mailboxWords(_ graphics: ExpressGraphics, count: Int) -> [UInt64?] {
        (0..<count).map { graphics.readRegister(offset: mailbox + UInt32($0) * 4, byteCount: 4) }
    }

    /// Window pixels 3...4, 4...5 by pixel DMA, top row first: screen 13...14, 24...25.
    private func drawFourPixels(_ graphics: ExpressGraphics, _ pixels: [UInt32]) {
        send(graphics, 0x0b5, [3, 4, 2, 2, 2, 0, 0])
        for pixel in pixels { write(graphics, 0x6a068, pixel) }
        write(graphics, 0x6a04c, 0)
    }

    /// The words interp sent (gr2log of the hung session), with its
    /// coordinates replaced: packing 1, then x; y, 1, 1, 1, 0, 0.
    func testColorIndexPixelUnderThePointerReachesTheMailboxAndRaisesFinishFlagThree() {
        let graphics = startedGraphics()
        send(graphics, 0x004, [10])
        drawFourPixels(graphics, [0x111, 0x222, 0x123, 0x456])
        send(graphics, 0x0a7, [1])
        send(graphics, 0x0a8, [0])
        send(graphics, 0x0bc, [0])
        XCTAssertEqual(finishFlagThree(graphics), 0)
        send(graphics, 0x0ad, [3, 4, 1, 1, 1, 0, 0])
        XCTAssertEqual(finishFlagThree(graphics), 1)
        XCTAssertEqual(graphics.readRegister(offset: mailbox, byteCount: 4), 0x0123_0000)
        XCTAssertEqual(graphics.readRegister(offset: mailbox, byteCount: 2), 0x123)
        write(graphics, 0x6b000, 0)
        send(graphics, 0x0bd, [0])
        XCTAssertEqual(finishFlagThree(graphics), 0)
        // Two sixteen-bit pixels share a word, the left one in the upper half.
        send(graphics, 0x0ad, [3, 4, 2, 2, 1, 0, 0])
        XCTAssertEqual(finishFlagThree(graphics), 1)
        XCTAssertEqual(mailboxWords(graphics, count: 2), [0x0123_0456, 0x0111_0222])
    }

    func testFullColorRowsArriveBottomFirstOnePixelAWord() {
        let graphics = startedGraphics()
        drawFourPixels(graphics, [0x111111, 0x222222, 0x333333, 0x444444])
        send(graphics, 0x0bc, [0])
        // IRIS GL names one word a row whatever the width.
        send(graphics, 0x0ad, [3, 4, 2, 2, 1, 0, 0])
        XCTAssertEqual(finishFlagThree(graphics), 1)
        XCTAssertEqual(mailboxWords(graphics, count: 4), [0xff33_3333, 0xff44_4444, 0xff11_1111, 0xff22_2222])
    }

    /// interp and cedit pick colours from other windows: the read is not
    /// clipped to the window, and nothing is read off the screen.
    func testReadReachesOutsideTheWindowAndOffTheScreenReadsZero() {
        let graphics = startedGraphics()
        drawFourPixels(graphics, [0x111111, 0x222222, 0x333333, 0x444444])
        send(graphics, 0x1e5, [100, 200, 64, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        send(graphics, 0x0ad, [UInt32(bitPattern: 13 - 100), UInt32(bitPattern: 24 - 200), 1, 1, 1, 0, 0])
        XCTAssertEqual(finishFlagThree(graphics), 1)
        XCTAssertEqual(graphics.readRegister(offset: mailbox, byteCount: 4), 0xff33_3333)
        write(graphics, 0x6b000, 0)
        send(graphics, 0x0ad, [UInt32(bitPattern: -101), 0, 1, 1, 1, 0, 0])
        XCTAssertEqual(finishFlagThree(graphics), 1)
        XCTAssertEqual(graphics.readRegister(offset: mailbox, byteCount: 4), 0)
    }

    func testUnknownPackingIsRejectedWithoutFinishFlagThree() {
        let graphics = startedGraphics()
        send(graphics, 0x0a7, [4])
        for (index, word) in [UInt32(3), 4, 1, 1, 1, 0].enumerated() {
            write(graphics, 0x40000 + (index == 0 ? 0x0ad : 0x1df) * 4, word)
        }
        XCTAssertFalse(graphics.writeRegister(offset: 0x40000 + 0x1df * 4, byteCount: 4, value: 0))
        XCTAssertEqual(finishFlagThree(graphics), 0)
    }
}
