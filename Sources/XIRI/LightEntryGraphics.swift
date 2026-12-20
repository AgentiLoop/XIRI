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
//     0x54 clock/revision  0x5c function select  0x60 VC1 address/data
//     0x68 configuration mode (bit 0 busy)  0x6c xy offset (reads 0x08000800)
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

    /// Colour indices, one byte per pixel, row-major.
    public private(set) var frameBuffer = [UInt8](repeating: 0, count: 1024 * 768)
    /// 256-entry palette as 0x00RRGGBB.
    public var palette = [UInt32](repeating: 0, count: 256)
    public private(set) var frameBufferGeneration: UInt64 = 0
    let frameBufferLock = NSLock()

    var commandRegister: UInt32 = 0
    var xStart: Int = 0, yStart: Int = 0, xEnd: Int = 0, yEnd: Int = 0
    var foregroundColorIndex: UInt8 = 0
    var backgroundColorIndex: UInt8 = 0
    var patternRowY: Int = 0
    var functionSelect: UInt32 = 0
    var videoControllerSystemControl: UInt8 = 0x04
    static let revisionLG1: UInt32 = 1

    public init() {
        // The classic SGI colour map's first eight entries, then a grey ramp.
        let basicColors: [UInt32] = [0x000000, 0xff0000, 0x00ff00, 0xffff00, 0x0000ff, 0xff00ff, 0x00ffff, 0xffffff]
        for index in 0..<256 {
            if index < 8 { palette[index] = basicColors[index] }
            else { let level = UInt32(index); palette[index] = level << 16 | level << 8 | level }
        }
    }

    /// Copies the frame buffer out as 32-bit 0xFFRRGGBB pixels.
    public func renderTrueColorPixels() -> [UInt32] {
        frameBufferLock.lock(); defer { frameBufferLock.unlock() }
        return frameBuffer.map { 0xff00_0000 | palette[Int($0)] }
    }

    // MARK: Registers

    public func readRegister(offset slotOffset: UInt32, byteCount: Int) -> UInt64? {
        let offset = slotOffset &- LightEntryGraphics.registerWindowOffsetInSlot
        guard offset < 0x8000 else { return 0 }
        let pageOneSet: UInt32 = 0x4790, pageOneGo: UInt32 = 0x4f90
        if offset >= pageOneSet && offset < pageOneSet + 0x80 || offset >= pageOneGo && offset < pageOneGo + 0x80 {
            let register = offset >= pageOneGo ? offset - pageOneGo : offset - pageOneSet
            switch register & ~3 {
            case 0x54: return UInt64(LightEntryGraphics.revisionLG1)
            case 0x5c: return UInt64(functionSelect)
            case 0x60: return UInt64(videoControllerSystemControl)
            case 0x68: return 0 // never busy: operations complete immediately
            case 0x6c: return 0x0800_0800
            default: return 0
            }
        }
        if offset < 0x1000 {
            let isGo = offset >= 0x800
            let register = (offset & 0x7ff) & ~3
            if isGo { executeCommand(triggeredByRegister: register, value: nil) }
            switch register {
            case 0x00: return UInt64(commandRegister)
            case 0x0c: return UInt64(xStart)
            case 0x1c: return UInt64(yStart)
            case 0x84: return UInt64(xEnd)
            case 0x88: return UInt64(yEnd)
            default: return 0
            }
        }
        return 0
    }

    public func writeRegister(offset slotOffset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        let offset = slotOffset &- LightEntryGraphics.registerWindowOffsetInSlot
        guard offset < 0x8000 else { return true }
        let word = UInt32(truncatingIfNeeded: value)
        let pageOneSet: UInt32 = 0x4790, pageOneGo: UInt32 = 0x4f90
        if offset >= pageOneSet && offset < pageOneSet + 0x80 || offset >= pageOneGo && offset < pageOneGo + 0x80 {
            let register = offset >= pageOneGo ? offset - pageOneGo : offset - pageOneSet
            switch register & ~3 {
            case 0x5c: functionSelect = word
            case 0x60: if functionSelect == 6 { videoControllerSystemControl = UInt8(truncatingIfNeeded: word) }
            default: break
            }
            return true
        }
        guard offset < 0x1000 else { return true }
        let isGo = offset >= 0x800
        let register = (offset & 0x7ff) & ~3
        let signedValue = Int(Int32(bitPattern: word))
        switch register {
        case 0x00: commandRegister = word
        case 0x0c: xStart = signedValue & 0xffff
        case 0x1c: yStart = signedValue & 0xffff; patternRowY = yStart
        case 0x38: foregroundColorIndex = UInt8(truncatingIfNeeded: word)
        case 0x5c: backgroundColorIndex = UInt8(truncatingIfNeeded: word)
        case 0x84: xEnd = signedValue & 0xffff
        case 0x88: yEnd = signedValue & 0xffff
        default: break
        }
        if isGo { executeCommand(triggeredByRegister: register, value: word) }
        return true
    }

    // MARK: Drawing

    func plot(_ x: Int, _ y: Int, _ colorIndex: UInt8) {
        guard x >= 0 && x < LightEntryGraphics.screenWidth && y >= 0 && y < LightEntryGraphics.screenHeight else { return }
        frameBuffer[y * LightEntryGraphics.screenWidth + x] = colorIndex
    }

    func pixel(_ x: Int, _ y: Int) -> UInt8 {
        guard x >= 0 && x < LightEntryGraphics.screenWidth && y >= 0 && y < LightEntryGraphics.screenHeight else { return 0 }
        return frameBuffer[y * LightEntryGraphics.screenWidth + x]
    }

    func executeCommand(triggeredByRegister register: UInt32, value: UInt32?) {
        guard (commandRegister & 0x1) != 0 else { return } // NOP
        frameBufferLock.lock()
        defer { frameBufferLock.unlock(); frameBufferGeneration &+= 1 }
        let usesPattern = (commandRegister & 0x400) != 0
        let copiesFromScreen = (commandRegister & 0x80000) != 0
        if usesPattern {
            guard register == 0x60, let pattern = value else { return }
            drawPatternRow(pattern)
        } else if copiesFromScreen {
            guard register == 0x34, let move = value else { return }
            copyBlock(sourceOffsetX: Int(Int16(truncatingIfNeeded: move >> 16)), sourceOffsetY: Int(Int16(truncatingIfNeeded: move)))
        } else {
            fillBlock()
        }
    }

    func fillBlock() {
        let rowRange = yStart <= yEnd ? Array(yStart...yEnd) : Array((yEnd...yStart).reversed())
        let leftColumn = min(xStart, xEnd), rightColumn = max(xStart, xEnd)
        for y in rowRange where y >= 0 && y < LightEntryGraphics.screenHeight {
            let clampedLeft = max(0, leftColumn), clampedRight = min(LightEntryGraphics.screenWidth - 1, rightColumn)
            guard clampedLeft <= clampedRight else { continue }
            let rowBase = y * LightEntryGraphics.screenWidth
            for x in clampedLeft...clampedRight { frameBuffer[rowBase + x] = foregroundColorIndex }
        }
    }

    func copyBlock(sourceOffsetX: Int, sourceOffsetY: Int) {
        let rowRange = yStart <= yEnd ? Array(yStart...yEnd) : Array((yEnd...yStart).reversed())
        let columns = sourceOffsetX >= 0 ? Array(xStart...max(xStart, xEnd)) : Array((xStart...max(xStart, xEnd)).reversed())
        for y in rowRange {
            for x in columns { plot(x, y, pixel(x + sourceOffsetX, y + sourceOffsetY)) }
        }
    }

    func drawPatternRow(_ pattern: UInt32) {
        let opaque = (commandRegister & 0x800000) != 0
        let rowWidth = min(32, abs(xEnd - xStart) + 1)
        for column in 0..<rowWidth {
            let bitIsSet = (pattern >> UInt32(31 - column)) & 1 != 0
            if bitIsSet { plot(xStart + column, patternRowY, foregroundColorIndex) }
            else if opaque { plot(xStart + column, patternRowY, backgroundColorIndex) }
        }
        patternRowY += yStart <= yEnd ? 1 : -1
    }
}
