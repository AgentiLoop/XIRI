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

    func testScanoutTiming() throws {
        let graphics = board()
        let metal = try XCTUnwrap(ExpressGraphicsMetalScanout(), "Metal scanout must initialize on this test host")
        for accelerated in [false, true] {
            var times: [Double] = []
            for _ in 0..<25 {
                let start = ProcessInfo.processInfo.systemUptime
                let pixels = accelerated ? metal.render(graphics) : graphics.renderTrueColorPixels()
                times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                XCTAssertEqual(pixels?.first, 0xff120000)
            }
            print("XS24 \(accelerated ? "Metal" : "software") scanout median ms: \(times.sorted()[times.count / 2])")
        }
        XCTAssertEqual(metal.render(graphics), graphics.renderTrueColorPixels())
    }

    func testAllModesMasksTablesAndCursorMatchSoftware() throws {
        let graphics = board()
        let metal = try XCTUnwrap(ExpressGraphicsMetalScanout())
        func write(_ offset: UInt32, _ value: UInt64, _ width: Int = 1) {
            XCTAssertTrue(graphics.writeRegister(offset: offset, byteCount: width, value: value))
        }
        func address(_ value: UInt64) { write(0x6c054, value >> 8); write(0x6c050, value & 255) }
        func command(_ opcode: UInt32, _ words: [UInt64]) {
            for (index, word) in words.enumerated() { write(0x40000 + (index == 0 ? opcode * 4 : 0), word, 4) }
        }
        // Different colours in every mapper and palette slot, nonidentity ramps.
        for mapper in 0..<5 {
            let base = UInt32(0x6c100 + mapper * 32)
            write(base + 20, 0); write(base + 16, 0)
            for index in 0..<8192 {
                for channel in 0..<3 { write(base + 8, UInt64((index * (channel * 14 + 3) + mapper * 29) & 255)) }
            }
        }
        for channel in 0..<3 {
            let base = UInt32(0x6c0a0 + channel * 32)
            write(base, 0)
            for level in 0..<256 { write(base + 4, UInt64((level * 7 + channel * 19) & 255)) }
            write(base, 4); write(base + 8, UInt64([0xf7, 0xbd, 0x7f][channel]))
        }
        // X rectangles write all pixel/auxiliary planes through the public FIFO.
        // Geometry-free textport boxes provide distinct spatial samples.
        for row in 0..<16 {
            command(402, [UInt64(row * 13)])
            command(405, [UInt64(row * 17), UInt64(row * 53), UInt64(1279 - row * 11), UInt64(row * 53 + 35)])
        }
        // All 32 display IDs, including descending/duplicate run boundaries.
        address(0x7000)
        write(0x6c048, 6, 2)
        for word: UInt64 in [31, 10 << 5 | 3, 10 << 5 | 9, 8 << 5 | 17, 326 << 5 | 22, 940 << 5 | 29] {
            write(0x6c048, word, 2)
        }
        address(0x1000)
        for _ in 0..<1024 { write(0x6c048, 0x7000, 2) }
        address(0x40); write(0x6c040, 0x1000, 2)
        address(0x7800)
        for word in 0..<128 { write(0x6c048, UInt64((word * 1277 + 0x8421) & 65535), 2) }
        address(0); write(0x6c040, 0x800, 2)
        address(0x20)
        for value: UInt64 in [0x7800, 250 + 7, 35 + 3] { write(0x6c040, value, 2) }
        write(0x6c058, 0x3c)
        for display in 0..<4 {
            for planes in 0..<8 {
                for mapper in 0..<5 {
                    let base = UInt32(0x6c100 + mapper * 32)
                    write(base + 20, 0); write(base + 16, 0)
                    for id in 0..<32 {
                        let mode = UInt64((id % 32) << 27 | planes << 24 | 15 << 20 | display << 16 | (id % 16) << 9 | 3 << 5 | id)
                        write(base + 4, mode, 4)
                    }
                }
                XCTAssertEqual(metal.render(graphics), graphics.renderTrueColorPixels(), "display \(display), planes \(planes)")
            }
        }
        write(0x6c058, 0x08)
        XCTAssertEqual(metal.render(graphics), graphics.renderTrueColorPixels())
        write(0x6c058, 0x3c); write(0x6c004, 0)
        XCTAssertEqual(metal.render(graphics), graphics.renderTrueColorPixels())
    }
}
