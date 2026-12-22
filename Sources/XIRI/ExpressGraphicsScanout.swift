// ExpressGraphicsScanout.swift
// Turns the GR2 frame buffer into the picture the monitor shows. The VC1's
// display-ID tables name a display ID for every run of pixels; each of the
// five XMAP5 colour mappers turns its pixels into red, green and blue through
// the mode word of that display ID; the three Bt457 channels apply their read
// mask and ramp. The hardware cursor goes on top.
// Mode word fields, table formats, pixel layouts and cursor offsets:
// techomancer/gr2 XMAP5.h and VC1.h, and techomancer/iris iris-gr2 gr2comp.rs
// (both BSD-3-Clause). Facts only, no code copied. Those references mark
// several of these details as inferred; none is validated on Indigo hardware.
// The path the boot PROM sets up is eight-bit colour index through colour
// table page 16 with one display ID for the whole screen.

import Foundation

/// A graphics board whose screen the host can show or save.
public protocol IndigoScreenImageSource: AnyObject {
    var screenPixelWidth: Int { get }
    var screenPixelHeight: Int { get }
    /// Changes whenever the picture may have changed.
    var frameBufferGeneration: UInt64 { get }
    /// 0xFFRRGGBB pixels, top row first.
    func renderTrueColorPixels() -> [UInt32]
}

extension LightEntryGraphics: IndigoScreenImageSource {
    public var screenPixelWidth: Int { LightEntryGraphics.screenWidth }
    public var screenPixelHeight: Int { LightEntryGraphics.screenHeight }
}

/// The fields of an XMAP5 mode word the composition uses.
struct ExpressGraphicsDisplayMode {
    enum PixelDisplay: UInt32 {
        case colorIndex = 0
        case trueColor = 1
        case colorIndexMultimode = 2
        case blackout = 3
    }

    let colorTablePage: Int
    /// 0 and 1 four-bit pixels, 2 and 3 eight-bit, 4 and 5 twelve-bit (the
    /// odd one of each pair shows the second buffer), 6 and 7 full depth.
    let pixelPlaneMode: UInt32
    let enabledOverlayPlanes: UInt32
    let pixelDisplay: PixelDisplay
    let auxiliaryColorTablePage: Int
    let popupMode: UInt32
    let popupColorTablePage: Int

    init(modeWord: UInt32) {
        colorTablePage = Int(modeWord >> 27)
        pixelPlaneMode = (modeWord >> 24) & 7
        enabledOverlayPlanes = (modeWord >> 20) & 0xf
        pixelDisplay = PixelDisplay(rawValue: (modeWord >> 16) & 3)!
        auxiliaryColorTablePage = Int((modeWord >> 9) & 0x1f)
        popupMode = (modeWord >> 5) & 3
        popupColorTablePage = Int(modeWord & 0x1f)
    }

    /// Overlay, popup and cursor colours sit in sixteen-entry blocks from here.
    static let auxiliaryColorTableBase = 0x1c00

    /// Red in bits 23...16, green in 15...8, blue in 7...0.
    func color(ofPixelWord pixelWord: UInt32, colorLookupTable: [UInt32], blackoutColor: UInt32) -> UInt32 {
        let auxiliaryPlanes = (pixelWord >> 24) & 0xf
        let popupPlanes = auxiliaryPlanes >> 2
        if popupMode != 0, popupPlanes != 0 {
            return colorLookupTable[Self.auxiliaryColorTableBase + popupColorTablePage * 16 + Int(popupPlanes)]
        }
        let overlayPlanes = auxiliaryPlanes & enabledOverlayPlanes
        if overlayPlanes != 0 {
            return colorLookupTable[Self.auxiliaryColorTableBase + auxiliaryColorTablePage * 16 + Int(overlayPlanes)]
        }
        // The second buffer of a double-buffered visual starts at its depth.
        let bitsPerBuffer: UInt32 = pixelPlaneMode < 2 ? 4 : pixelPlaneMode < 4 ? 8 : 12
        let showsSecondBuffer = pixelPlaneMode & 1 == 1 && pixelPlaneMode < 6
        let bufferPlanes = (showsSecondBuffer ? pixelWord >> bitsPerBuffer : pixelWord) & 0xfff
        switch pixelDisplay {
        case .blackout:
            return blackoutColor
        case .colorIndex, .colorIndexMultimode:
            switch pixelPlaneMode {
            case 0, 1: return colorLookupTable[colorTablePage * 256 + Int(bufferPlanes & 0xf)]
            case 2, 3: return colorLookupTable[colorTablePage * 256 + Int(bufferPlanes & 0xff)]
            default: return colorLookupTable[Int(bufferPlanes)]
            }
        case .trueColor:
            switch pixelPlaneMode {
            case 0, 1:
                // One bit of red (bit 3), two of green, one of blue (bit 0).
                let red = (bufferPlanes >> 3) & 1, green = (bufferPlanes >> 1) & 3, blue = bufferPlanes & 1
                return red * 0xff << 16 | green * 0x55 << 8 | blue * 0xff
            case 2, 3:
                // Three bits of red (7...5), two of blue (4...3), three of green.
                let red = (bufferPlanes >> 5) & 7, blue = (bufferPlanes >> 3) & 3, green = bufferPlanes & 7
                return (red << 5 | red << 2 | red >> 1) << 16 | (green << 5 | green << 2 | green >> 1) << 8 | blue * 0x55
            case 4, 5:
                // Four bits each: red lowest, then green, then blue.
                let red = bufferPlanes & 0xf, green = (bufferPlanes >> 4) & 0xf, blue = (bufferPlanes >> 8) & 0xf
                return red * 0x11 << 16 | green * 0x11 << 8 | blue * 0x11
            default:
                // Eight bits each: red in the low byte, blue in the high one.
                return (pixelWord & 0xff) << 16 | pixelWord & 0xff00 | (pixelWord >> 16) & 0xff
            }
        }
    }
}

extension ExpressGraphics: IndigoScreenImageSource {
    public static let screenWidth = ExpressGraphicsFrameBuffer.width
    public static let screenHeight = ExpressGraphicsFrameBuffer.height
    public var screenPixelWidth: Int { ExpressGraphics.screenWidth }
    public var screenPixelHeight: Int { ExpressGraphics.screenHeight }

    public var frameBufferGeneration: UInt64 {
        displayStateLock.lock(); defer { displayStateLock.unlock() }
        return displayGeneration
    }

    /// A native presenter can defer a window-copy frame until its expose repaint settles.
    /// Guest framebuffer contents and readback are not deferred.
    public var completedScreenCopyCount: Int {
        displayStateLock.lock(); defer { displayStateLock.unlock() }
        return windowSystemCommandInterpreter.completedCommandCounts[.copyRectangle, default: 0]
    }

    /// Where the cursor glyph's top left corner is on the screen. The cursor
    /// registers count from a point left of and above the picture; the
    /// horizontal offset applies only while the standard timing table (at
    /// 0x800) is selected. Offsets as the references give them for 60 Hz.
    static let cursorHorizontalOffsetWithStandardTiming = 250
    static let cursorVerticalOffset = 35

    public func renderTrueColorPixels() -> [UInt32] {
        displayStateLock.lock(); defer { displayStateLock.unlock() }
        let width = Self.screenWidth, height = Self.screenHeight
        var pixels = [UInt32](repeating: 0xff00_0000, count: width * height)
        let controller = videoTimingController
        // Held in reset or with the chip's video disabled: a black screen.
        guard !videoControllerResetAsserted, controller.systemControl & 0x04 != 0 else { return pixels }
        let pixelWords = frameBuffer.pixelWords
        let colorTables = colorMappingControllers.map { $0.colorLookupTable }
        let blackoutColors = colorMappingControllers.map {
            UInt32($0.miscellaneousRegisters[0]) << 16 | UInt32($0.miscellaneousRegisters[1]) << 8
                | UInt32($0.miscellaneousRegisters[2])
        }
        let displayModes = colorMappingControllers.map { mapper in
            mapper.displayModes.map { ExpressGraphicsDisplayMode(modeWord: $0) }
        }
        let redRamp = colorChannels[0].paletteMemory, redMask = UInt32(colorChannels[0].readMask)
        let greenRamp = colorChannels[1].paletteMemory, greenMask = UInt32(colorChannels[1].readMask)
        let blueRamp = colorChannels[2].paletteMemory, blueMask = UInt32(colorChannels[2].readMask)
        func monitorColor(_ color: UInt32) -> UInt32 {
            0xff00_0000 | UInt32(redRamp[Int((color >> 16) & redMask)]) << 16
                | UInt32(greenRamp[Int((color >> 8) & 0xff & greenMask)]) << 8
                | UInt32(blueRamp[Int(color & 0xff & blueMask)])
        }
        func tableWord(_ address: Int) -> Int {
            Int(controller.sixteenBitTableMemoryWord(at: address % ExpressGraphicsVideoTimingController.tableMemorySize))
        }
        let displayTable = Int(controller.sixteenBitInternalRegister(at: 0x40))
        for screenRow in 0..<height {
            // One line table pointer a scanline; a line table is a count and
            // that many (x << 5 | display ID) runs. No table: display ID 0.
            let lineTable = displayTable == 0 ? 0 : tableWord(displayTable + screenRow * 2)
            let runCount = displayTable == 0 ? 0 : min(max(tableWord(lineTable), 1), 64)
            var nextRun = 0
            var nextRunStart = runCount == 0 ? Int.max : 0
            var displayIdentifier = 0
            let frameBufferRow = (height - 1 - screenRow) * width
            for x in 0..<width {
                while x >= nextRunStart {
                    let run = tableWord(lineTable + 2 + nextRun * 2)
                    displayIdentifier = run & 0x1f
                    nextRun += 1
                    nextRunStart = nextRun < runCount ? max(tableWord(lineTable + 2 + nextRun * 2) >> 5, x + 1) : Int.max
                }
                let mapper = x % 5
                let color = displayModes[mapper][displayIdentifier].color(
                    ofPixelWord: pixelWords[frameBufferRow + x], colorLookupTable: colorTables[mapper],
                    blackoutColor: blackoutColors[mapper])
                pixels[screenRow * width + x] = monitorColor(color)
            }
        }
        // Cursor: 32 x 32, two bits a pixel in two planes of 64 sixteen-bit
        // words each; value 0 is transparent, 1...3 pick a colour.
        guard controller.systemControl & 0x30 == 0x30 else { return pixels }
        let glyph = Int(controller.sixteenBitInternalRegister(at: 0x20))
        let usesStandardTiming = controller.sixteenBitInternalRegister(at: 0x00) == 0x800
        let left = Int(controller.sixteenBitInternalRegister(at: 0x22))
            - (usesStandardTiming ? Self.cursorHorizontalOffsetWithStandardTiming : 0)
        let top = Int(controller.sixteenBitInternalRegister(at: 0x24)) - Self.cursorVerticalOffset
        for glyphRow in 0..<32 where (0..<height).contains(top + glyphRow) {
            for glyphColumn in 0..<32 where (0..<width).contains(left + glyphColumn) {
                let wordInPlane = glyphRow * 2 + glyphColumn / 16
                let bit = 15 - glyphColumn % 16
                let value = (tableWord(glyph + wordInPlane * 2) >> bit) & 1
                    | ((tableWord(glyph + (64 + wordInPlane) * 2) >> bit) & 1) << 1
                guard value != 0 else { continue }
                let x = left + glyphColumn
                let color = colorTables[x % 5][ExpressGraphicsDisplayMode.auxiliaryColorTableBase + value]
                pixels[(top + glyphRow) * width + x] = monitorColor(color)
            }
        }
        return pixels
    }
}
