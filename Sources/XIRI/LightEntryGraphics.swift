// LightEntryGraphics.swift
// The Indigo's Entry graphics board (LG1, "Light"): a REX raster engine
// drawing into 1024 x 768 pixels of 8 colour-index planes, 2 overlay planes
// and 2 clip-ID planes, a VC1 video controller and a Bt479 colour map.
// Mapped at physical 0x1f3f0000.
//
// Register layout (IRIX <sys/lg1hw.h> names; offsets also in NetBSD sgimips
// lightreg.h):
//   page 0 (drawing) at +0x0000 (set) and +0x0800 (set and go)
//     0x00 command  0x04 aux1  0x08 xstate  0x0c xstarti  0x10 xstartf
//     0x14 xstart  0x18 xendf  0x1c ystarti  0x20 ystartf  0x24 ystart
//     0x28 yendf  0x2c xsave  0x30 minorslope  0x34 xymove
//     0x38/0x3c colorred i/f  0x40/0x44 green  0x48/0x4c blue
//     0x50-0x58 colour slopes  0x5c colorback  0x60 zpattern  0x64 lspattern
//     0x68 lsmode  0x6c aweight  0x70 rwaux1  0x74 rwaux2  0x78 rwmask
//     0x7c smask1x  0x80 smask1y  0x84 xendi  0x88 yendi
//   page 1 (configuration) at +0x4790 (set) and +0x4f90 (set and go)
//     0x00-0x14 smask2..4 x/y  0x18 aux2  0x54 clock/revision
//     0x58 colour map (DAC) port  0x5c function select  0x60 VC1 port
//     0x64 context toggle  0x68 configuration mode (bit 0 busy)  0x6c xywin
// Each configuration port is a latch. A write to the set window only loads
// the latch; a write to the go window also transfers it to the device chosen
// by the function select. A read of the go window returns the latch and
// then fetches from that device into it; the set window returns the latch.
//
// Behaviour checked by the IP20 boot PROM's REX/VC1 power-on test:
//   - register masks: function select 3 bits, DAC/clock/VC1 ports 8 bits,
//     xywin 0x0fff0fff, aux1 0x3ff, x/y start, x/y end 12 bits, colour 8 bits,
//     xstate and rwaux2 32 bits;
//   - fixed-point mirrors: x start -> 0x14 and y start -> 0x24 (<< 15),
//     x end -> 0x18 and y end -> 0x28 (<< 11), colour -> 0x3c (<< 11);
//   - VC1: function 5/4 load the address high/low byte, function 0..3 and 7
//     move data bytes at that address (auto-increment), function 6 is the
//     system control register. VC1 register widths: 0x22 and 0x28 11 bits,
//     0x24 12 bits, 0x26/0x27/0x44/0x60-0x62 8 bits, 0x45 3 bits;
//   - DAC: function 0 sets the write address, 1 moves palette R,G,B bytes,
//     2 is the pixel mask, 3 sets the read address;
//   - REX revision probe: four host pixels 01 08 10 20, then 09 09 09 09
//     drawn with colour compare "greater than"; revision 1 leaves 09 09 10 20.
// The drawing engine itself is in LightEntryGraphicsDrawing.swift.

import Foundation

public final class LightEntryGraphics: MemoryMappedDevice, TimedDevice {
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

    /// Two overlay planes (pop-up menus, window manager outlines).
    var overlayBuffer = [UInt8](repeating: 0, count: 1024 * 768)
    /// Two clip-ID planes the REX compares against when a screen mask asks.
    var clipIdentifierBuffer = [UInt8](repeating: 0, count: 1024 * 768)

    /// Snapshot of colour indices, one byte per pixel, row-major.
    public var frameBuffer: [UInt8] {
        frameBufferLock.lock(); defer { frameBufferLock.unlock() }
        return frameBufferStorage
    }
    // Drawing and scanout access this storage while holding frameBufferLock.
    var frameBufferStorage = [UInt8](repeating: 0, count: 1024 * 768)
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
    var paletteStorage = [UInt32](repeating: 0, count: 1024)
    public var frameBufferGeneration: UInt64 {
        frameBufferLock.lock(); defer { frameBufferLock.unlock() }
        return generation
    }
    // Written only while frameBufferLock is held.
    var generation: UInt64 = 0
    let frameBufferLock = NSLock()

    // MARK: REX registers ("next" values, as the host wrote them)

    var commandRegister: UInt32 = 0
    /// x and y start with 12 integer and 15 fraction bits.
    var xStartFixedPoint: UInt32 = 0, yStartFixedPoint: UInt32 = 0
    /// Red (also the colour index), green and blue with 9 integer and 11 fraction bits.
    var colorFixedPoint = [UInt32](repeating: 0, count: 3)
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
        get { UInt8(truncatingIfNeeded: colorFixedPoint[0] >> 11) }
        set { colorFixedPoint[0] = UInt32(newValue) << 11 }
    }
    var backgroundColorIndex: UInt8 = 0
    /// Column a block returns to at the end of each row.
    var xSave: Int = 0

    // MARK: REX working ("current") registers

    /// Position of the next pixel: 12.15 fixed point, signed so that a
    /// right-to-left span can step past column 0.
    var currentXFixedPoint: Int = 0, currentYFixedPoint: Int = 0
    var currentColorFixedPoint = [Int](repeating: 0, count: 3)
    /// Next bit of the z pattern and of the line stipple (0 = bit 31).
    var zPatternBitIndex = 0, lineStippleBitIndex = 0
    /// Where a command without LSCONTINUE restarts the stipple: 0 after the
    /// host loads a pattern, the saved position after an LSPATSAVE command.
    var lineStippleRestartIndex = 0
    /// Column and row of the next pixel.
    var patternColumnX: Int {
        get { currentXFixedPoint >> 15 }
        set { currentXFixedPoint = newValue << 15 }
    }
    var patternRowY: Int {
        get { currentYFixedPoint >> 15 }
        set { currentYFixedPoint = newValue << 15 }
    }

    var functionSelect: UInt32 = 0
    /// Last value written to every drawing and configuration register; reads
    /// of registers without modelled behaviour return it.
    var drawingRegisterValues = [UInt32](repeating: 0, count: 0x800 / 4)
    var configurationRegisterValues = [UInt32](repeating: 0, count: 0x80 / 4)
    var videoControllerSystemControl: UInt8 = 0x04
    var videoControllerAddress: Int = 0
    /// VC1 elements 0-3 and 7, byte addressed (0 = registers, 1 = display
    /// modes, 2 = line/frame tables and cursor glyph SRAM, 3 = test registers).
    var videoControllerElements = [[UInt8]](repeating: [UInt8](repeating: 0, count: 0x10000), count: 8)
    var colorMapWriteAddress = 0, colorMapReadAddress = 0
    var colorMapWriteComponent = 0, colorMapReadComponent = 0
    var colorMapPendingComponents = [UInt8](repeating: 0, count: 3)
    var colorMapPixelMask: UInt8 = 0xff
    var colorMapControlRegisters = [UInt8](repeating: 0, count: 256)
    var overlayPalette = [UInt32](repeating: 0, count: 16)
    /// Board revision 1 in bits 0-2 (gfxinfo's "P1 LG1 board", the one with
    /// a Bt479), monitor type 2 in bits 3-5 (16 inch), bit 6 set: no video
    /// option board (the PROM stores "video installed" when it is clear).
    static let boardRevisionAndOptions: UInt32 = 0x51
    /// VC1 test register 5; system software subtracts one from the low 3 bits.
    static let videoControllerChipRevision: UInt8 = 2

    /// Called at the start of every vertical blanking interval while the
    /// VC1 runs its timing generator with the interrupt enabled (system
    /// control bits 0 and 1 are active low).
    public var verticalRetraceHandler: (() -> Void)?
    /// 60 frames a second.
    static let instructionsPerFrame = 1_000_000 * EmulatedTimeBase.processorInstructionsPerMicrosecond / 60
    var nextVerticalRetraceInstructionCount: UInt64 = LightEntryGraphics.instructionsPerFrame
    public private(set) var verticalRetraceCount: UInt64 = 0

    public func advanceEmulatedTime(toInstructionCount currentInstructionCount: UInt64) {
        guard currentInstructionCount >= nextVerticalRetraceInstructionCount else { return }
        nextVerticalRetraceInstructionCount += LightEntryGraphics.instructionsPerFrame
        if nextVerticalRetraceInstructionCount <= currentInstructionCount {
            nextVerticalRetraceInstructionCount = currentInstructionCount + LightEntryGraphics.instructionsPerFrame
        }
        guard videoControllerSystemControl & 0x03 == 0 else { return }
        verticalRetraceCount &+= 1
        verticalRetraceHandler?()
    }

    /// How often each command word was executed, for `--dump-state`.
    public private(set) var executedCommandCounts = [UInt32: Int]()

    public init() {
        // The classic SGI colour map's first eight entries, then a grey ramp.
        let basicColors: [UInt32] = [0x000000, 0xff0000, 0x00ff00, 0xffff00, 0x0000ff, 0xff00ff, 0x00ffff, 0xffffff]
        configurationRegisterValues[0x6c >> 2] = 0x0800_0800
        // Until system software chooses otherwise: draw into all eight pixel planes.
        configurationRegisterValues[0x18 >> 2] = 0x2000_0000
        drawingRegisterValues[0x78 >> 2] = 0xff
        // Bt479 command registers are unspecified at power-on; retain eight-bit boot colors.
        colorMapControlRegisters[0x83] = 0x02
        videoControllerElements[3][5] = LightEntryGraphics.videoControllerChipRevision
        for index in 0..<256 {
            if index < 8 { paletteStorage[index] = basicColors[index] }
            else { let level = UInt32(index); paletteStorage[index] = level << 16 | level << 8 | level }
        }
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
            // A go-window read of a device port hands back what the latch
            // holds and then fetches the next byte into it: the kernel's
            // table readers issue one read to prime and take each later
            // read as the byte before, the PROM reads the set window after.
            let latched = configurationRegisterValues[latchIndex]
            if offset >= pageOneGo {
                configurationRegisterValues[latchIndex] = fetchFromConfigurationDevice(register: register)
                if register == 0x54 || register == 0x58 || register == 0x60 { return UInt64(latched) }
            }
            switch register {
            case 0x68: return UInt64(configurationRegisterValues[latchIndex] & ~0x1f00_1f01) // idle, FIFOs empty
            default: return UInt64(configurationRegisterValues[latchIndex])
            }
        }
        if offset < 0x1000 {
            let isGo = offset >= 0x800
            let register = (offset & 0x7ff) & ~3
            // A load-pixel command is pipelined: the read that starts the
            // next fetch returns the pixels of the previous one.
            let previousHostData = drawingRegisterValues[0x70 >> 2]
            if isGo { executeCommand() }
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
            case 0x2c: return UInt64(xSave & 0xfff)
            case 0x38, 0x40, 0x48: return UInt64(colorFixedPoint[Int(register - 0x38) >> 3] >> 11)
            case 0x3c, 0x44, 0x4c: return UInt64(colorFixedPoint[Int(register - 0x3c) >> 3])
            case 0x5c: return UInt64(backgroundColorIndex)
            case 0x70: return UInt64(isGo && (commandRegister & 7) == REXCommand.loadPixels ? previousHostData : drawingRegisterValues[0x70 >> 2])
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
        // Register storage widths from BSD-3-Clause MAME sgi/light.h.
        switch register {
        case 0x04: drawingRegisterValues[Int(register >> 2)] = word & 0x03ff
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
        case 0x08: applyXState(word)
        // Writing a start coordinate also moves the working position; the
        // other coordinate keeps its place.
        case 0x0c: xStart = Int(word & 0xfff); xSave = xStart; currentXFixedPoint = Int(xStartFixedPoint)
        case 0x10: xStartFixedPoint = (word & 0x007f_ffff) << 4; xSave = xStart; currentXFixedPoint = Int(xStartFixedPoint)
        case 0x14: xStartFixedPoint = word & 0x07ff_ffff; xSave = xStart
        case 0x18: xEnd = Int((word >> 11) & 0xfff)
        case 0x1c: yStart = Int(word & 0xfff); currentYFixedPoint = Int(yStartFixedPoint)
        case 0x20: yStartFixedPoint = (word & 0x007f_ffff) << 4; currentYFixedPoint = Int(yStartFixedPoint)
        case 0x24: yStartFixedPoint = word & 0x07ff_ffff
        case 0x28: yEnd = Int((word >> 11) & 0xfff)
        case 0x2c: xSave = Int(word & 0xfff)
        case 0x38, 0x40, 0x48: colorFixedPoint[Int(register - 0x38) >> 3] = (word & 0xff) << 11
        case 0x3c, 0x44, 0x4c: colorFixedPoint[Int(register - 0x3c) >> 3] = word & 0x000f_ffff
        case 0x5c: backgroundColorIndex = UInt8(truncatingIfNeeded: word)
        case 0x64, 0x68: lineStippleRestartIndex = 0
        case 0x84: xEnd = Int(word & 0xfff)
        case 0x88: yEnd = Int(word & 0xfff)
        default: break
        }
        if isGo { executeCommand() }
        return true
    }

    /// The xstate register packs an X11 graphics context into one word, so
    /// the X server loads everything a request needs with a single store:
    /// bits 0-7 foreground, 8-15 background, 16-23 plane mask, 24-27 logic
    /// operation, 28-31 the colour-aux, logic-source, line-stipple-opaque and
    /// z-opaque command flags (IRIX <sys/lg1hw.h> XSTATE_*). Seen from the
    /// X server's register traffic: it writes commands without a logic
    /// operation followed by xstate 0x03ffNNNN and expects a copy in colour
    /// NN, and it leaves rwmask at zero while drawing through xstate.
    func applyXState(_ word: UInt32) {
        var command = commandRegister & ~(0xf000_0000 | REXCommand.zOpaque | REXCommand.lineStippleOpaque
                                          | REXCommand.logicSource | REXCommand.colorAuxiliary)
        command |= (word & 0x0f00_0000) << 4
        if word & 0x8000_0000 != 0 { command |= REXCommand.zOpaque }
        if word & 0x4000_0000 != 0 { command |= REXCommand.lineStippleOpaque }
        if word & 0x2000_0000 != 0 { command |= REXCommand.logicSource }
        if word & 0x1000_0000 != 0 { command |= REXCommand.colorAuxiliary }
        commandRegister = command
        drawingRegisterValues[0x78 >> 2] = (drawingRegisterValues[0x78 >> 2] & 0xff00) | ((word >> 16) & 0xff)
        backgroundColorIndex = UInt8(truncatingIfNeeded: word >> 8)
        drawingRegisterValues[0x5c >> 2] = (word >> 8) & 0xff
        foregroundColorIndex = UInt8(truncatingIfNeeded: word)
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
                // The chip revision in test register 5 is read-only.
                if !(element == 3 && address == 5) { videoControllerElements[element][address] = byteValue & mask }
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
            return functionSelect == 4 ? LightEntryGraphics.boardRevisionAndOptions : configurationRegisterValues[latchIndex]
        case 0x60:
            switch functionSelect {
            case 5: return UInt32(videoControllerAddress >> 8)
            case 4: return UInt32(videoControllerAddress & 0xff)
            case 6: return UInt32(videoControllerSystemControl)
            default:
                let address = functionSelect == 2 ? videoControllerAddress & 0x7fff : videoControllerAddress
                // The kernel's display reader fetches AUXVIDEO_MAP (0x62)
                // with the mode function selected: the control registers
                // answer in the unused upper half of the mode address space.
                let element = functionSelect == 1 && (0x60...0x62).contains(address) ? 0 : Int(functionSelect)
                let byteValue = videoControllerElements[element][address]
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

    func noteExecutedCommand(_ command: UInt32) {
        executedCommandCounts[command, default: 0] += 1
    }
}

// MARK: Saved states

extension LightEntryGraphics {
    func transferState(_ state: MachineState) {
        frameBufferLock.lock(); defer { frameBufferLock.unlock() }
        state("overlayBuffer", &overlayBuffer)
        state("clipIdentifierBuffer", &clipIdentifierBuffer)
        state("frameBufferStorage", &frameBufferStorage)
        state("paletteStorage", &paletteStorage)
        state("commandRegister", &commandRegister)
        state("xStartFixedPoint", &xStartFixedPoint)
        state("yStartFixedPoint", &yStartFixedPoint)
        state("colorFixedPoint", &colorFixedPoint)
        state("xEnd", &xEnd)
        state("yEnd", &yEnd)
        state("backgroundColorIndex", &backgroundColorIndex)
        state("xSave", &xSave)
        state("currentXFixedPoint", &currentXFixedPoint)
        state("currentYFixedPoint", &currentYFixedPoint)
        state("currentColorFixedPoint", &currentColorFixedPoint)
        state("zPatternBitIndex", &zPatternBitIndex)
        state("lineStippleBitIndex", &lineStippleBitIndex)
        state("lineStippleRestartIndex", &lineStippleRestartIndex)
        state("functionSelect", &functionSelect)
        state("drawingRegisterValues", &drawingRegisterValues)
        state("configurationRegisterValues", &configurationRegisterValues)
        state("videoControllerSystemControl", &videoControllerSystemControl)
        state("videoControllerAddress", &videoControllerAddress)
        state("videoControllerElements", &videoControllerElements)
        state("colorMapWriteAddress", &colorMapWriteAddress)
        state("colorMapReadAddress", &colorMapReadAddress)
        state("colorMapWriteComponent", &colorMapWriteComponent)
        state("colorMapReadComponent", &colorMapReadComponent)
        state("colorMapPendingComponents", &colorMapPendingComponents)
        state("colorMapPixelMask", &colorMapPixelMask)
        state("colorMapControlRegisters", &colorMapControlRegisters)
        state("overlayPalette", &overlayPalette)
        state("nextVerticalRetraceInstructionCount", &nextVerticalRetraceInstructionCount)
        state("verticalRetraceCount", &verticalRetraceCount)
        state("executedCommandCounts", &executedCommandCounts)
        if state.isLoading { generation &+= 1 }
    }
}
