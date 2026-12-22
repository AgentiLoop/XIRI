import XCTest
@testable import XIRI

final class ExpressGraphicsMetalScanoutTests: XCTestCase {
    private func board() -> ExpressGraphics {
        let graphics = ExpressGraphics()
        XCTAssertTrue(graphics.writeRegister(offset: 0x6c004, byteCount: 1, value: 1))
        XCTAssertTrue(graphics.writeRegister(offset: 0x6c058, byteCount: 1, value: 0x0c))
        for channel: UInt32 in [0x6c0a0, 0x6c0c0, 0x6c0e0] {
            XCTAssertTrue(graphics.writeRegister(offset: channel, byteCount: 1, value: 0))
            for level in 0...255 {
                XCTAssertTrue(graphics.writeRegister(offset: channel + 4, byteCount: 1, value: UInt64(level)))
            }
            XCTAssertTrue(graphics.writeRegister(offset: channel, byteCount: 1, value: 4))
            XCTAssertTrue(graphics.writeRegister(offset: channel + 8, byteCount: 1, value: 255))
        }
        XCTAssertTrue(graphics.writeRegister(offset: 0x6c1b4, byteCount: 1, value: 0))
        XCTAssertTrue(graphics.writeRegister(offset: 0x6c1b0, byteCount: 1, value: 0))
        XCTAssertTrue(graphics.writeRegister(offset: 0x6c1a4, byteCount: 4, value: 0x0701_0000))
        XCTAssertTrue(graphics.writeRegister(offset: 0x6a078, byteCount: 4, value: 0))
        func command(_ opcode: UInt32, _ words: [UInt64]) {
            for (index, word) in words.enumerated() {
                XCTAssertTrue(graphics.writeRegister(offset: 0x40000 + (index == 0 ? opcode * 4 : 0),
                                                     byteCount: 4, value: word))
            }
        }
        command(401, [1])
        command(402, [0x12])
        command(405, [0, 0, 1279, 1023])
        return graphics
    }

    func testScanoutTiming() {
        let graphics = board()
        var times: [Double] = []
        for _ in 0..<25 {
            let start = ProcessInfo.processInfo.systemUptime
            let pixels = graphics.renderTrueColorPixels()
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            XCTAssertEqual(pixels.first, 0xff120000)
        }
        print("XS24 software scanout median ms: \(times.sorted()[times.count / 2])")
    }
}
