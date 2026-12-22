import XCTest
@testable import XIRI

/// The picture the GR2 model shows. Expectations follow the documented
/// formats (see ExpressGraphicsScanout.swift), not captures from a real board.
final class ExpressGraphicsScanoutTests: XCTestCase {
    private let broadcastWindow: UInt32 = 0x1f06_c1a0
    private let screenWidth = ExpressGraphics.screenWidth
    private let screenHeight = ExpressGraphics.screenHeight

    private func setColor(_ bus: PhysicalAddressSpace, index: Int, _ color: UInt32, window: UInt32? = nil) throws {
        let window = window ?? broadcastWindow
        try bus.writeByte(window + 0x14, UInt8(index >> 8))
        try bus.writeByte(window + 0x10, UInt8(index & 0xff))
        for shift in [16, 8, 0] { try bus.writeByte(window + 8, UInt8((color >> UInt32(shift)) & 0xff)) }
    }

    private func setDisplayMode(_ bus: PhysicalAddressSpace, displayIdentifier: UInt8, _ modeWord: UInt32) throws {
        try bus.writeByte(broadcastWindow + 0x14, 0)
        try bus.writeByte(broadcastWindow + 0x10, displayIdentifier * 4)
        try bus.writeWord(broadcastWindow + 4, modeWord)
    }

    private func setVideoControllerAddress(_ bus: PhysicalAddressSpace, _ address: UInt16) throws {
        try bus.writeByte(0x1f06_c054, UInt8(address >> 8))
        try bus.writeByte(0x1f06_c050, UInt8(address & 0xff))
    }

    private func sendCommand(_ bus: PhysicalAddressSpace, _ command: UInt32, _ arguments: [Int32]) throws {
        try bus.writeWord(0x1f04_0000 + command * 4, UInt32(bitPattern: arguments[0]))
        for argument in arguments.dropFirst() { try bus.writeWord(0x1f04_0000, UInt32(bitPattern: argument)) }
    }

    /// The state the boot PROM leaves: video running, identity ramps, read
    /// masks open, display ID 0 showing eight-bit colour index through page 16.
    private func makeTextConsoleBoard() throws -> (graphics: ExpressGraphics, bus: PhysicalAddressSpace) {
        let graphics = ExpressGraphics()
        let bus = PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20)
        bus.attachDevice(graphics, physicalStart: ExpressGraphics.physicalAddress,
                         length: ExpressGraphics.graphicsSlotLength, name: "GR2 scanout")
        bus.busFaultObserver = { XCTFail("unexpected bus fault at \(String($0.physicalAddress, radix: 16))") }
        try bus.writeByte(0x1f06_c004, 1)
        try bus.writeByte(0x1f06_c058, 0x0c)
        for channel: UInt32 in [0x1f06_c0a0, 0x1f06_c0c0, 0x1f06_c0e0] {
            try bus.writeByte(channel, 0)
            for level in 0...255 { try bus.writeByte(channel + 4, UInt8(level)) }
            try bus.writeByte(channel, 4)
            try bus.writeByte(channel + 8, 0xff)
        }
        try setDisplayMode(bus, displayIdentifier: 0, 0x8200_0000)
        try bus.writeWord(0x1f06_a078, 0)
        try sendCommand(bus, 401, [1])
        return (graphics, bus)
    }

    func testScreenIsBlackUntilVideoRunsAndTheReadMasksOpen() throws {
        let graphics = ExpressGraphics()
        let bus = PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20)
        bus.attachDevice(graphics, physicalStart: ExpressGraphics.physicalAddress,
                         length: ExpressGraphics.graphicsSlotLength, name: "GR2 scanout")
        XCTAssertEqual(graphics.screenPixelWidth, 1280)
        XCTAssertEqual(graphics.screenPixelHeight, 1024)
        let black = [UInt32](repeating: 0xff00_0000, count: screenWidth * screenHeight)
        XCTAssertEqual(graphics.renderTrueColorPixels(), black)
        // White for colour index 0, but the board is still in reset.
        try setDisplayMode(bus, displayIdentifier: 0, 0x8200_0000)
        try setColor(bus, index: 0x1000, 0xffffff)
        for channel: UInt32 in [0x1f06_c0a0, 0x1f06_c0c0, 0x1f06_c0e0] {
            try bus.writeByte(channel, 0)
            for level in 0...255 { try bus.writeByte(channel + 4, UInt8(level)) }
        }
        try bus.writeByte(0x1f06_c058, 0x0c)
        XCTAssertEqual(graphics.renderTrueColorPixels(), black)
        // Out of reset, video enabled, read masks still zero: the ramps' entry 0.
        try bus.writeByte(0x1f06_c004, 1)
        XCTAssertEqual(graphics.renderTrueColorPixels(), black)
        for channel: UInt32 in [0x1f06_c0a0, 0x1f06_c0c0, 0x1f06_c0e0] {
            try bus.writeByte(channel, 4)
            try bus.writeByte(channel + 8, 0xff)
        }
        XCTAssertEqual(graphics.renderTrueColorPixels(), [UInt32](repeating: 0xffff_ffff, count: screenWidth * screenHeight))
        // The video controller's enable bit.
        try bus.writeByte(0x1f06_c058, 0x08)
        XCTAssertEqual(graphics.renderTrueColorPixels(), black)
    }

    func testTextConsolePixelsGoThroughColorTablePageSixteenWithRowZeroAtTheBottom() throws {
        let (graphics, bus) = try makeTextConsoleBoard()
        try setColor(bus, index: 0x1000, 0x102030)
        try setColor(bus, index: 0x1005, 0xaabbcc)
        try setColor(bus, index: 0x0005, 0xffffff)
        try sendCommand(bus, 402, [5])
        // Lower left corner at (10, 0), three wide and two high.
        try sendCommand(bus, 405, [10, 0, 12, 1])
        let pixels = graphics.renderTrueColorPixels()
        for screenRow in (screenHeight - 4)..<screenHeight {
            for x in 8...14 {
                let inside = (10...12).contains(x) && screenRow >= screenHeight - 2
                XCTAssertEqual(pixels[screenRow * screenWidth + x], inside ? 0xffaa_bbcc : 0xff10_2030, "(\(x), \(screenRow))")
            }
        }
        XCTAssertEqual(pixels[0], 0xff10_2030)
        XCTAssertEqual(pixels.filter { $0 == 0xffaa_bbcc }.count, 6)
    }

    func testEachOfTheFiveColorMappersColoursItsOwnPixelColumns() throws {
        let (graphics, bus) = try makeTextConsoleBoard()
        for mapper in 0..<5 {
            try setColor(bus, index: 0x1000, UInt32(mapper + 1) * 0x101010, window: 0x1f06_c100 + UInt32(mapper) * 0x20)
        }
        let pixels = graphics.renderTrueColorPixels()
        for x in [0, 1, 2, 3, 4, 5, 6, 1274, 1275, 1279] {
            XCTAssertEqual(pixels[500 * screenWidth + x], 0xff00_0000 | UInt32(x % 5 + 1) * 0x101010, "column \(x)")
        }
    }

    func testColorChannelReadMasksAndRampsApplyLast() throws {
        let (graphics, bus) = try makeTextConsoleBoard()
        try setColor(bus, index: 0x1000, 0x12f456)
        // Green ramp inverted, blue read mask keeps the high nibble only.
        try bus.writeByte(0x1f06_c0c0, 0)
        for level in 0...255 { try bus.writeByte(0x1f06_c0c4, UInt8(255 - level)) }
        try bus.writeByte(0x1f06_c0e0, 4)
        try bus.writeByte(0x1f06_c0e8, 0xf0)
        XCTAssertEqual(graphics.renderTrueColorPixels()[0], 0xff12_0b50)
        try bus.writeByte(0x1f06_c0a0, 4)
        try bus.writeByte(0x1f06_c0a8, 0x00)
        XCTAssertEqual(graphics.renderTrueColorPixels()[screenWidth * screenHeight - 1], 0xff00_0b50)
    }

    func testDisplayIdentifierRunsSwitchTheModeWordAlongALine() throws {
        let (graphics, bus) = try makeTextConsoleBoard()
        try sendCommand(bus, 402, [5])
        try sendCommand(bus, 405, [0, 0, 1279, 1023])
        try setDisplayMode(bus, displayIdentifier: 3, 0x8a00_0000) // Eight-bit colour index, page 17.
        try setDisplayMode(bus, displayIdentifier: 9, 0x0701_0000) // Full-depth red, green, blue.
        try setColor(bus, index: 0x1005, 0x111111)
        try setColor(bus, index: 0x1105, 0x00ff00)
        XCTAssertEqual(Set(graphics.renderTrueColorPixels()), [0xff11_1111])
        // Rows 0...9 of the screen use a line table with three runs; every
        // other row one run of display ID 3.
        try setVideoControllerAddress(bus, 0x7ff0)
        for word: UInt16 in [3, 0 << 5 | 3, 326 << 5 | 9, 940 << 5 | 3, 1, 3] { try bus.writeHalfword(0x1f06_c048, word) }
        try setVideoControllerAddress(bus, 0x0b00)
        for screenRow in 0..<screenHeight { try bus.writeHalfword(0x1f06_c048, screenRow < 10 ? 0x7ff0 : 0x7ff8) }
        try setVideoControllerAddress(bus, 0x40)
        try bus.writeHalfword(0x1f06_c040, 0x0b00)
        try bus.writeHalfword(0x1f06_c040, 0x0b00 + 2 * 1024)
        let pixels = graphics.renderTrueColorPixels()
        for (x, expected): (Int, UInt32) in [(0, 0xff00_ff00), (325, 0xff00_ff00), (326, 0xff05_0000), (939, 0xff05_0000),
                                             (940, 0xff00_ff00), (1279, 0xff00_ff00)] {
            XCTAssertEqual(pixels[x], expected, "row 0 column \(x)")
            XCTAssertEqual(pixels[9 * screenWidth + x], expected, "row 9 column \(x)")
            XCTAssertEqual(pixels[10 * screenWidth + x], 0xff00_ff00, "row 10 column \(x)")
        }
        XCTAssertEqual(pixels.filter { $0 == 0xff05_0000 }.count, 10 * (940 - 326))
    }

    func testModeWordsSelectDepthBufferAndColourPath() {
        var colorLookupTable = [UInt32](repeating: 0, count: 0x2000)
        func color(_ modeWord: UInt32, _ pixelWord: UInt32) -> UInt32 {
            ExpressGraphicsDisplayMode(modeWord: modeWord)
                .color(ofPixelWord: pixelWord, colorLookupTable: colorLookupTable, blackoutColor: 0x123456)
        }
        for index in 0..<0x2000 { colorLookupTable[index] = UInt32(index) }
        let pixelWord: UInt32 = 0x0056_3412
        // Colour index: four, eight and twelve bits, first and second buffer.
        XCTAssertEqual(color(0xa000_0000, pixelWord), 20 * 256 + 0x2)
        XCTAssertEqual(color(0xa100_0000, pixelWord), 20 * 256 + 0x1)
        XCTAssertEqual(color(0x8200_0000, pixelWord), 16 * 256 + 0x12)
        XCTAssertEqual(color(0x8b00_0000, pixelWord), 17 * 256 + 0x34)
        XCTAssertEqual(color(0x0400_0000, pixelWord), 0x412)
        XCTAssertEqual(color(0x0500_0000, pixelWord), 0x563)
        XCTAssertEqual(color(0x8202_0000, pixelWord), 16 * 256 + 0x12)
        // Blackout.
        XCTAssertEqual(color(0x8203_0000, pixelWord), 0x123456)
        // Red, green and blue directly: 8-8-8 with red in the low byte.
        XCTAssertEqual(color(0x0701_0000, 0x0011_2233), 0x332211)
        // 4-4-4, red lowest; the second buffer is bits 23...12.
        XCTAssertEqual(color(0x0401_0000, 0x000f_000f), 0xff0000)
        XCTAssertEqual(color(0x0501_0000, 0x000f_000f), 0x00ff00)
        XCTAssertEqual(color(0x0401_0000, 0x0000_0a5c), 0xcc55aa)
        // 3-3-2: red bits 7...5, blue 4...3, green 2...0; second buffer bits 15...8.
        XCTAssertEqual(color(0x0201_0000, 0xe0), 0xff0000)
        XCTAssertEqual(color(0x0201_0000, 0x07), 0x00ff00)
        XCTAssertEqual(color(0x0201_0000, 0x18), 0x0000ff)
        XCTAssertEqual(color(0x0201_0000, 0x80), 0x920000)
        XCTAssertEqual(color(0x0201_0000, 0x10), 0x0000aa)
        XCTAssertEqual(color(0x0301_0000, 0xe000), 0xff0000)
        // 1-2-1: red bit 3, green bits 2...1, blue bit 0.
        XCTAssertEqual(color(0x0001_0000, 0x8), 0xff0000)
        XCTAssertEqual(color(0x0001_0000, 0x6), 0x00ff00)
        XCTAssertEqual(color(0x0001_0000, 0x2), 0x005500)
        XCTAssertEqual(color(0x0001_0000, 0x1), 0x0000ff)
        XCTAssertEqual(color(0x0101_0000, 0x10), 0x0000ff)
        // Auxiliary planes: only enabled overlay planes show, from the
        // auxiliary page; a popup mode shows the two popup planes instead.
        XCTAssertEqual(color(0x8200_0800, 0x0f00_0012), 16 * 256 + 0x12)
        XCTAssertEqual(color(0x82f0_0800, 0x0500_0012), 0x1c00 + 4 * 16 + 5)
        XCTAssertEqual(color(0x8230_0800, 0x0c00_0012), 16 * 256 + 0x12)
        XCTAssertEqual(color(0x8230_0800, 0x0e00_0012), 0x1c00 + 4 * 16 + 2)
        XCTAssertEqual(color(0x82f0_0823, 0x0d00_0012), 0x1c00 + 3 * 16 + 3)
        XCTAssertEqual(color(0x82f0_0823, 0x0100_0012), 0x1c00 + 4 * 16 + 1)
    }

    func testCursorGlyphShowsOverThePictureWhileEnabled() throws {
        let (graphics, bus) = try makeTextConsoleBoard()
        try setColor(bus, index: 0x1000, 0x000040)
        for (value, color): (Int, UInt32) in [(1, 0xff0000), (2, 0xffffff), (3, 0x00ff00)] {
            try setColor(bus, index: 0x1c00 + value, color)
        }
        // Glyph at 0x0a00: plane 0 has the leftmost and rightmost pixel of row
        // 0 and the leftmost of row 31; plane 1 the two leftmost of row 0.
        try setVideoControllerAddress(bus, 0x0a00)
        var glyphWords = [UInt16](repeating: 0, count: 128)
        glyphWords[0] = 0x8000; glyphWords[1] = 0x0001; glyphWords[62] = 0x8000; glyphWords[64] = 0xc000
        for word in glyphWords { try bus.writeHalfword(0x1f06_c048, word) }
        // Timing table at 0x900, glyph pointer, position: left 100, top 200.
        try setVideoControllerAddress(bus, 0x00)
        try bus.writeHalfword(0x1f06_c040, 0x0900)
        try setVideoControllerAddress(bus, 0x20)
        for word: UInt16 in [0x0a00, 100, 200 + 35] { try bus.writeHalfword(0x1f06_c040, word) }
        let background: UInt32 = 0xff00_0040
        XCTAssertEqual(Set(graphics.renderTrueColorPixels()), [background])
        try bus.writeByte(0x1f06_c058, 0x3c)
        var pixels = graphics.renderTrueColorPixels()
        XCTAssertEqual(pixels[200 * screenWidth + 100], 0xff00_ff00)
        XCTAssertEqual(pixels[200 * screenWidth + 101], 0xffff_ffff)
        XCTAssertEqual(pixels[200 * screenWidth + 102], background)
        XCTAssertEqual(pixels[200 * screenWidth + 131], 0xffff_0000)
        XCTAssertEqual(pixels[231 * screenWidth + 100], 0xffff_0000)
        XCTAssertEqual(pixels.filter { $0 != background }.count, 4)
        // The standard timing table at 0x800 moves the register origin 250 left.
        try setVideoControllerAddress(bus, 0x00)
        try bus.writeHalfword(0x1f06_c040, 0x0800)
        try setVideoControllerAddress(bus, 0x22)
        try bus.writeHalfword(0x1f06_c040, 250)
        try bus.writeHalfword(0x1f06_c040, 35)
        pixels = graphics.renderTrueColorPixels()
        XCTAssertEqual(pixels[0], 0xff00_ff00)
        XCTAssertEqual(pixels[31 * screenWidth], 0xffff_0000)
        // Partly off the left and top edges: only the lower right pixel remains.
        try setVideoControllerAddress(bus, 0x22)
        try bus.writeHalfword(0x1f06_c040, 250 - 31)
        try bus.writeHalfword(0x1f06_c040, 35)
        pixels = graphics.renderTrueColorPixels()
        XCTAssertEqual(pixels[0], 0xffff_0000)
        XCTAssertEqual(pixels.filter { $0 != background }.count, 1)
        // Cursor function or cursor display off.
        for systemControl: UInt8 in [0x1c, 0x2c] {
            try bus.writeByte(0x1f06_c058, systemControl)
            XCTAssertEqual(Set(graphics.renderTrueColorPixels()), [background])
        }
    }

    func testGenerationAdvancesWithThePictureOnly() throws {
        let (graphics, bus) = try makeTextConsoleBoard()
        var generation = graphics.frameBufferGeneration
        func expectChange(_ changes: Bool, _ label: String, _ action: () throws -> Void) rethrows {
            try action()
            let newGeneration = graphics.frameBufferGeneration
            XCTAssertEqual(newGeneration != generation, changes, label)
            generation = newGeneration
        }
        try expectChange(true, "fill") { try sendCommand(bus, 405, [0, 0, 5, 5]) }
        try expectChange(true, "colour table") { try setColor(bus, index: 0x1000, 0x010203) }
        try expectChange(true, "read mask") { try bus.writeByte(0x1f06_c0a8, 0x7f) }
        try expectChange(true, "video controller") { try bus.writeByte(0x1f06_c058, 0x3c) }
        try expectChange(false, "shared memory") { try bus.writeWord(0x1f00_0000, 1) }
        try expectChange(false, "microcode memory") { try bus.writeWord(0x1f06_0000, 1) }
        try expectChange(false, "command engine register") { try bus.writeWord(0x1f06_a044, 1) }
        try expectChange(false, "reads") {
            _ = try bus.readByte(0x1f06_c058)
            _ = try bus.readByte(0x1f06_c000)
        }
        try expectChange(false, "rendering") { _ = graphics.renderTrueColorPixels() }
        bus.busFaultObserver = nil
        try expectChange(false, "rejected write") { try bus.writeWord(0x1f04_0008, 1) }
    }

    func testRenderingWhileTheGuestDrawsSeesWholeFills() throws {
        let (graphics, bus) = try makeTextConsoleBoard()
        try setColor(bus, index: 0x1001, 0xff0000)
        try setColor(bus, index: 0x1002, 0x0000ff)
        try sendCommand(bus, 402, [1])
        try sendCommand(bus, 405, [0, 0, 1279, 1023])
        let stopLock = NSLock()
        var stopped = false
        var mixedFrames = 0, renderedFrames = 0
        let reader = Thread {
            while true {
                stopLock.lock(); let finished = stopped; stopLock.unlock()
                if finished { break }
                let colors = Set(graphics.renderTrueColorPixels())
                stopLock.lock()
                renderedFrames += 1
                if colors != [0xffff_0000] && colors != [0xff00_00ff] { mixedFrames += 1 }
                stopLock.unlock()
            }
        }
        let readerFinished = expectation(description: "reader finished")
        let waiter = Thread { while !reader.isFinished { usleep(1000) }; readerFinished.fulfill() }
        reader.start(); waiter.start()
        // Fills are fast; go on until frames were rendered meanwhile.
        let deadline = Date().addingTimeInterval(30)
        var round = 0, framesWhileDrawing = 0
        while round < 24 || round % 2 != 0 || (framesWhileDrawing < 3 && Date() < deadline) {
            try sendCommand(bus, 402, [Int32(round % 2 + 1)])
            try sendCommand(bus, 405, [0, 0, 1279, 1023])
            round += 1
            stopLock.lock(); framesWhileDrawing = renderedFrames; stopLock.unlock()
        }
        stopLock.lock(); stopped = true; stopLock.unlock()
        wait(for: [readerFinished], timeout: 30)
        XCTAssertEqual(mixedFrames, 0)
        XCTAssertGreaterThanOrEqual(framesWhileDrawing, 3)
        XCTAssertEqual(Set(graphics.renderTrueColorPixels()), [0xff00_00ff])
    }

    func testMachineShowsTheBoardThatIsFitted() throws {
        var configuration = IndigoMachine.Configuration()
        XCTAssertTrue(try IndigoMachine(configuration: configuration).screenImageSource is LightEntryGraphics)
        XCTAssertEqual(try IndigoMachine(configuration: configuration).screenImageSource.screenPixelWidth, 1024)
        configuration.usesExperimentalXS24 = true
        let machine = try IndigoMachine(configuration: configuration)
        XCTAssertTrue(machine.screenImageSource === machine.expressGraphics)
        XCTAssertEqual(machine.screenImageSource.screenPixelWidth, 1280)
        XCTAssertEqual(machine.screenImageSource.screenPixelHeight, 1024)
    }
}
