// LightEntryGraphicsDrawing.swift
// The REX raster engine of the LG1 board.
//
// Command bits and register names are those of IRIX <sys/lg1hw.h>. What the
// bits do was worked out from the register traffic of the IP20 boot PROM,
// the IRIX 5.3 kernel text port and the IRIX X server:
//
//   - Every access to the "go" window starts the command in the command
//     register. Without XYCONTINUE the working position is first reloaded
//     from x/y start (the text port writes NOP to the go window just for
//     that), with XYCONTINUE drawing resumes where the last command stopped.
//   - A span runs from the working x towards x end; the direction is the
//     sign of end - start. With BLOCK the working position then returns to
//     xsave on the next row (towards y end). STOPONX lets one command run to
//     x end, STOPONX and STOPONY together fill the whole block. Otherwise a
//     command handles one unit per go: four pixels in QUADMODE, 32 pattern
//     bits with LENGTH32.
//   - The pixel colour is the colour register, the host word in rwaux1
//     (COLORAUX, four pixels per word in QUADMODE, most significant byte
//     first, repeated along a STOPONX span; without QUADMODE one pixel per
//     word, in RGB mode a packed 0xBBGGRR) or the screen at the xymove
//     offset (LOGICSRC). ENZPATTERN and ENLSPATTERN draw only where the
//     pattern has a one, or the background colour for a zero when opaque.
//   - Bits 28-31 choose the logic operation (GL numbering, 3 = source),
//     rwmask's low byte the planes written, aux2 bits 29-30 the plane set
//     (1 pixel, 2 overlay, 3 clip-ID) and aux2 bits 0-23 up to four screen
//     masks with clip-ID matching. Mask edges are inclusive screen
//     coordinates; the registers keep 10 bits, so the 0x800 bias the X
//     server adds (the same bias xywin carries) falls away.
//   - LDPIXEL fetches pixels into rwaux1 the same way.
//   - IRIS GL (libgl.so for the LG1) draws polygons as SHADE spans: the
//     colour registers step by the slope registers every pixel. RGBMODECMD
//     packs red, green and blue into the pixel (the GL writes the colour
//     registers as floats biased so that the mantissa is the 9.11 fixed-
//     point value), DITHER applies a 4 x 4 ordered dither. With aux1
//     DOUBLEBUF the eight planes are two four-bit buffers; the VC1 display
//     mode picks the one shown.
//   - Commands without BLOCK and QUADMODE step one pixel at a time along the
//     major axis (x with XMAJOR, else y) and add minorslope to the other;
//     without the matching STOPON flag each go draws a single pixel. The
//     X server draws dashed lines this way, the line stipple (ENLSPATTERN)
//     carrying over between commands with LSCONTINUE.

import Foundation

enum REXCommand {
    static let draw: UInt32 = 1
    static let saveLineStipple: UInt32 = 2
    static let loadPixels: UInt32 = 3
    static let block: UInt32 = 1 << 3
    static let length32: UInt32 = 1 << 4
    static let quadMode: UInt32 = 1 << 5
    static let xMajor: UInt32 = 1 << 6
    static let xyContinue: UInt32 = 1 << 7
    static let stopOnX: UInt32 = 1 << 8
    static let stopOnY: UInt32 = 1 << 9
    static let enableZPattern: UInt32 = 1 << 10
    static let enableLineStipple: UInt32 = 1 << 11
    static let lineStippleAdvanceLast: UInt32 = 1 << 12
    static let lineStippleContinue: UInt32 = 1 << 13
    static let rgbMode: UInt32 = 1 << 14
    static let dither: UInt32 = 1 << 15
    static let colorCompare: UInt32 = 1 << 16
    static let shade: UInt32 = 1 << 17
    static let initializeFraction: UInt32 = 1 << 18
    static let logicSource: UInt32 = 1 << 19
    static let shadeContinue: UInt32 = 1 << 20
    static let colorAuxiliary: UInt32 = 1 << 21
    static let lineStippleOpaque: UInt32 = 1 << 22
    static let zOpaque: UInt32 = 1 << 23
    static let zContinue: UInt32 = 1 << 24
    static let leftToRightPolygon: UInt32 = 1 << 25
}

extension LightEntryGraphics {
    /// One screen mask of aux2: an inclusive rectangle in screen
    /// coordinates, whether drawing happens inside it, and the set of
    /// clip-ID values (one bit each) a pixel may have.
    struct ScreenMask {
        var left: Int, right: Int, top: Int, bottom: Int
        var drawsInside: Bool
        var clipIdentifierSet: UInt8
    }

    /// Everything a pixel write depends on, decoded once per command.
    struct PixelPipeline {
        var planes: Int
        var logicOperation: UInt32
        var writeMask: UInt8
        var offsetX: Int, offsetY: Int
        /// Mask 0 is the window/scissor boundary; masks 1–3 describe visibility.
        var windowMask: ScreenMask?
        var masks: [ScreenMask]
        var colorCompareFlags: UInt32
        /// aux1 DOUBLEBUF: the eight pixel planes hold two four-bit buffers,
        /// buffer 0 in the low and buffer 1 in the high nibble. DBLDST0 and
        /// DBLDST1 choose the buffers drawn, DBLSRC the one read.
        var isDoubleBuffered: Bool
        var drawsBufferZero: Bool, drawsBufferOne: Bool
        var readsBufferOne: Bool
        /// RGB pixels of a double-buffered window are 1 red, 2 green and
        /// 1 blue bit instead of 3-2-3.
        var usesFourBitColor: Bool
    }

    var auxiliaryTwo: UInt32 { configurationRegisterValues[0x18 >> 2] }
    var drawsOverlay: Bool { (auxiliaryTwo >> 29) & 3 == 2 }

    func makePixelPipeline() -> PixelPipeline {
        let aux2 = auxiliaryTwo
        let window = configurationRegisterValues[0x6c >> 2]
        var windowMask: ScreenMask?
        var masks = [ScreenMask]()
        if aux2 & 0xf != 0 {
            // smask1 lives on page 0, smask2-4 on page 1; x is right#left,
            // y is bottom#top.
            let registers: [(UInt32, UInt32)] = [
                (drawingRegisterValues[0x7c >> 2], drawingRegisterValues[0x80 >> 2]),
                (configurationRegisterValues[0], configurationRegisterValues[1]),
                (configurationRegisterValues[2], configurationRegisterValues[3]),
                (configurationRegisterValues[4], configurationRegisterValues[5])
            ]
            for index in 0..<4 where aux2 & (1 << UInt32(index)) != 0 {
                let (x, y) = registers[index]
                let mask = ScreenMask(left: Int(x & 0xffff), right: Int(x >> 16), top: Int(y & 0xffff), bottom: Int(y >> 16),
                                      drawsInside: aux2 & (0x10 << UInt32(index)) != 0,
                                      clipIdentifierSet: UInt8((aux2 >> UInt32(8 + 4 * index)) & 0xf))
                if index == 0 { windowMask = mask } else { masks.append(mask) }
            }
        }
        let aux1 = drawingRegisterValues[1]
        let planes = Int((aux2 >> 29) & 3)
        return PixelPipeline(planes: planes, logicOperation: commandRegister >> 28,
                             writeMask: UInt8(truncatingIfNeeded: drawingRegisterValues[0x78 >> 2]),
                             offsetX: Int(window >> 16) - 0x800, offsetY: Int(window & 0xffff) - 0x800,
                             windowMask: windowMask, masks: masks,
                             colorCompareFlags: commandRegister & REXCommand.colorCompare != 0 ? (aux1 >> 6) & 7 : 0,
                             isDoubleBuffered: planes == 1 && aux1 & 0x20 != 0,
                             drawsBufferZero: aux1 & 0x04 != 0, drawsBufferOne: aux1 & 0x08 != 0,
                             readsBufferOne: aux1 & 0x10 != 0, usesFourBitColor: planes == 1 && aux1 & 0x20 != 0)
    }

    static func applyLogicOperation(_ operation: UInt32, source: UInt8, destination: UInt8) -> UInt8 {
        switch operation {
        case 0: return 0
        case 1: return source & destination
        case 2: return source & ~destination
        case 3: return source
        case 4: return ~source & destination
        case 5: return destination
        case 6: return source ^ destination
        case 7: return source | destination
        case 8: return ~(source | destination)
        case 9: return ~(source ^ destination)
        case 10: return ~destination
        case 11: return source | ~destination
        case 12: return ~source
        case 13: return ~source | destination
        case 14: return ~(source & destination)
        default: return 0xff
        }
    }

    /// Stores a colour index straight into the pixel (or selected overlay) planes.
    func plot(_ x: Int, _ y: Int, _ colorIndex: UInt8) {
        guard x >= 0 && x < LightEntryGraphics.screenWidth && y >= 0 && y < LightEntryGraphics.screenHeight else { return }
        let index = y * LightEntryGraphics.screenWidth + x
        switch (auxiliaryTwo >> 29) & 3 {
        case 2: overlayBuffer[index] = colorIndex & 3
        case 3: clipIdentifierBuffer[index] = colorIndex & 3
        default: frameBufferStorage[index] = colorIndex
        }
    }

    func pixel(_ x: Int, _ y: Int) -> UInt8 {
        guard x >= 0 && x < LightEntryGraphics.screenWidth && y >= 0 && y < LightEntryGraphics.screenHeight else { return 0 }
        let index = y * LightEntryGraphics.screenWidth + x
        switch (auxiliaryTwo >> 29) & 3 {
        case 2: return overlayBuffer[index]
        case 3: return clipIdentifierBuffer[index]
        default: return frameBufferStorage[index]
        }
    }

    @inline(__always)
    func readPlanes(_ pipeline: PixelPipeline, _ x: Int, _ y: Int) -> UInt8 {
        let screenX = x + pipeline.offsetX, screenY = y + pipeline.offsetY
        guard screenX >= 0 && screenX < LightEntryGraphics.screenWidth && screenY >= 0 && screenY < LightEntryGraphics.screenHeight else { return 0 }
        let index = screenY * LightEntryGraphics.screenWidth + screenX
        switch pipeline.planes {
        case 1:
            guard pipeline.isDoubleBuffered else { return frameBufferStorage[index] }
            return pipeline.readsBufferOne ? frameBufferStorage[index] >> 4 : frameBufferStorage[index] & 0x0f
        case 2: return overlayBuffer[index]
        case 3: return clipIdentifierBuffer[index]
        default: return 0
        }
    }

    @inline(__always)
    func writePlanes(_ pipeline: PixelPipeline, _ x: Int, _ y: Int, _ source: UInt8) {
        let screenX = x + pipeline.offsetX, screenY = y + pipeline.offsetY
        guard screenX >= 0 && screenX < LightEntryGraphics.screenWidth && screenY >= 0 && screenY < LightEntryGraphics.screenHeight else { return }
        let index = screenY * LightEntryGraphics.screenWidth + screenX
        if let mask = pipeline.windowMask {
            let inside = screenX >= mask.left && screenX <= mask.right && screenY >= mask.top && screenY <= mask.bottom
            let clipIdentifierBit = UInt8(1) << clipIdentifierBuffer[index]
            guard inside == mask.drawsInside && mask.clipIdentifierSet & clipIdentifierBit != 0 else { return }
        }
        if !pipeline.masks.isEmpty {
            let clipIdentifierBit = UInt8(1) << clipIdentifierBuffer[index]
            let complementsVisibility = pipeline.masks.allSatisfy { !$0.drawsInside }
            var passes = complementsVisibility
            for mask in pipeline.masks {
                let inside = screenX >= mask.left && screenX <= mask.right && screenY >= mask.top && screenY <= mask.bottom
                let matches = inside == mask.drawsInside && mask.clipIdentifierSet & clipIdentifierBit != 0
                if complementsVisibility {
                    if !matches { passes = false; break }
                } else if matches { passes = true; break }
            }
            guard passes else { return }
        }
        if pipeline.isDoubleBuffered {
            var pixel = frameBufferStorage[index]
            let mask = pipeline.writeMask & 0x0f
            if pipeline.drawsBufferZero {
                let destination = pixel & 0x0f
                let combined = LightEntryGraphics.applyLogicOperation(pipeline.logicOperation, source: source & 0x0f, destination: destination)
                pixel = (pixel & 0xf0) | (destination & ~mask) | (combined & mask)
            }
            if pipeline.drawsBufferOne {
                let destination = pixel >> 4
                let combined = LightEntryGraphics.applyLogicOperation(pipeline.logicOperation, source: source & 0x0f, destination: destination)
                pixel = (pixel & 0x0f) | ((destination & ~mask) | (combined & mask)) << 4
            }
            frameBufferStorage[index] = pixel
            return
        }
        let destination: UInt8
        switch pipeline.planes {
        case 1: destination = frameBufferStorage[index]
        case 2: destination = overlayBuffer[index]
        case 3: destination = clipIdentifierBuffer[index]
        default: return
        }
        if pipeline.colorCompareFlags != 0 {
            // aux1 bit 6 less than, bit 7 equal, bit 8 greater than: the
            // source against what is on the screen (REX revision 1).
            let relation: UInt32 = source < destination ? 1 : (source == destination ? 2 : 4)
            guard pipeline.colorCompareFlags & relation != 0 else { return }
        }
        let combined = LightEntryGraphics.applyLogicOperation(pipeline.logicOperation, source: source, destination: destination)
        let value = (destination & ~pipeline.writeMask) | (combined & pipeline.writeMask)
        switch pipeline.planes {
        case 1: frameBufferStorage[index] = value
        case 2: overlayBuffer[index] = value & 3
        default: clipIdentifierBuffer[index] = value & 3
        }
    }

    // MARK: Commands

    /// GIO byte enables accompany an aligned host word. In QUADMODE an
    /// inactive lane advances the raster position without changing a pixel.
    func writeDMAWord(_ value: UInt32, byteLaneMask: UInt8) -> Bool {
        if tracesRegisterAccess {
            FileHandle.standardError.write("lg1 DMA 0x\(String(value, radix: 16)) mask 0x\(String(byteLaneMask, radix: 16))\n".data(using: .utf8)!)
        }
        drawingRegisterValues[0x70 >> 2] = value
        executeCommand(hostByteLaneMask: byteLaneMask)
        return true
    }

    func executeCommand(hostByteLaneMask: UInt8 = 0xf) {
        let command = commandRegister
        frameBufferLock.lock()
        defer { frameBufferLock.unlock() }
        if command & REXCommand.xyContinue == 0 {
            currentXFixedPoint = Int(xStartFixedPoint)
            currentYFixedPoint = Int(yStartFixedPoint)
        }
        if command & REXCommand.shadeContinue == 0 {
            for component in 0..<3 { currentColorFixedPoint[component] = Int(colorFixedPoint[component]) }
        }
        if command & REXCommand.zContinue == 0 { zPatternBitIndex = 0 }
        if command & REXCommand.lineStippleContinue == 0 { lineStippleBitIndex = lineStippleRestartIndex }
        switch command & 7 {
        case REXCommand.draw:
            noteExecutedCommand(command)
            if command & (REXCommand.block | REXCommand.quadMode | REXCommand.colorAuxiliary) == 0 {
                drawLine(command)
            } else {
                drawSpans(command, loadsPixels: false, hostByteLaneMask: hostByteLaneMask)
            }
            generation &+= 1
        case REXCommand.loadPixels:
            noteExecutedCommand(command)
            drawSpans(command, loadsPixels: true)
        case REXCommand.saveLineStipple:
            // "next <== working lspat regs": later commands restart the
            // stipple from where it stands now.
            noteExecutedCommand(command)
            lineStippleRestartIndex = lineStippleBitIndex
        case 0:
            break
        default:
            // Antialiased line and point opcodes (4-6) are not modelled.
            noteExecutedCommand(command)
        }
    }

    static func signExtend(_ value: UInt32, bits: UInt32) -> Int {
        let shift = 32 - bits
        return Int(Int32(bitPattern: value << shift) >> Int32(shift))
    }

    /// The line stipple bit for the next pixel. lsmode holds the pattern
    /// length minus 17 in bits 16-19 and a repeat factor in bits 8-15 (the
    /// X server's dashed lines write (length - 17) << 16 | 0x101); the
    /// pattern is used from bit 31 down.
    @inline(__always)
    func lineStippleBit(_ pattern: UInt32, _ mode: UInt32) -> Bool {
        let length = Int((mode >> 16) & 0xf) + 17
        let repeatFactor = max(1, Int((mode >> 8) & 0xff))
        return (pattern >> UInt32(31 - (lineStippleBitIndex / repeatFactor) % length)) & 1 != 0
    }

    /// Ordered dither thresholds in sixteenths, indexed by screen y and x.
    static let ditherMatrix: [Int] = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5]

    /// Reduces a 9.11 colour component (clamped to 0...255) to `levels`
    /// steps; `threshold` is the dither matrix entry or -1 for truncation.
    @inline(__always)
    static func quantize(_ component: Int, levels: Int, threshold: Int) -> Int {
        let clamped = max(0, min(255 << 11 | 0x7ff, component))
        // value * (levels - 1) / 255 with 11 fraction bits.
        let scaled = clamped * (levels - 1) / 255
        guard threshold >= 0 else { return min(levels - 1, (scaled + 0x400) >> 11) }
        return min(levels - 1, (scaled + (threshold << 7) + 0x40) >> 11)
    }

    /// The colour the shader produces for the pixel at this screen position,
    /// Packs 9.11 red, green and blue into an RGB pixel for the given screen
    /// position, the way the colour maps IRIX loads expect it: red in bits
    /// 5-7, blue in 3-4 and green in 0-2, or for the four-bit pixels of a
    /// double-buffered window red in bit 3, green in 1-2 and blue in bit 0.
    @inline(__always)
    func packRGB(_ red: Int, _ green: Int, _ blue: Int, dithers: Bool, _ pipeline: PixelPipeline, _ x: Int, _ y: Int) -> UInt8 {
        let threshold = dithers ? LightEntryGraphics.ditherMatrix[((y + pipeline.offsetY) & 3) << 2 | ((x + pipeline.offsetX) & 3)] : -1
        if pipeline.usesFourBitColor {
            return UInt8(LightEntryGraphics.quantize(red, levels: 2, threshold: threshold) << 3
                | LightEntryGraphics.quantize(green, levels: 4, threshold: threshold) << 1
                | LightEntryGraphics.quantize(blue, levels: 2, threshold: threshold))
        }
        return UInt8(LightEntryGraphics.quantize(red, levels: 8, threshold: threshold) << 5
            | LightEntryGraphics.quantize(blue, levels: 4, threshold: threshold) << 3
            | LightEntryGraphics.quantize(green, levels: 8, threshold: threshold))
    }

    @inline(__always)
    func nextShadedColor(_ command: UInt32, _ pipeline: PixelPipeline, _ x: Int, _ y: Int) -> UInt8 {
        let color: UInt8
        let dithers = command & REXCommand.dither != 0
        if command & REXCommand.rgbMode != 0 {
            color = packRGB(currentColorFixedPoint[0], currentColorFixedPoint[1], currentColorFixedPoint[2], dithers: dithers, pipeline, x, y)
        } else if dithers {
            // A colour index with a fraction dithers between neighbours.
            let threshold = LightEntryGraphics.ditherMatrix[((y + pipeline.offsetY) & 3) << 2 | ((x + pipeline.offsetX) & 3)]
            color = UInt8(truncatingIfNeeded: (max(0, currentColorFixedPoint[0]) + (threshold << 7) + 0x40) >> 11)
        } else {
            color = UInt8(truncatingIfNeeded: currentColorFixedPoint[0] >> 11)
        }
        if command & REXCommand.shade != 0 {
            for component in 0..<3 {
                currentColorFixedPoint[component] += LightEntryGraphics.signExtend(drawingRegisterValues[(0x50 >> 2) + component], bits: 21)
            }
        }
        return color
    }

    /// Spans, blocks, pattern words and host pixel transfers.
    func drawSpans(_ command: UInt32, loadsPixels: Bool, hostByteLaneMask: UInt8 = 0xf) {
        let pipeline = makePixelPipeline()
        let isBlock = command & REXCommand.block != 0
        let isQuad = command & REXCommand.quadMode != 0
        let stopsOnX = command & REXCommand.stopOnX != 0
        let stopsOnY = command & REXCommand.stopOnY != 0
        let usesZPattern = !loadsPixels && command & REXCommand.enableZPattern != 0
        let usesLineStipple = !loadsPixels && command & REXCommand.enableLineStipple != 0
        let usesHostColor = command & REXCommand.colorAuxiliary != 0
        let copiesScreen = command & REXCommand.logicSource != 0
        // LRQPOLY spans have ordered left/right edges. A subpixel polygon
        // can have an integer left edge beyond the right edge: it is empty,
        // not a request to draw backwards (__subtri_rgb in the IRIX GL).
        let isPolygon = !loadsPixels && !isBlock && isQuad && command & REXCommand.leftToRightPolygon != 0
        let xDirection = isPolygon || xStart <= xEnd ? 1 : -1
        let yDirection = yStart <= yEnd ? 1 : -1
        let move = drawingRegisterValues[0x34 >> 2]
        let moveX = Int(Int16(truncatingIfNeeded: move >> 16)), moveY = Int(Int16(truncatingIfNeeded: move))
        let zPattern = drawingRegisterValues[0x60 >> 2], lineStipple = drawingRegisterValues[0x64 >> 2]
        let lineStippleMode = drawingRegisterValues[0x68 >> 2]
        let hostWord = drawingRegisterValues[0x70 >> 2]
        let pixelsPerHostWord = isQuad ? 4 : 1

        var unitLength: Int
        if usesZPattern || usesLineStipple {
            unitLength = command & REXCommand.length32 != 0 ? 32 : (stopsOnX ? Int.max : 16)
        } else if stopsOnX {
            unitLength = command & REXCommand.length32 != 0 ? 32 : Int.max
        } else {
            unitLength = pixelsPerHostWord
        }
        // Only a plain STOPONX|STOPONY block keeps going over the rows.
        let fillsBlock = isBlock && stopsOnX && stopsOnY && unitLength == Int.max

        var x = currentXFixedPoint >> 15, y = currentYFixedPoint >> 15
        var count = 0
        var loaded: UInt32 = 0
        if (xEnd - x) * xDirection < 0 {
            // Already past the end of the row.
            if isBlock { x = xSave; y += yDirection } else { unitLength = 0 }
        }
        while count < unitLength {
            if isBlock && stopsOnY && (yEnd - y) * yDirection < 0 { break }
            if loadsPixels {
                loaded |= UInt32(readPlanes(pipeline, x, y)) << UInt32(24 - (count % 4) * 8)
            } else {
                var draws = true
                var usesBackground = false
                if usesZPattern {
                    if (zPattern >> UInt32(31 - zPatternBitIndex % 32)) & 1 == 0 {
                        if command & REXCommand.zOpaque != 0 { usesBackground = true } else { draws = false }
                    }
                    zPatternBitIndex += 1
                }
                if usesLineStipple {
                    if !lineStippleBit(lineStipple, lineStippleMode) {
                        if command & REXCommand.lineStippleOpaque != 0 { usesBackground = true } else { draws = false }
                    }
                    lineStippleBitIndex += 1
                }
                let source: UInt8
                if usesHostColor {
                    if isQuad {
                        source = UInt8(truncatingIfNeeded: hostWord >> UInt32(24 - (count % 4) * 8))
                    } else if command & REXCommand.rgbMode != 0 {
                        // lrectwrite: one packed pixel per word, red in the low byte.
                        source = packRGB(Int(hostWord & 0xff) << 11, Int((hostWord >> 8) & 0xff) << 11, Int((hostWord >> 16) & 0xff) << 11,
                                         dithers: command & REXCommand.dither != 0, pipeline, x, y)
                    } else {
                        source = UInt8(truncatingIfNeeded: hostWord)
                    }
                } else if copiesScreen {
                    source = readPlanes(pipeline, x + moveX, y + moveY)
                } else {
                    source = nextShadedColor(command, pipeline, x, y)
                }
                if draws && (!usesHostColor || !isQuad || hostByteLaneMask & (8 >> (count % 4)) != 0) {
                    writePlanes(pipeline, x, y, usesBackground ? backgroundColorIndex : source)
                }
            }
            count += 1
            x += xDirection
            if (xEnd - x) * xDirection < 0 {
                guard isBlock else { break }
                x = xSave
                y += yDirection
                zPatternBitIndex = 0
                lineStippleBitIndex = 0
                guard fillsBlock else { break }
            }
        }
        if loadsPixels { drawingRegisterValues[0x70 >> 2] = loaded }
        currentXFixedPoint = x << 15
        currentYFixedPoint = y << 15
    }

    /// A one-pixel-wide line: one step along the major axis per pixel, the
    /// minor coordinate advancing by the signed 1.15 minor slope.
    func drawLine(_ command: UInt32) {
        let pipeline = makePixelPipeline()
        let isXMajor = command & REXCommand.xMajor != 0
        let slope = LightEntryGraphics.signExtend(drawingRegisterValues[0x30 >> 2], bits: 17)
        let usesLineStipple = command & REXCommand.enableLineStipple != 0
        let usesZPattern = command & REXCommand.enableZPattern != 0
        let zPattern = drawingRegisterValues[0x60 >> 2]
        let lineStipple = drawingRegisterValues[0x64 >> 2], lineStippleMode = drawingRegisterValues[0x68 >> 2]
        let advancesStippleOnLastPixel = command & REXCommand.lineStippleAdvanceLast != 0
        let runsToEnd = command & (isXMajor ? REXCommand.stopOnX : REXCommand.stopOnY) != 0
        let majorEnd = isXMajor ? xEnd : yEnd
        let majorDirection = (isXMajor ? xStart <= xEnd : yStart <= yEnd) ? 1 : -1
        var major = (isXMajor ? currentXFixedPoint : currentYFixedPoint) >> 15
        var minor = isXMajor ? currentYFixedPoint : currentXFixedPoint
        var remaining = runsToEnd ? min((majorEnd - major) * majorDirection + 1, 4096) : 1
        while remaining > 0 {
            var draws = true
            var usesBackground = false
            if usesZPattern {
                if (zPattern >> UInt32(31 - zPatternBitIndex % 32)) & 1 == 0 {
                    if command & REXCommand.zOpaque != 0 { usesBackground = true } else { draws = false }
                }
                zPatternBitIndex += 1
            }
            if usesLineStipple {
                if !lineStippleBit(lineStipple, lineStippleMode) {
                    if command & REXCommand.lineStippleOpaque != 0 { usesBackground = true } else { draws = false }
                }
                // Without LSADVLAST the last pixel leaves the stipple where
                // it is, so the next segment of a polyline starts on it.
                if advancesStippleOnLastPixel || remaining > 1 { lineStippleBitIndex += 1 }
            }
            let x = isXMajor ? major : minor >> 15, y = isXMajor ? minor >> 15 : major
            let source = nextShadedColor(command, pipeline, x, y)
            if draws {
                writePlanes(pipeline, x, y, usesBackground ? backgroundColorIndex : source)
            }
            major += majorDirection
            minor += slope
            remaining -= 1
        }
        if isXMajor {
            currentXFixedPoint = major << 15; currentYFixedPoint = minor
        } else {
            currentYFixedPoint = major << 15; currentXFixedPoint = minor
        }
    }
}
