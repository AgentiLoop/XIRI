// LightEntryGraphicsScanout.swift
// Turns the LG1 planes into the picture the monitor shows: the VC1's
// display-ID tables choose a colour map bank per run of pixels, the overlay
// planes and the hardware cursor go on top.
//
// VC1 register addresses are those of IRIX <sys/lg1hw.h>: DID_EP 0x40 (frame
// table), DID_END_EP 0x42, AUXVIDEO_MAP 0x62, CUR_EP 0x20 (glyph), CUR_XL
// 0x22, CUR_YL 0x24, CUR_MODE 0x26; the cursor position is biased by
// CURSOR_XOFF 140 and CURSOR_YOFF 39. System control: bit 2 enables the
// chip's video output, bit 4 the cursor function and bit 5 its display.

import Foundation

extension LightEntryGraphics {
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
        // The Bt479 pixel mask gates the low eight address bits of every
        // lookup; the X server blanks the screen by clearing it.
        let pixelMask = Int(colorMapPixelMask)
        func lookUp(_ address: Int) -> UInt32 { 0xff00_0000 | paletteStorage[(address & 0x300) | (address & pixelMask)] }
        // NetBSD sgimips/gio/lightreg.h: VC1 system-control bit 2 enables video.
        guard videoControllerSystemControl & 0x04 != 0 else { return pixels }
        for y in 0..<Self.screenHeight {
            let line = displayTable + y * 2
            let lineTable = ramWord(line)
            let count = line < displayTableEnd ? min(ramWord(lineTable), Self.screenWidth) : 0
            var entry = 0
            var mode = 0
            var lastRunStart = -1
            for x in 0..<Self.screenWidth {
                while entry < count {
                    // A line table is a count and that many (x << 5 | mode)
                    // runs. Unused slots are zero, so a run that does not
                    // start further right than the one before ends the line.
                    let run = ramWord(lineTable + 2 + entry * 2)
                    guard run >> 5 > lastRunStart else { entry = count; break }
                    guard run >> 5 <= x else { break }
                    lastRunStart = run >> 5
                    let modeAddress = (run & 31) * 2
                    mode = Int(modes[modeAddress]) << 8 | Int(modes[modeAddress + 1])
                    entry += 1
                }
                // Display mode, low byte: bits 2-3 are the two high colour
                // map address bits. Bit 0 selects four-bit pixels (double
                // buffering): bit 1 then picks the high or low nibble and
                // bits 4-7 are the middle of the address. The IRIX kernel's
                // retrace handler swaps buffers by toggling bit 1.
                let bank = (mode >> 2) & 3
                var index = Int(frameBufferStorage[y * Self.screenWidth + x])
                if mode & 1 != 0 { index = (mode & 0xf0) | (mode & 2 != 0 ? index >> 4 : index & 0x0f) }
                pixels[y * Self.screenWidth + x] = lookUp(bank * 256 + index)
                let overlay = Int(overlayBuffer[y * Self.screenWidth + x])
                if overlay != 0 {
                    // Captured AUXVIDEO_MAP=0x31 selects menu entries 0x311...0x313.
                    let base = (Int(registers[0x62]) << 4) & 0x3ff
                    pixels[y * Self.screenWidth + x] = lookUp(base + overlay)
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
                let index = Int(low | high << 1)
                if index != 0 {
                    pixels[(top + row) * Self.screenWidth + left + column] = lookUp(cursorPaletteBase + index)
                }
            }
        }
        return pixels
    }
}
