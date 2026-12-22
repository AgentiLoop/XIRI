import XCTest
@testable import XIRI

final class ExpressGraphicsFinishOrderingTests: XCTestCase {
    private func write(_ graphics: ExpressGraphics, _ offset: UInt32, _ value: UInt32) {
        XCTAssertTrue(graphics.writeRegister(offset: offset, byteCount: 4, value: UInt64(value)))
    }

    private func send(_ graphics: ExpressGraphics, _ command: UInt32, _ words: [UInt32]) {
        for (index, word) in words.enumerated() {
            write(graphics, 0x40000 + (index == 0 ? command : 0x1df) * 4, word)
        }
    }

    private func startedGraphics() -> ExpressGraphics {
        let graphics = ExpressGraphics()
        write(graphics, 0x6a078, 0)
        send(graphics, 0x1df, [1])
        send(graphics, 0x1e5, [10, 20, 64, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        write(graphics, 0x6a04c, 0)
        write(graphics, 0x6b000, 0)
        return graphics
    }

    private func flags(_ graphics: ExpressGraphics) -> UInt64? {
        graphics.readRegister(offset: 0x6a040, byteCount: 4).map { $0 & 7 }
    }

    func testFragmentIsPublishedBeforeFinishAndFinishDoesNotRequestAnotherFrame() {
        let graphics = startedGraphics()
        let generation = graphics.displayGeneration
        send(graphics, 0x402b, [6147, 6148, 0, Float(1).bitPattern, 0, 0])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 13, y: 24), 0)
        XCTAssertEqual(graphics.displayGeneration, generation)
        XCTAssertEqual(flags(graphics), 0)
        send(graphics, 0x1df, [Float(1).bitPattern])
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 13, y: 24), 0xff)
        XCTAssertGreaterThan(graphics.displayGeneration, generation)
        XCTAssertEqual(flags(graphics), 0)
        let renderedGeneration = graphics.displayGeneration
        var observedCompletion = false
        graphics.registerAccessHandler = { access in
            guard access.wasWrite, access.offset == 0x4028c else { return }
            observedCompletion = true
            XCTAssertTrue(access.handled)
            XCTAssertTrue(graphics.commandEngine.finishFlagThree)
            XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 13, y: 24), 0xff)
            XCTAssertEqual(graphics.displayGeneration, renderedGeneration)
        }
        send(graphics, 0x0a3, [0])
        graphics.registerAccessHandler = nil
        XCTAssertTrue(observedCompletion)
        XCTAssertEqual(flags(graphics), 1)
        XCTAssertEqual(graphics.readRegister(offset: 0x6b000, byteCount: 4), 1)
    }

    func testMailboxWritesPrecedeFinishAndUseBigEndianPublicReads() {
        let graphics = startedGraphics()
        let mailbox = UInt32(ExpressGraphicsGeometryCommandInterpreter.readbackMailboxSharedMemoryWord * 4)
        for offset in stride(from: UInt32(0), to: 12, by: 4) {
            write(graphics, mailbox + offset, 0xdeadbeef)
        }
        send(graphics, 0x0d0, [13, 24, 0])
        send(graphics, 0x068, [0])
        XCTAssertEqual(flags(graphics), 0)
        XCTAssertEqual(graphics.readRegister(offset: mailbox, byteCount: 4), 13)
        XCTAssertEqual(graphics.readRegister(offset: mailbox + 4, byteCount: 4), 24)
        XCTAssertEqual(graphics.readRegister(offset: mailbox + 8, byteCount: 4), 1)
        send(graphics, 0x0a3, [0])
        XCTAssertEqual(flags(graphics), 1)
        XCTAssertEqual((0..<4).map { graphics.readRegister(offset: mailbox + UInt32($0), byteCount: 1) },
                       [0, 0, 0, 13])
        write(graphics, 0x6b000, 0)
        send(graphics, 0x0cd, [0])
        XCTAssertEqual(flags(graphics), 0)
        XCTAssertEqual(graphics.readRegister(offset: mailbox, byteCount: 4), 10)
        XCTAssertEqual(graphics.readRegister(offset: mailbox + 4, byteCount: 4), 20)
        send(graphics, 0x0a3, [0])
        XCTAssertEqual(flags(graphics), 1)
    }

    func testClearedFinishDoesNotReappearFromStateWritesOrElapsedTime() {
        let graphics = startedGraphics()
        for iteration in 1...3 {
            send(graphics, 0x0a3, [0])
            XCTAssertEqual(flags(graphics), 1)
            write(graphics, 0x6b000, 0)
            send(graphics, 0x005, [0xffffff])
            graphics.advanceEmulatedTime(toInstructionCount: UInt64(iteration) * 1_000_000)
            XCTAssertEqual(flags(graphics), 0)
            XCTAssertEqual(graphics.readRegister(offset: 0x6b000, byteCount: 4), 0)
        }
        XCTAssertEqual(graphics.geometryCommandInterpreter.completedCommandCounts[0x0a3], 3)
    }

    func testCompletedDMAAndGeometryFinishUseIndependentLatches() {
        let graphics = startedGraphics()
        send(graphics, 0x0b5, [3, 4, 2, 1, 2, 0, 0])
        write(graphics, 0x6a068, 0x123456)
        XCTAssertEqual(flags(graphics), 0)
        write(graphics, 0x6a068, 0xabcdef)
        XCTAssertEqual(flags(graphics), 2)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 13, y: 24), 0x123456)
        XCTAssertEqual(graphics.frameBuffer.pixelWord(x: 14, y: 24), 0xabcdef)
        send(graphics, 0x0a3, [0])
        XCTAssertEqual(flags(graphics), 3)
        write(graphics, 0x6b000, 0)
        XCTAssertEqual(flags(graphics), 2)
        send(graphics, 0x0a3, [0])
        write(graphics, 0x6a04c, 0)
        XCTAssertEqual(flags(graphics), 1)
        write(graphics, 0x6b000, 0)
        XCTAssertEqual(flags(graphics), 0)
    }

    func testInvalidFinishAccessesDoNotSetOrClearLatch() {
        let graphics = startedGraphics()
        XCTAssertFalse(graphics.writeRegister(offset: 0x4028c, byteCount: 2, value: 0))
        XCTAssertFalse(graphics.writeRegister(offset: 0x4028d, byteCount: 4, value: 0))
        XCTAssertFalse(graphics.writeRegister(offset: 0x6b000, byteCount: 4, value: 2))
        XCTAssertEqual(flags(graphics), 0)
        send(graphics, 0x0a3, [0])
        XCTAssertFalse(graphics.writeRegister(offset: 0x6b000, byteCount: 2, value: 0))
        XCTAssertFalse(graphics.writeRegister(offset: 0x6b000, byteCount: 4, value: 2))
        XCTAssertEqual(flags(graphics), 1)
    }
}
