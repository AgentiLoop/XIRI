import XCTest
@testable import XIRI

/// A window opens or closes over a window of another pixel format: the host
/// must not show the format change before the repaint has settled.
final class ExpressGraphicsExposureHoldTests: XCTestCase {
    private let red: UInt32 = 0xffff_0000, green: UInt32 = 0xff00_ff00, blue: UInt32 = 0xff00_00ff
    /// 0x37 of the eight-bit window: grey through the palette, but a dark
    /// red where it is read as twenty-four-bit colour.
    private let grey: UInt32 = 0xff80_8080

    private var graphics: ExpressGraphics!
    private var scanout: ExpressGraphicsMetalScanout!

    private func write(_ offset: UInt32, _ value: UInt32, _ width: Int = 1) {
        XCTAssertTrue(graphics.writeRegister(offset: offset, byteCount: width, value: UInt64(value)))
    }
    private func send(_ command: UInt32, _ words: [UInt32]) {
        for (index, word) in words.enumerated() { write(0x40000 + (index == 0 ? command : 0x1df) * 4, word, 4) }
    }
    private func fill(_ pixel: UInt32, _ x: UInt32, _ y: UInt32, _ endX: UInt32, _ endY: UInt32) {
        send(332, [pixel, 0xffffff, 3, 0])
        send(304, [0, x, y, endX, endY])
    }
    /// Display ID 1, twenty-four-bit colour, on the left of x and ID 0,
    /// eight-bit colour index, from there on.
    private func setBoundary(_ x: UInt32) {
        write(0x6c054, 0x20); write(0x6c050, 0)
        for word in x == 0 ? [1, 0] : [2, 1, x << 5] as [UInt32] { write(0x6c048, word, 2) }
    }

    private func start(usesMetalRenderer: Bool = true) throws {
        graphics = ExpressGraphics(usesMetalRenderer: usesMetalRenderer)
        scanout = try XCTUnwrap(ExpressGraphicsMetalScanout())
        write(0x6c004, 1); write(0x6c058, 0x0c)
        for channel in [0x6c0a0, 0x6c0c0, 0x6c0e0] as [UInt32] {
            write(channel, 0)
            for level in 0...255 as ClosedRange<UInt32> { write(channel + 4, level) }
            write(channel, 4); write(channel + 8, 255)
        }
        write(0x6c1b4, 0); write(0x6c1b0, 0)
        write(0x6c1a4, 0x0200_0000, 4); write(0x6c1a4, 0x0601_0000, 4)
        write(0x6c1b4, 0); write(0x6c1b0, 0x37)
        write(0x6c1a8, 0x8080_8000, 4)
        // Every scanline uses the line table at 0x2000.
        write(0x6c054, 0x10); write(0x6c050, 0)
        for _ in 0..<1024 { write(0x6c048, 0x2000, 2) }
        setBoundary(640)
        write(0x6c054, 0); write(0x6c050, 0x40); write(0x6c040, 0x1000, 2)
        write(0x6a078, 0, 4); send(0x1df, [1])
        send(331, [0])
        fill(0x0000ff, 0, 0, 640, 1024)
        fill(0x37, 640, 0, 1280, 1024)
        XCTAssertEqual(frame(10).colors, [red, grey, grey])
    }

    /// The composed colours at x 100, 700 and 1200 on scanline 500.
    private func frame(_ now: TimeInterval) -> (colors: [UInt32], holds: Bool) {
        let picture = scanout.renderForPresentation(graphics, now: now)!
        return ([100, 700, 1200].map { picture[500 * 1280 + $0] }, scanout.isHoldingExposure)
    }

    func testClosingAWindowShowsNothingBetweenOldAndRepainted() throws {
        for usesMetalRenderer in [true, false] {
            try start(usesMetalRenderer: usesMetalRenderer)
            setBoundary(960)
            XCTAssertEqual(graphics.renderTrueColorPixels()[500 * 1280 + 700], 0xff37_0000, "the discoloration itself")
            XCTAssertEqual(frame(11).colors, [red, grey, grey], "uncovered, not painted")
            XCTAssertEqual(frame(11.8).colors, [red, grey, grey], "the owner is slow to repaint")
            // The owner clears its whole window, then draws.
            fill(0xe0e0e0, 0, 0, 960, 1024)
            XCTAssertEqual(frame(11.9).colors, [red, grey, grey], "cleared")
            fill(0x00ff00, 0, 0, 960, 1024)
            XCTAssertEqual(frame(12.05).colors, [red, grey, grey], "drawn, not settled")
            let settled = frame(12.3)
            XCTAssertEqual(settled.colors, [green, green, grey])
            XCTAssertFalse(settled.holds)
            fill(0xff0000, 0, 0, 100, 100)
            XCTAssertFalse(frame(12.4).holds, "small changes are live")
            // The owner clears and redraws once more, as Showcase does.
            fill(0xe0e0e0, 0, 0, 960, 1024)
            XCTAssertEqual(frame(13.5).colors, [green, green, grey])
            fill(0xff0000, 0, 0, 960, 1024)
            XCTAssertEqual(frame(13.6).colors, [green, green, grey])
            XCTAssertEqual(frame(13.85).colors, [blue, blue, grey])
            fill(0x00ff00, 0, 0, 960, 1024)
            XCTAssertEqual(frame(18).colors, [green, green, grey], "much later drawing is shown at once")
        }
    }

    func testOtherWindowsStayLiveDuringAHold() throws {
        try start()
        setBoundary(960)
        XCTAssertTrue(frame(11).holds)
        fill(0x00, 960, 0, 1280, 1024)
        XCTAssertEqual(frame(11.03).colors, [red, grey, 0xff00_0000])
    }

    func testConstantDrawingAndMissingRepaintsAreBounded() throws {
        try start()
        setBoundary(960)
        XCTAssertTrue(frame(11).holds)
        for step in 1...24 {
            fill(0x00ff00, 0, 0, 960, 1024)
            XCTAssertEqual(frame(11 + Double(step) / 10).colors, [red, grey, grey])
        }
        fill(0x00ff00, 0, 0, 960, 1024)
        XCTAssertEqual(frame(13.6).colors, [green, green, grey], "an animation starts to show")
        fill(0xff0000, 0, 0, 960, 1024)
        XCTAssertEqual(frame(13.7).colors, [blue, blue, grey], "and is live from then on")
        fill(0x00ff00, 0, 0, 960, 1024)
        XCTAssertEqual(frame(13.8).colors, [green, green, grey])
        setBoundary(1100); setBoundary(1280)
        XCTAssertEqual(frame(20).colors[2], grey)
        XCTAssertEqual(frame(23.9).colors[2], grey)
        let revealed = frame(24.1)
        XCTAssertEqual(revealed.colors[2], 0xff37_0000, "never painted")
        XCTAssertFalse(revealed.holds)
    }

    func testAFormatChangedBackEndsTheHold() throws {
        try start()
        setBoundary(960)
        XCTAssertTrue(frame(11).holds)
        setBoundary(640)
        XCTAssertFalse(frame(11.03).holds)
    }

    /// Clipping identifiers are painted before the window is; they must not
    /// count as its repaint.
    func testClippingIdentifierPaintingDoesNotEndTheHold() throws {
        try start()
        setBoundary(960)
        _ = frame(11)
        send(336, [0xf100]); fill(0, 0, 0, 960, 1024); send(336, [0])
        _ = frame(11.1)
        XCTAssertEqual(frame(12).colors, [red, grey, grey])
    }

    func testVideoOffIsShownAtOnce() throws {
        try start()
        setBoundary(960)
        XCTAssertTrue(frame(11).holds)
        write(0x6c058, 0)
        let dark = frame(11.03)
        XCTAssertEqual(dark.colors, [0xff00_0000, 0xff00_0000, 0xff00_0000])
        XCTAssertFalse(dark.holds)
    }

    func testPlainRenderingIsNotHeldBack() throws {
        try start()
        setBoundary(960)
        _ = frame(11)
        XCTAssertEqual(scanout.render(graphics), graphics.renderTrueColorPixels())
    }

    func testPresentationTiming() throws {
        try start()
        var times = [Double]()
        for step in 0..<20 {
            if step == 10 { setBoundary(960) }
            fill(0x00ff00, 0, 0, 640, 1024)
            let began = ProcessInfo.processInfo.systemUptime
            _ = frame(11 + Double(step) / 100)
            times.append((ProcessInfo.processInfo.systemUptime - began) * 1000)
        }
        print("XS24 presentation median ms: live \(times[0..<10].sorted()[5]), holding \(times[10...].sorted()[5])")
    }
}
