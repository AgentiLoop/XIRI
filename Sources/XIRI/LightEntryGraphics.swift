// LightEntryGraphics.swift
// The Indigo's Entry graphics board (LG1, "Light"): a REX raster engine
// drawing into an 8-bit, 1024 x 768 colour-index frame buffer, with a VC1
// video timing chip. Mapped at physical 0x1f3f0000.
//
// Register layout from NetBSD sgimips lightreg.h (BSD licensed facts):
//   page 0 (drawing) at +0x0000 (set) and +0x0800 (set and go)
//     0x00 command  0x0c x start  0x1c y start  0x34 xy move
//     0x38 colour (red/index)  0x5c background colour  0x60 z pattern
//     0x84 x end  0x88 y end
//   page 1 (configuration) at +0x4790 (set) and +0x4f90 (set and go)
//     0x54 clock/revision  0x58 colour map (DAC) port  0x5c function select
//     0x60 VC1 address/data  0x68 configuration mode (bit 0 busy)
//     0x6c xy offset (the PROM programs 0x08000800)
// Each configuration register is a latch. A write to the set window only
// loads the latch; a write to the go window also transfers it to the device
// chosen by the function select, and a read of the go window fetches from
// that device into the latch, which the set window then returns.
//
// Behaviour checked by the IP20 boot PROM's REX/VC1 power-on test (read back
// from the PROM's own test table, not from any other emulator):
//   - register masks: function select 3 bits, DAC/clock/VC1 ports 8 bits,
//     xy offset 0x0fff0fff, aux 0x3ff, x/y start, x/y end 12 bits, colour 8 bits;
//   - fixed-point mirrors: x start -> 0x14 and y start -> 0x24 (<< 15),
//     x end -> 0x18 and y end -> 0x28 (<< 11), colour -> 0x3c (<< 11);
//   - VC1: function 5/4 load the address high/low byte, function 0..3 and 7
//     move data bytes at that address (auto-increment), function 6 is the
//     system control register. VC1 register widths: 0x22 and 0x28 11 bits,
//     0x24 12 bits, 0x26/0x27/0x44/0x60-0x62 8 bits, 0x45 3 bits.
//   - DAC: function 0 sets the write address, 1 moves palette R,G,B bytes,
//     2 is the pixel mask, 3 sets the read address.
// Command bits: draw 0x1, block 0x8, 32-bit length 0x10, quad mode 0x20,
// continue 0x80, stop on x 0x100, stop on y 0x200, z pattern enable 0x400,
// logic source (copy) 0x80000, z opaque 0x800000.
// Only the operations used by text consoles are modelled: block fills,
// screen-to-screen copies and pattern (glyph) expansion.

import Foundation

public final class LightEntryGraphics: MemoryMappedDevice {
    public static let physicalAddress: UInt32 = 0x1f3f_0000
    /// The board occupies the whole graphics slot: the GIO bus does not time
    /// out anywhere in 0x1f000000-0x1f3fffff, which the boot PROM relies on
    /// when it looks for the GR2 board's HQ2 magic number at 0x1f06a07c.
    /// Only the first REX window at 0x1f3f0000 holds registers.
    public static let graphicsSlotAddress: UInt32 = 0x1f00_0000
    public static let graphicsSlotLength: UInt32 = 0x0040_0000
    static let registerWindowOffsetInSlot: UInt32 = 0x003f_0000
    public static let screenWidth = 1024
    public static let screenHeight = 768


    /// Independent two-bit overlay plane used by IRIX menus and window outlines.
    var overlayBuffer = [UInt8](repeating: 0, count: 1024 * 768)

    /// Snapshot of colour indices, one byte per pixel, row-major.
    public var frameBuffer: [UInt8] {
        frameBufferLock.lock(); defer { frameBufferLock.unlock() }
        return frameBufferStorage
    }
    // Internal drawing and scanout access this storage while holding frameBufferLock.
    private var frameBufferStorage = [UInt8](repeating: 0, count: 1024 * 768)
    /// Four 256-entry Bt479 palette banks as 0x00RRGGBB.
    public var palette: [UInt32] {
        get {
            frameBufferLock.lock(); defer { frameBufferLock.unlock() }
            return paletteStorage
        }
        set {
            frameBufferLock.lock(); defer { frameBufferLock.unlock() }
            paletteStorage = newValue
            generation &+= 1
        }
        _modify {
            frameBufferLock.lock()
            defer { generation &+= 1; frameBufferLock.unlock() }
            yield &paletteStorage
        }
    }
    // Internal accesses hold frameBufferLock, except during initialization.
    private var paletteStorage = [UInt32](repeating: 0, count: 1024)
    public var frameBufferGeneration: UInt64 {
        frameBufferLock.lock(); defer { frameBufferLock.unlock() }
        return generation
    }
    // Written only while frameBufferLock is held.
    private var generation: UInt64 = 0
    let frameBufferLock = NSLock()

    var commandRegister: UInt32 = 0
    // Integer and fixed-point aliases share storage; widths checked against
    // BSD-3-Clause MAME src/mame/sgi/light.h.
    var xStartFixedPoint: UInt32 = 0, yStartFixedPoint: UInt32 = 0
    var foregroundFixedPoint: UInt32 = 0
    var xStart: Int {
        get { Int(xStartFixedPoint >> 15) }
        set { xStartFixedPoint = UInt32(newValue & 0xfff) << 15 }
    }
    var yStart: Int {
        get { Int(yStartFixedPoint >> 15) }
        set { yStartFixedPoint = UInt32(newValue & 0xfff) << 15 }
    }
    var xEnd: Int = 0, yEnd: Int = 0
    var foregroundColorIndex: UInt8 {
        get { UInt8(truncatingIfNeeded: foregroundFixedPoint >> 11) }
        set { foregroundFixedPoint = UInt32(newValue) << 11 }
    }
    var backgroundColorIndex: UInt8 = 0
    var patternRowY: Int = 0
    /// Next column of the current pattern row. Rows wider than one word
    /// consume multiple writes. With the block bit set, reaching x end
    /// advances to x start on the next row.
    var patternColumnX: Int = 0
    var functionSelect: UInt32 = 0
    /// Last value written to every drawing and configuration register; reads
    /// of registers without modelled behaviour return it.
    var drawingRegisterValues = [UInt32](repeating: 0, count: 0x800 / 4)
    var configurationRegisterValues = [UInt32](repeating: 0, count: 0x80 / 4)
    var videoControllerSystemControl: UInt8 = 0x04
    var videoControllerAddress: Int = 0
    /// VC1 elements 0-3 and 7, byte addressed (0 = registers, 2 = timing SRAM).
    var videoControllerElements = [[UInt8]](repeating: [UInt8](repeating: 0, count: 0x10000), count: 8)
    var colorMapWriteAddress = 0, colorMapReadAddress = 0
    var colorMapWriteComponent = 0, colorMapReadComponent = 0
    var colorMapPendingComponents = [UInt8](repeating: 0, count: 3)
    var colorMapPixelMask: UInt8 = 0xff
    var colorMapControlRegisters = [UInt8](repeating: 0, count: 256)
    var overlayPalette = [UInt32](repeating: 0, count: 16)
    static let revisionLG1: UInt32 = 1

    public init() {
        // The classic SGI colour map's first eight entries, then a grey ramp.
        let basicColors: [UInt32] = [0x000000, 0xff0000, 0x00ff00, 0xffff00, 0x0000ff, 0xff00ff, 0x00ffff, 0xffffff]
        configurationRegisterValues[0x6c >> 2] = 0x0800_0800
        // Bt479 command registers are unspecified at power-on; retain eight-bit boot colors.
        colorMapControlRegisters[0x83] = 0x02
        for index in 0..<256 {
            if index < 8 { paletteStorage[index] = basicColors[index] }
            else { let level = UInt32(index); paletteStorage[index] = level << 16 | level << 8 | level }
        }
    }

    /// Copies the frame buffer and hardware cursor out as 32-bit 0xFFRRGGBB pixels.
    public func renderTrueColorPixels() -> [UInt32] {
        frameBufferLock.lock(); defer { frameBufferLock.unlock() }
        let registers = videoControllerElements[0]
        let ram = videoControllerElements[2]
        let modes = videoControllerElements[1]
        func ramWord(_ address: Int) -> Int {
            Int(ram[address & 0x7fff]) << 8 | Int(ram[(address + 1) & 0x7fff])
        }
        let displayTable = Int(registers[0x40]) << 8 | Int(registers[0x41])
        let displayTableEnd = Int(registers[0x42]) << 8 | Int(registers[0x43])
        var pixels = [UInt32](repeating: 0xff00_0000, count: frameBufferStorage.count)
        // NetBSD sgimips/gio/lightreg.h: VC1 system-control bit 2 enables video.
        guard videoControllerSystemControl & 0x04 != 0 else { return pixels }
        for y in 0..<Self.screenHeight {
            let line = displayTable + y * 2
            let lineTable = ramWord(line)
            let count = line < displayTableEnd ? min(ramWord(lineTable), Self.screenWidth) : 0
            var entry = 0
            var mode = 0
            for x in 0..<Self.screenWidth {
                while entry < count {
                    let run = ramWord(lineTable + 2 + entry * 2)
                    guard run >> 5 <= x else { break }
                    let modeAddress = (run & 31) * 2
                    mode = Int(modes[modeAddress]) << 8 | Int(modes[modeAddress + 1])
                    entry += 1
                }
                // VC1 indexed modes supply the two high address bits to LUT1.
                let bank = (mode >> 2) & 3
                let index = Int(frameBufferStorage[y * Self.screenWidth + x] & colorMapPixelMask)
                pixels[y * Self.screenWidth + x] = 0xff00_0000 | paletteStorage[bank * 256 + index]
                let overlay = Int(overlayBuffer[y * Self.screenWidth + x])
                if overlay != 0 {
                    // Captured AUXVIDEO_MAP=0x31 selects menu entries 0x311...0x313.
                    let base = (Int(registers[0x62]) << 4) & 0x3ff
                    pixels[y * Self.screenWidth + x] = 0xff00_0000 | paletteStorage[base + overlay]
                }
            }
        }
        // The captured IRIX VC1 mode selects a four-colour group in the 10-bit palette.
        guard videoControllerSystemControl & 0x30 == 0x30 else { return pixels }
        let cursorPaletteBase = Int(registers[0x26]) << 2
        let base = (Int(registers[0x20]) << 8 | Int(registers[0x21])) & 0x7fff
        let left = (Int(registers[0x22]) << 8 | Int(registers[0x23])) - 140
        let top = (Int(registers[0x24]) << 8 | Int(registers[0x25])) - 39
        for row in 0..<32 where top + row >= 0 && top + row < Self.screenHeight {
            for column in 0..<32 where left + column >= 0 && left + column < Self.screenWidth {
                let address = base + row * 4 + column / 8
                let shift = 7 - column % 8
                let low = (ram[address & 0x7fff] >> shift) & 1
                let high = (ram[(address + 128) & 0x7fff] >> shift) & 1
                let index = Int((low | high << 1) & colorMapControlRegisters[0x82])
                if index != 0 {
                    pixels[(top + row) * Self.screenWidth + left + column] = 0xff00_0000 | paletteStorage[cursorPaletteBase + index]
                }
            }
        }
        return pixels
    }

    // MARK: Registers

    public var tracesRegisterAccess = ProcessInfo.processInfo.environment["XIRI_TRACE_LG1"] != nil
    public func readRegister(offset slotOffset: UInt32, byteCount: Int) -> UInt64? {
        let result = readRegisterUntraced(offset: slotOffset, byteCount: byteCount)
        if tracesRegisterAccess { FileHandle.standardError.write("lg1 R 0x\(String(slotOffset, radix: 16)) -> 0x\(String(result ?? 0, radix: 16))\n".data(using: .utf8)!) }
        return result
    }

    func readRegisterUntraced(offset slotOffset: UInt32, byteCount: Int) -> UInt64? {
        let offset = slotOffset &- LightEntryGraphics.registerWindowOffsetInSlot
        guard offset < 0x8000 else { return 0 }
        let pageOneSet: UInt32 = 0x4790, pageOneGo: UInt32 = 0x4f90
        if offset >= pageOneSet && offset < pageOneSet + 0x80 || offset >= pageOneGo && offset < pageOneGo + 0x80 {
            let register = (offset >= pageOneGo ? offset - pageOneGo : offset - pageOneSet) & ~3
            let latchIndex = Int((register & 0x7f) >> 2)
            if offset >= pageOneGo { configurationRegisterValues[latchIndex] = fetchFromConfigurationDevice(register: register) }
            switch register {
            case 0x68: return UInt64(configurationRegisterValues[latchIndex] & ~1) // never busy
            default: return UInt64(configurationRegisterValues[latchIndex])
            }
        }
        if offset < 0x1000 {
            let isGo = offset >= 0x800
            let register = (offset & 0x7ff) & ~3
            if isGo && register == 0x70 && (commandRegister & 7) == 3 {
                let previous = drawingRegisterValues[0x70 >> 2]
                executeCommand(triggeredByRegister: register, value: nil)
                return UInt64(previous)
            }
            if isGo { executeCommand(triggeredByRegister: register, value: nil) }
            switch register {
            case 0x00: return UInt64(commandRegister)
            case 0x0c: return UInt64(xStart)
            case 0x1c: return UInt64(yStart)
            case 0x84: return UInt64(xEnd)
            case 0x88: return UInt64(yEnd)
            // Fixed-point copies of the integer start registers: 12 integer
            // bits above 15 fraction bits (the PROM's REX probe writes
            // 0x12345678 to x start and expects 0x033c0000 here).
            case 0x10: return UInt64(xStartFixedPoint >> 4)
            case 0x14: return UInt64(xStartFixedPoint)
            case 0x20: return UInt64(yStartFixedPoint >> 4)
            case 0x24: return UInt64(yStartFixedPoint)
            case 0x18: return UInt64(UInt32(xEnd & 0xfff) << 11)
            case 0x28: return UInt64(UInt32(yEnd & 0xfff) << 11)
            case 0x38: return UInt64(foregroundFixedPoint >> 11)
            case 0x3c: return UInt64(foregroundFixedPoint)
            case 0x40, 0x48: return UInt64(drawingRegisterValues[Int((register + 4) >> 2)] >> 11)
            case 0x04: return UInt64(drawingRegisterValues[1] & 0x3ff)
            default: return UInt64(drawingRegisterValues[Int(register >> 2)])
            }
        }
        return 0
    }

    public func writeRegister(offset slotOffset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        if tracesRegisterAccess { FileHandle.standardError.write("lg1 W 0x\(String(slotOffset, radix: 16)) = 0x\(String(value, radix: 16))\n".data(using: .utf8)!) }
        let offset = slotOffset &- LightEntryGraphics.registerWindowOffsetInSlot
        guard offset < 0x8000 else { return true }
        let word = UInt32(truncatingIfNeeded: value)
        let pageOneSet: UInt32 = 0x4790, pageOneGo: UInt32 = 0x4f90
        if offset >= pageOneSet && offset < pageOneSet + 0x80 || offset >= pageOneGo && offset < pageOneGo + 0x80 {
            let register = (offset >= pageOneGo ? offset - pageOneGo : offset - pageOneSet) & ~3
            let latchedValue: UInt32
            switch register {
            // Widths from BSD-3-Clause MAME sgi/light.h smask_w/aux2_w.
            case 0x00, 0x04, 0x08, 0x0c, 0x10, 0x14: latchedValue = word & 0x03ff_03ff
            case 0x18: latchedValue = word & 0x7fff_ffff
            case 0x54, 0x58, 0x60: latchedValue = word & 0xff
            case 0x5c: latchedValue = word & 0x7; functionSelect = latchedValue
            case 0x6c: latchedValue = word & 0x0fff_0fff
            default: latchedValue = word
            }
            configurationRegisterValues[Int((register & 0x7f) >> 2)] = latchedValue
            if offset >= pageOneGo { transferToConfigurationDevice(register: register, value: latchedValue) }
            return true
        }
        guard offset < 0x1000 else { return true }
        let isGo = offset >= 0x800
        let register = (offset & 0x7ff) & ~3
        let signedValue = Int(Int32(bitPattern: word))
        // Register storage widths from BSD-3-Clause MAME sgi/light.h.
        switch register {
        case 0x2c: drawingRegisterValues[Int(register >> 2)] = word & 0x0fff
        // MAME light.cpp minorslope_w/slopecolor_w (BSD-3-Clause):
        // bit 31 requests negation of the magnitude before readback encoding.
        case 0x30:
            let slope = word & 0x8000_0000 == 0 ? word : 0 &- (word & 0xffff)
            drawingRegisterValues[Int(register >> 2)] = slope & 0x0001_ffff
        case 0x50, 0x54, 0x58:
            let slope = word & 0x8000_0000 == 0 ? word : 0 &- (word & 0x000f_ffff)
            drawingRegisterValues[Int(register >> 2)] = (slope & 0x001f_ffff) | ((slope & 0x0008_0000) << 1)
        case 0x5c: drawingRegisterValues[Int(register >> 2)] = word & 0xff
        case 0x68: drawingRegisterValues[Int(register >> 2)] = word & 0x000f_ffff
        case 0x78: drawingRegisterValues[Int(register >> 2)] = word & 0xffff
        case 0x7c, 0x80: drawingRegisterValues[Int(register >> 2)] = word & 0x03ff_03ff
        default: drawingRegisterValues[Int(register >> 2)] = word
        }
        switch register {
        case 0x00: commandRegister = word
        case 0x08:
            foregroundColorIndex = UInt8(truncatingIfNeeded: word)
            backgroundColorIndex = UInt8(truncatingIfNeeded: word >> 8)
        case 0x0c: xStart = signedValue & 0xfff; patternColumnX = xStart
        case 0x10: xStartFixedPoint = (word & 0x007f_ffff) << 4; patternColumnX = xStart
        case 0x14: xStartFixedPoint = word & 0x07ff_ffff
        case 0x18: xEnd = Int((word >> 11) & 0xfff)
        case 0x1c: yStart = signedValue & 0xfff; patternRowY = yStart
        case 0x20: yStartFixedPoint = (word & 0x007f_ffff) << 4; patternRowY = yStart
        case 0x24: yStartFixedPoint = word & 0x07ff_ffff
        case 0x28: yEnd = Int((word >> 11) & 0xfff)
        case 0x38: foregroundColorIndex = UInt8(truncatingIfNeeded: word)
        case 0x3c: foregroundFixedPoint = word & 0x000f_ffff
        // BSD-3-Clause MAME light.h colori_w/colorf_w: independent 8-bit
        // integer and 20-bit fixed-point views of each RGB component.
        case 0x40, 0x48: drawingRegisterValues[Int((register + 4) >> 2)] = (word & 0xff) << 11
        case 0x44, 0x4c: drawingRegisterValues[Int(register >> 2)] = word & 0x000f_ffff
        case 0x5c: backgroundColorIndex = UInt8(truncatingIfNeeded: word)
        case 0x84: xEnd = signedValue & 0xfff
        case 0x88: yEnd = signedValue & 0xfff
        default: break
        }
        if isGo { executeCommand(triggeredByRegister: register, value: word) }
        return true
    }

    // MARK: Configuration devices (VC1, colour map, clock)

    static func videoControllerRegisterMask(address: Int) -> UInt8 {
        switch address {
        case 0x22, 0x28: return 0x07       // 11-bit registers: high byte holds 3 bits
        case 0x24: return 0x0f             // 12-bit register
        case 0x45: return 0x07             // 3-bit register
        default: return 0xff
        }
    }

    func transferToConfigurationDevice(register: UInt32, value: UInt32) {
        frameBufferLock.lock(); defer { frameBufferLock.unlock() }
        let byteValue = UInt8(truncatingIfNeeded: value)
        switch register {
        case 0x60:
            switch functionSelect {
            case 5: videoControllerAddress = (videoControllerAddress & 0x00ff) | Int(byteValue) << 8
            case 4: videoControllerAddress = (videoControllerAddress & 0xff00) | Int(byteValue)
            case 6:
                videoControllerSystemControl = byteValue
                generation &+= 1
            default:
                let element = Int(functionSelect)
                let mask = element == 0 ? LightEntryGraphics.videoControllerRegisterMask(address: videoControllerAddress) : 0xff
                let address = element == 2 ? videoControllerAddress & 0x7fff : videoControllerAddress
                videoControllerElements[element][address] = byteValue & mask
                videoControllerAddress = (videoControllerAddress + 1) & 0xffff
                if element <= 2 { generation &+= 1 }
            }
        case 0x58:
            switch functionSelect {
            case 0, 4: colorMapWriteAddress = Int(byteValue); colorMapWriteComponent = 0
            case 3, 7: colorMapReadAddress = Int(byteValue); colorMapReadComponent = 0
            case 1, 5:
                // Bt479 databook 5-213, 5-222: six-bit transfers use D5...D0;
                // the DAC's low two bits are zero, not replicated to full scale.
                colorMapPendingComponents[colorMapWriteComponent] = colorMapControlRegisters[0x83] & 2 != 0
                    ? byteValue : (byteValue & 0x3f) << 2
                colorMapWriteComponent += 1
                if colorMapWriteComponent == 3 {
                    // Bt479 host palette and overlay access: 1989 databook, 5-212 to 5-215.
                    let bank = Int(colorMapControlRegisters[0x82] >> 4)
                    let color = UInt32(colorMapPendingComponents[0]) << 16
                        | UInt32(colorMapPendingComponents[1]) << 8 | UInt32(colorMapPendingComponents[2])
                    if functionSelect == 5 {
                        overlayPalette[colorMapWriteAddress & 15] = color
                    } else if bank < 4 {
                        paletteStorage[bank * 256 + colorMapWriteAddress] = color
                    }
                    generation &+= 1
                    colorMapWriteComponent = 0
                    colorMapWriteAddress = (colorMapWriteAddress + 1) & 0xff
                }
            case 2:
                colorMapPixelMask = byteValue
                generation &+= 1
            case 6:
                colorMapControlRegisters[colorMapWriteAddress] = byteValue
                colorMapWriteAddress = (colorMapWriteAddress + 1) & 0xff
                generation &+= 1
            default: break
            }
        default:
            break // 0x54 programs the pixel clock synthesizer; nothing to model
        }
    }

    func fetchFromConfigurationDevice(register: UInt32) -> UInt32 {
        frameBufferLock.lock(); defer { frameBufferLock.unlock() }
        let latchIndex = Int((register & 0x7f) >> 2)
        switch register {
        case 0x54:
            return functionSelect == 4 ? LightEntryGraphics.revisionLG1 : configurationRegisterValues[latchIndex]
        case 0x60:
            switch functionSelect {
            case 5: return UInt32(videoControllerAddress >> 8)
            case 4: return UInt32(videoControllerAddress & 0xff)
            case 6: return UInt32(videoControllerSystemControl)
            default:
                let address = functionSelect == 2 ? videoControllerAddress & 0x7fff : videoControllerAddress
                let byteValue = videoControllerElements[Int(functionSelect)][address]
                videoControllerAddress = (videoControllerAddress + 1) & 0xffff
                return UInt32(byteValue)
            }
        case 0x58:
            switch functionSelect {
            case 1, 5:
                let bank = Int(colorMapControlRegisters[0x82] >> 4)
                let entry = functionSelect == 5 ? overlayPalette[colorMapReadAddress & 15]
                    : (bank < 4 ? paletteStorage[bank * 256 + colorMapReadAddress] : 0)
                let component = UInt32((entry >> UInt32(16 - 8 * colorMapReadComponent)) & 0xff)
                colorMapReadComponent += 1
                if colorMapReadComponent == 3 { colorMapReadComponent = 0; colorMapReadAddress = (colorMapReadAddress + 1) & 0xff }
                return colorMapControlRegisters[0x83] & 2 != 0 ? component : component >> 2
            case 2: return UInt32(colorMapPixelMask)
            case 0, 4: return UInt32(colorMapWriteAddress)
            case 3, 7: return UInt32(colorMapReadAddress)
            case 6:
                let value = colorMapControlRegisters[colorMapReadAddress]
                colorMapReadAddress = (colorMapReadAddress + 1) & 0xff
                return UInt32(value)
            default: return 0
            }
        default:
            return configurationRegisterValues[latchIndex]
        }
    }

    // MARK: Drawing

    var drawsOverlay: Bool { configurationRegisterValues[0x18 >> 2] & 0x4000_0000 != 0 }

    func plot(_ x: Int, _ y: Int, _ colorIndex: UInt8) {
        guard x >= 0 && x < LightEntryGraphics.screenWidth && y >= 0 && y < LightEntryGraphics.screenHeight else { return }
        let index = y * LightEntryGraphics.screenWidth + x
        if drawsOverlay { overlayBuffer[index] = colorIndex & 3 }
        else { frameBufferStorage[index] = colorIndex }
    }

    func pixel(_ x: Int, _ y: Int) -> UInt8 {
        guard x >= 0 && x < LightEntryGraphics.screenWidth && y >= 0 && y < LightEntryGraphics.screenHeight else { return 0 }
        let index = y * LightEntryGraphics.screenWidth + x
        return drawsOverlay ? overlayBuffer[index] : frameBufferStorage[index]
    }

    // NetBSD lightreg.h defines source-copy as 0x30000000. The remaining
    // high-nibble encodings follow the standard 16-operation raster truth table;
    // their mapping to LG1 is a model assumption, not hardware-verified.
    func rasterPixel(_ x: Int, _ y: Int, _ source: UInt8) {
        let destination = pixel(x, y)
        let result: UInt8
        switch commandRegister >> 28 {
        case 0: result = 0
        case 1: result = source & destination
        case 2: result = source & ~destination
        case 3: result = source
        case 4: result = ~source & destination
        case 5: result = destination
        case 6: result = source ^ destination
        case 7: result = source | destination
        case 8: result = ~(source | destination)
        case 9: result = ~(source ^ destination)
        case 10: result = ~destination
        case 11: result = source | ~destination
        case 12: result = ~source
        case 13: result = ~source | destination
        case 14: result = ~(source & destination)
        default: result = 0xff
        }
        plot(x, y, result)
    }

    func executeCommand(triggeredByRegister register: UInt32, value: UInt32?) {
        let opcode = commandRegister & 7
        guard opcode == 1 || opcode == 3 else { return }
        frameBufferLock.lock()
        defer { frameBufferLock.unlock() }
        if opcode == 3 {
            guard register == 0x70 else { return }
            transferHostPixels(writing: nil)
            return
        }
        let usesPattern = (commandRegister & 0xc00) != 0
        let copiesFromScreen = (commandRegister & 0x80000) != 0
        let usesHostColor = (commandRegister & 0x200000) != 0
        if usesPattern {
            let patternRegister: UInt32 = (commandRegister & 0x400) != 0 ? 0x60 : 0x64
            guard register == patternRegister, let pattern = value else { return }
            drawPatternRow(pattern)
        } else if copiesFromScreen {
            guard register == 0x34, let move = value else { return }
            copyBlock(sourceOffsetX: Int(Int16(truncatingIfNeeded: move >> 16)), sourceOffsetY: Int(Int16(truncatingIfNeeded: move)))
        } else if usesHostColor {
            guard register == 0x70, let word = value else { return }
            transferHostPixels(writing: word)
        } else {
            fillBlock()
        }
        generation &+= 1
    }

    func transferHostPixels(writing word: UInt32?) {
        if (commandRegister & 0x80) == 0 {
            patternColumnX = xStart
            patternRowY = yStart
        }
        let xStep = xStart <= xEnd ? 1 : -1
        let count = (commandRegister & 0x20) != 0 ? 4 : 1
        let remaining = (xEnd - patternColumnX) * xStep + 1
        let repeatsToXEnd = word != nil && (commandRegister & 0x100) != 0
        let span = max(0, repeatsToXEnd ? remaining : min(count, remaining))
        var loaded: UInt32 = 0
        if (commandRegister & 0x8) == 0 || ((patternRowY - yStart) * patternRowStep >= 0 && (yEnd - patternRowY) * patternRowStep >= 0) {
            for index in 0..<span {
                let x = patternColumnX + index * xStep
                let shift = UInt32(24 - (index % count) * 8)
                if let word {
                    rasterPixel(x, patternRowY, UInt8(truncatingIfNeeded: word >> shift))
                } else {
                    loaded |= UInt32(pixel(x, patternRowY)) << shift
                }
            }
        }
        if word == nil { drawingRegisterValues[0x70 >> 2] = loaded }
        patternColumnX += span * xStep
        if (xEnd - patternColumnX) * xStep < 0 && (commandRegister & 0x8) != 0 {
            patternColumnX = xStart
            patternRowY += patternRowStep
        }
    }

    func fillBlock() {
        let lastRow = (commandRegister & 0x8) != 0 ? yEnd : yStart
        let rowRange = yStart <= lastRow ? Array(yStart...lastRow) : Array((lastRow...yStart).reversed())
        let leftColumn = min(xStart, xEnd), rightColumn = max(xStart, xEnd)
        for y in rowRange where y >= 0 && y < LightEntryGraphics.screenHeight {
            let clampedLeft = max(0, leftColumn), clampedRight = min(LightEntryGraphics.screenWidth - 1, rightColumn)
            guard clampedLeft <= clampedRight else { continue }
            for x in clampedLeft...clampedRight { rasterPixel(x, y, foregroundColorIndex) }
        }
    }

    func copyBlock(sourceOffsetX: Int, sourceOffsetY: Int) {
        let lastRow = (commandRegister & 0x8) != 0 ? yEnd : yStart
        let rowRange = yStart <= lastRow ? Array(yStart...lastRow) : Array((lastRow...yStart).reversed())
        let columns = xStart <= xEnd ? Array(xStart...xEnd) : Array((xEnd...xStart).reversed())
        for y in rowRange {
            for x in columns { rasterPixel(x, y, pixel(x + sourceOffsetX, y + sourceOffsetY)) }
        }
    }

    var patternRowStep: Int { yStart <= yEnd ? 1 : -1 }

    /// One pattern word: 16 pixels, or 32 with the length-32 flag (0x10),
    /// clipped at x end. A word that would start past x end wraps to the
    /// next row first (stop on x).
    func drawPatternRow(_ pattern: UInt32) {
        if (commandRegister & 0x80) == 0 {
            patternColumnX = xStart
            patternRowY = yStart
        }
        let opaque = (commandRegister & ((commandRegister & 0x400) != 0 ? 0x800000 : 0x400000)) != 0
        let bitsPerWord = (commandRegister & 0x10) != 0 ? 32 : 16
        if patternColumnX > xEnd {
            patternRowY += patternRowStep
            patternColumnX = xStart
        }
        // STOPONY is inclusive (NetBSD lightreg.h/light.c). For block
        // continuation, model extra words past Y end as no-ops until restart.
        if (commandRegister & 0x208) == 0x208 && (yEnd - patternRowY) * patternRowStep < 0 { return }
        let spanWidth = min(bitsPerWord, xEnd - patternColumnX + 1)
        guard spanWidth > 0 else { return }
        for column in 0..<spanWidth {
            let bitIsSet = (pattern >> UInt32(31 - column)) & 1 != 0
            if bitIsSet { rasterPixel(patternColumnX + column, patternRowY, foregroundColorIndex) }
            else if opaque { rasterPixel(patternColumnX + column, patternRowY, backgroundColorIndex) }
        }
        patternColumnX += spanWidth
        let wordEndsRow = (commandRegister & 0x8) != 0 && patternColumnX > xEnd
        if wordEndsRow {
            patternRowY += patternRowStep
            patternColumnX = xStart
        }
    }
}
