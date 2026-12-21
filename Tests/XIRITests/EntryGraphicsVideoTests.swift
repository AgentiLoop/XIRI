import XCTest
@testable import XIRI

/// Video timing and identification as the IRIX kernel's LG1 driver (lg1.a)
/// uses them: the vertical retrace interrupt, the revision registers and the
/// VC1 display-ID tables.
final class EntryGraphicsVideoTests: XCTestCase {
    func configure(_ graphics: LightEntryGraphics, _ register: UInt32, _ value: UInt32, go: Bool = true) {
        _ = graphics.writeRegister(offset: 0x003f_4790 + (go ? 0x800 : 0) + register, byteCount: 4, value: UInt64(value))
    }

    func fetch(_ graphics: LightEntryGraphics, _ register: UInt32) -> UInt32 {
        _ = graphics.readRegister(offset: 0x003f_4f90 + register, byteCount: 4)
        return UInt32(graphics.readRegister(offset: 0x003f_4790 + register, byteCount: 4) ?? 0)
    }

    /// Loads bytes into a VC1 element the way vc1LoadSRAM does.
    func load(_ graphics: LightEntryGraphics, element: UInt32, address: Int, _ bytes: [UInt8]) {
        configure(graphics, 0x5c, 5); configure(graphics, 0x60, UInt32(address >> 8))
        configure(graphics, 0x5c, 4); configure(graphics, 0x60, UInt32(address & 0xff))
        configure(graphics, 0x5c, element)
        for byte in bytes { configure(graphics, 0x60, UInt32(byte)) }
    }

    // MARK: Vertical retrace

    /// lg1_init sets bit 3 of INT2 register 0x1f to arm the retrace latch;
    /// lightRetrace pulses it low and high again to acknowledge.
    func testRetraceLatchIsArmedAndAcknowledgedThroughRegisterOneF() {
        let controller = InterruptControllerAndIntervalTimer()
        var lines = [Int: Bool]()
        controller.processorInterruptLineSetter = { lines[$0] = $1 }
        controller.signalVerticalRetrace()
        XCTAssertEqual(controller.localOneStatus, 0, "not armed")
        _ = controller.writeRegister(offset: 0x1f, byteCount: 1, value: 0x08)
        controller.signalVerticalRetrace()
        XCTAssertEqual(controller.readRegister(offset: 0x0b, byteCount: 1), 0x80)
        XCTAssertEqual(lines[1], false, "masked")
        _ = controller.writeRegister(offset: 0x0f, byteCount: 1, value: 0xa0)
        XCTAssertEqual(lines[1], true)
        _ = controller.writeRegister(offset: 0x1f, byteCount: 1, value: 0x00)
        XCTAssertEqual(controller.localOneStatus, 0)
        XCTAssertEqual(lines[1], false)
        _ = controller.writeRegister(offset: 0x1f, byteCount: 1, value: 0x08)
        XCTAssertEqual(controller.localOneStatus, 0, "re-arming does not raise it")
        controller.signalVerticalRetrace()
        XCTAssertEqual(lines[1], true)
    }

    /// initVC1 holds system control at 3 (interrupt and timing generator
    /// off, both active low) while it loads the tables, then writes 0xfc.
    func testRetraceRunsSixtyTimesASecondWhileTheTimingGeneratorIsOn() {
        let graphics = LightEntryGraphics()
        var retraces = 0
        graphics.verticalRetraceHandler = { retraces += 1 }
        let second = 1_000_000 * EmulatedTimeBase.processorInstructionsPerMicrosecond
        configure(graphics, 0x5c, 6); configure(graphics, 0x60, 3)
        for slice in stride(from: UInt64(0), through: second, by: 1000) { graphics.advanceEmulatedTime(toInstructionCount: slice) }
        XCTAssertEqual(retraces, 0)
        configure(graphics, 0x60, 0xfc)
        for slice in stride(from: second, through: 2 * second, by: 1000) { graphics.advanceEmulatedTime(toInstructionCount: slice) }
        XCTAssertEqual(retraces, 60)
        XCTAssertEqual(graphics.verticalRetraceCount, 60)
        // A long pause does not produce a burst of late retraces.
        graphics.advanceEmulatedTime(toInstructionCount: 10 * second)
        XCTAssertEqual(retraces, 61)
    }

    func testMachineRoutesRetraceToLocalOneBitSeven() throws {
        let machine = try IndigoMachine(configuration: IndigoMachine.Configuration())
        _ = machine.interruptController.writeRegister(offset: 0x1f, byteCount: 1, value: 0x08)
        configure(machine.entryGraphics, 0x5c, 6); configure(machine.entryGraphics, 0x60, 0xfc)
        machine.entryGraphics.advanceEmulatedTime(toInstructionCount: 2_000_000)
        XCTAssertEqual(machine.interruptController.localOneStatus & 0x80, 0x80)
    }

    // MARK: Identification

    /// lightInitInfo: board revision in bits 0-2 of the revision port,
    /// "video option installed" when bit 6 is clear; VC1 revision is test
    /// register 5 minus one.
    func testRevisionRegisters() {
        let graphics = LightEntryGraphics()
        configure(graphics, 0x5c, 4, go: false)
        let board = fetch(graphics, 0x54)
        XCTAssertEqual(board & 7, 1)
        XCTAssertEqual(board & 0x40, 0x40, "no video option board")
        // The configuration mode register reports an idle chip, empty FIFOs
        // and no extended revision, so the kernel falls back to its probe.
        configure(graphics, 0x68, 0x807f_e000, go: false)
        XCTAssertEqual(graphics.readRegister(offset: 0x003f_47f8, byteCount: 4), 0x807f_e000)
        XCTAssertEqual((graphics.readRegister(offset: 0x003f_47f8, byteCount: 4) ?? 0) & 0x1f00_1ff1, 0)
        func chipRevision() -> UInt32 {
            configure(graphics, 0x5c, 5); configure(graphics, 0x60, 0)
            configure(graphics, 0x5c, 4); configure(graphics, 0x60, 5)
            configure(graphics, 0x5c, 3, go: false)
            return fetch(graphics, 0x60)
        }
        XCTAssertEqual((chipRevision() & 7) - 1, 1)
        load(graphics, element: 3, address: 5, [0])
        XCTAssertEqual(chipRevision(), 2, "the revision is read-only")
    }

    // MARK: Reading tables back

    /// The kernel's display reader (light_read_displaymodes, _auxmapindex,
    /// _bt_colormaps, used by scrsave) sets the address, issues one go-window
    /// read to prime and then takes every further go-window read as the next
    /// byte: a read returns the latch before fetching into it.
    func testGoWindowReadsRunOneByteBehind() {
        let graphics = LightEntryGraphics()
        func goRead(_ register: UInt32) -> UInt32 {
            UInt32(graphics.readRegister(offset: 0x003f_4f90 + register, byteCount: 4) ?? 0)
        }
        load(graphics, element: 1, address: 0, [0x03, 0x04, 0x03, 0x08, 0x03, 0x4d])
        load(graphics, element: 0, address: 0x62, [0x31])
        // light_read_displaymodes
        configure(graphics, 0x5c, 5); configure(graphics, 0x60, 0)
        configure(graphics, 0x5c, 4); configure(graphics, 0x60, 0)
        configure(graphics, 0x5c, 1, go: false)
        _ = goRead(0x60)
        var modes = [UInt32]()
        for _ in 0..<3 { let high = goRead(0x60), low = goRead(0x60); modes.append(high << 8 | low) }
        XCTAssertEqual(modes, [0x0304, 0x0308, 0x034d])
        // light_read_auxmapindex asks for address 0x62 with the mode function.
        configure(graphics, 0x5c, 5); configure(graphics, 0x60, 0)
        configure(graphics, 0x5c, 4); configure(graphics, 0x60, 0x62)
        configure(graphics, 0x5c, 1, go: false)
        _ = goRead(0x60)
        XCTAssertEqual(goRead(0x60), 0x31)
        // light_read_bt_colormaps: bank 1 through control register 0x82, read address 0.
        graphics.palette[0x100] = 0x112233
        graphics.palette[0x101] = 0x445566
        configure(graphics, 0x5c, 0, go: false); configure(graphics, 0x58, 0x82)
        configure(graphics, 0x5c, 6, go: false); configure(graphics, 0x58, 0x1f)
        configure(graphics, 0x5c, 3, go: false); configure(graphics, 0x58, 0)
        configure(graphics, 0x5c, 1, go: false)
        _ = goRead(0x58)
        XCTAssertEqual((0..<6).map { _ in goRead(0x58) }, [0x11, 0x22, 0x33, 0x44, 0x55, 0x66])
    }

    // MARK: Display-ID tables

    /// The X server gives every line table five run slots and leaves the
    /// unused ones zero; they must not switch the line back to mode 0.
    func testUnusedLineTableSlotsDoNotChangeTheMode() {
        let graphics = LightEntryGraphics()
        graphics.palette[0x100 + 9] = 0x111111
        graphics.palette[0x200 + 9] = 0x222222
        graphics.palette[9] = 0x999999
        _ = graphics.writeRegister(offset: 0x003f_0038, byteCount: 4, value: 9)
        _ = graphics.writeRegister(offset: 0x003f_0084, byteCount: 4, value: 1023)
        _ = graphics.writeRegister(offset: 0x003f_0088, byteCount: 4, value: 767)
        _ = graphics.writeRegister(offset: 0x003f_0800, byteCount: 4, value: 0x3000_0329)
        // Modes 4 and 5 select colour map banks 1 and 2 (the X server's values).
        load(graphics, element: 1, address: 8, [0x03, 0x04, 0x03, 0x08])
        // Frame table at 0x900: every line uses the table at 0x2000, line 1 the one at 0x2010.
        var frameTable = [UInt8]()
        for line in 0..<768 { frameTable += line == 1 ? [0x20, 0x10] : [0x20, 0x00] }
        load(graphics, element: 2, address: 0x900, frameTable)
        load(graphics, element: 2, address: 0x2000, [0, 5, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0])
        let secondRun = UInt16(198 << 5 | 5), thirdRun = UInt16(812 << 5 | 4)
        load(graphics, element: 2, address: 0x2010, [0, 3, 0, 4, UInt8(secondRun >> 8), UInt8(secondRun & 0xff), UInt8(thirdRun >> 8), UInt8(thirdRun & 0xff)])
        load(graphics, element: 0, address: 0x40, [0x09, 0x00, 0x0f, 0x00])
        let pixels = graphics.renderTrueColorPixels()
        XCTAssertEqual(pixels[0], 0xff11_1111)
        XCTAssertEqual(pixels[1023], 0xff11_1111)
        XCTAssertEqual(pixels[1024 + 197], 0xff11_1111)
        XCTAssertEqual(pixels[1024 + 198], 0xff22_2222)
        XCTAssertEqual(pixels[1024 + 811], 0xff22_2222)
        XCTAssertEqual(pixels[1024 + 812], 0xff11_1111)
        XCTAssertEqual(pixels[2 * 1024 + 500], 0xff11_1111)
    }
}
