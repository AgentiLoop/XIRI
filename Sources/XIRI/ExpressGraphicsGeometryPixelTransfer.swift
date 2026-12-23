// ExpressGraphicsGeometryPixelTransfer.swift
// Pixel rectangles of graphics programs: through the FIFO, by graphics DMA in
// both directions, through the readback mailbox, and copies on the screen.
// Formats and row orders: techomancer/gr2 HQ2.h ("Readback and pixel
// transfers", "FIFO pixel writes"; BSD-3-Clause, facts only) and IRIX 5.3's
// libGLcore; IRIS GL's settings from its libgl and SGI's manual page
// pixmode(3G). The library itself shifts, turns and unpacks what is not one
// of the board's packings. Not modelled: volumes, CMYK and warped rectangles
// (0x0be...0x0cc, 0x0d2, 0x0d6...0x0da), which only calls SGI never
// documented (gl_misc, pixmodef) can ask for.

extension ExpressGraphicsGeometryCommandInterpreter {
    struct PixelDMAWrite: Codable {
        let x: Int, y: Int, width: Int, height: Int, wordsPerRow: Int
        let pixelsPerWord: Int
        /// 0x0b8 sends the bottom row first and repeats each pixel.
        let bottomRowFirst: Bool, zoomX: Int, zoomY: Int
        var receivedWordCount = 0
    }

    /// 0x0a7: 0 one pixel a word, 1 two, 2 four, 3 thirty-two, the first in
    /// the most significant bits. nil for any other value.
    private var packedPixelsPerWord: Int? {
        switch context.keptStateWords[0x0a7]?.first ?? 0 {
        case 0: return 1
        case 1: return 2
        case 2: return 4
        case 3: return 32
        default: return nil
        }
    }

    /// 0x0a8, IRIS GL's PM_OFFSET: how many pixels of a row's first word to
    /// leave out. The library names the first byte, or for one-bit pixels
    /// the first bit, of 31 for the leftmost.
    private var skippedPixelCount: Int {
        let place = Int((context.keptStateWords[0x0a8]?.first ?? 0) & 31), pixelsPerWord = packedPixelsPerWord ?? 1
        return pixelsPerWord == 32 ? (context.keptStateWords[0x0a8] == nil ? 0 : 31 - place) : (place & 3) * pixelsPerWord / 4
    }

    private static func packedPixel(_ word: UInt32, slot: Int, pixelsPerWord: Int) -> UInt32 {
        guard pixelsPerWord > 1 else { return word }
        let bits = UInt32(32 / pixelsPerWord)
        return (word >> (32 - bits * UInt32(slot + 1))) & (1 << bits - 1)
    }

    /// 0x0aa and 0x0ab: what a pixel becomes by its lowest bit (PM_EXPAND).
    /// The library sends 0 and 1 to turn that off.
    private func expanded(_ pixel: UInt32) -> UInt32 {
        let clear = context.keptStateWords[0x0aa]?.first ?? 0, set = context.keptStateWords[0x0ab]?.first ?? 1
        return (clear, set) == (0, 1) ? pixel : pixel & 1 == 0 ? clear : set
    }

    /// 0x0a9 makes the pixels depths (PM_ZDATA), signed numbers of 24 bits.
    /// To those that come by DMA the board adds 0x0d1 (PM_ADD24), held at the
    /// limits. The library has already added it to colours and to depths it
    /// sends through the FIFO, although it sends 0x0d1 for them, too.
    private func depth(ofPixel pixel: UInt32, addsOffset: Bool) -> ExpressGraphicsDepthPlane {
        let added = addsOffset ? Int32(bitPattern: context.keptStateWords[0x0d1]?.first ?? 0) : 0
        let sum = Int(Int32(bitPattern: pixel << 8) >> 8) + Int(Int32(bitPattern: UInt32(bitPattern: added) << 8) >> 8)
        return ExpressGraphicsDepthPlane(depth: Float(min(0x7f_ffff, max(-0x80_0000, sum))))
    }

    private var pixelsAreDepths: Bool { (context.keptStateWords[0x0a9]?.first ?? 0) != 0 }

    /// One pixel of a rectangle from memory, on a row of the screen.
    private func drawPixelRun(y: Int, fromX: Int, toX: Int, pixel: UInt32, arrivesByDMA: Bool,
                              frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let pixel = expanded(pixel)
        guard pixelsAreDepths else {
            drawRun(y: y, fromX: fromX, toX: toX, color: color(ofPixel: pixel), content: .colorRectangle, frameBuffer: &frameBuffer)
            return
        }
        // Without the Z option there is nowhere to put them.
        guard hasDepthPlanes else { return }
        drawRun(y: y, fromX: fromX, toX: toX, color: .zero, depth: depth(ofPixel: pixel, addsOffset: arrivesByDMA), content: .depthRectangle,
                frameBuffer: &frameBuffer)
    }

    /// Alpha, blue, green and red from the top byte down, or a colour index.
    private func color(ofPixel pixel: UInt32) -> SIMD4<Float> {
        if context.isColorIndexVisual { return SIMD4(Float(pixel & 0xfff), 0, 0, 1) }
        func byte(_ shift: UInt32) -> Float { Float((pixel >> shift) & 0xff) / 255 }
        return SIMD4(byte(0), byte(8), byte(16), byte(24))
    }

    private func zoom(_ index: Int) -> Int {
        guard let words = context.keptStateWords[0x0bb], index < words.count else { return 1 }
        return max(1, min(Self.pixel(Float(bitPattern: words[index])), 64))
    }

    // MARK: Memory to screen

    mutating func startPixelDMAWrite(words: [ReceivedWord], isZoomed: Bool) -> Bool {
        let width = words[2].integer, height = words[3].integer, wordsPerRow = words[4].integer
        guard pixelDMAWrite == nil, let pixelsPerWord = packedPixelsPerWord,
              (1...ExpressGraphicsFrameBuffer.width).contains(width), (1...ExpressGraphicsFrameBuffer.height).contains(height),
              wordsPerRow * pixelsPerWord >= width, wordsPerRow <= ExpressGraphicsFrameBuffer.width + 4,
              words[5].value == 0, words[6].value == 0 else { return false }
        pixelDMAWrite = PixelDMAWrite(x: words[0].integer, y: words[1].integer, width: width, height: height,
                                      wordsPerRow: wordsPerRow, pixelsPerWord: pixelsPerWord, bottomRowFirst: isZoomed,
                                      zoomX: isZoomed ? zoom(1) : 1, zoomY: isZoomed ? zoom(2) : 1)
        return true
    }

    /// nil without a transfer; true only after its last word. The kernel
    /// sends the rows of 0x0b5 from the top one down.
    mutating func receiveDMAWord(_ word: UInt32, frameBuffer: inout ExpressGraphicsFrameBuffer) -> Bool? {
        guard var transfer = pixelDMAWrite else { return nil }
        let row = transfer.receivedWordCount / transfer.wordsPerRow
        let firstColumn = transfer.receivedWordCount % transfer.wordsPerRow * transfer.pixelsPerWord
        let bottom = context.windowOriginY + transfer.y
            + (transfer.bottomRowFirst ? row : transfer.height - 1 - row) * transfer.zoomY
        let columns = (firstColumn - skippedPixelCount)..<(firstColumn - skippedPixelCount + transfer.pixelsPerWord)
        for (slot, column) in columns.enumerated() where (0..<transfer.width).contains(column) {
            let left = context.windowOriginX + transfer.x + column * transfer.zoomX
            let pixel = Self.packedPixel(word, slot: slot, pixelsPerWord: transfer.pixelsPerWord)
            for y in bottom..<(bottom + transfer.zoomY) {
                drawPixelRun(y: y, fromX: left, toX: left + transfer.zoomX, pixel: pixel, arrivesByDMA: true, frameBuffer: &frameBuffer)
            }
        }
        transfer.receivedWordCount += 1
        let completed = transfer.receivedWordCount == transfer.height * transfer.wordsPerRow
        pixelDMAWrite = completed ? nil : transfer
        frameBuffer.noteChange()
        if completed {
            drawnPrimitiveCount += 1
            let left = context.windowOriginX + transfer.x, bottom = context.windowOriginY + transfer.y
            trackScreenBox(left: left, bottom: bottom, right: left + transfer.width * transfer.zoomX, top: bottom + transfer.height * transfer.zoomY)
        }
        return completed
    }

    /// 0x0b2: x; y, pixels, words, direction. Places the words sent since the
    /// last 0x0b1 or 0x0b3 as one row. The library repeats rows for the
    /// vertical zoom and leaves the horizontal one to the board.
    mutating func drawStagedPixels(words: [ReceivedWord], frameBuffer: inout ExpressGraphicsFrameBuffer) -> Bool {
        guard let pixelsPerWord = packedPixelsPerWord else { return false }
        let skipped = skippedPixelCount, zoomX = zoom(1)
        let count = min(max(words[2].integer, 0), max(0, stagedPixelWords.count * pixelsPerWord - skipped))
        let x = context.windowOriginX + words[0].integer, y = context.windowOriginY + words[1].integer
        let runsLeft = words[4].value != 0
        for index in 0..<count {
            // From left to right on the screen in either direction.
            let source = runsLeft ? count - 1 - index : index
            let pixel = Self.packedPixel(stagedPixelWords[(source + skipped) / pixelsPerWord], slot: (source + skipped) % pixelsPerWord,
                                         pixelsPerWord: pixelsPerWord)
            let left = runsLeft ? x - (source + 1) * zoomX + 1 : x + source * zoomX
            drawPixelRun(y: y, fromX: left, toX: left + zoomX, pixel: pixel, arrivesByDMA: false, frameBuffer: &frameBuffer)
        }
        let first = runsLeft ? x - count * zoomX + 1 : x
        trackScreenBox(left: first, bottom: y, right: first + count * zoomX, top: y + 1)
        frameBuffer.noteChange()
        drawnPrimitiveCount += 1
        return true
    }

    /// 0x0ba: 0; source y, destination y, height, source x, destination x,
    /// width. Reads the read buffer and draws each pixel zoomed. SGI's manual
    /// says that pixmode has no effect here on this board.
    mutating func copyPixels(words: [ReceivedWord], frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let width = min(max(words[6].integer, 0), ExpressGraphicsFrameBuffer.width)
        let height = min(max(words[3].integer, 0), ExpressGraphicsFrameBuffer.height)
        guard width > 0, height > 0 else { return }
        let pixels = readPixelWords(x: words[4].integer, y: words[1].integer, width: width, rowCount: height, wordsPerRow: width,
                                    pixelsPerWord: 1, topRowFirst: false, frameBuffer: frameBuffer)
        let zoomX = zoom(1), zoomY = zoom(2)
        for row in 0..<height {
            let bottom = context.windowOriginY + words[2].integer + row * zoomY
            for y in bottom..<(bottom + zoomY) {
                for column in 0..<width {
                    let left = context.windowOriginX + words[5].integer + column * zoomX
                    drawRun(y: y, fromX: left, toX: left + zoomX, color: color(ofPixel: pixels[row * width + column]),
                            content: .colorRectangle, frameBuffer: &frameBuffer)
                }
            }
        }
        let left = context.windowOriginX + words[5].integer, bottom = context.windowOriginY + words[2].integer
        trackScreenBox(left: left, bottom: bottom, right: left + width * zoomX, top: bottom + height * zoomY)
        frameBuffer.noteChange()
        drawnPrimitiveCount += 1
    }

    // MARK: Screen to memory

    /// 0x0ac: like 0x0b5, for the DMA data port to be read; the top row
    /// comes first. IRIS GL may leave the packing to the words of a row.
    mutating func startPixelDMARead(words: [ReceivedWord], frameBuffer: ExpressGraphicsFrameBuffer) -> Bool {
        let width = words[2].integer, height = words[3].integer, wordsPerRow = words[4].integer
        guard var pixelsPerWord = packedPixelsPerWord, (1...ExpressGraphicsFrameBuffer.width).contains(width),
              (1...ExpressGraphicsFrameBuffer.height).contains(height),
              (1...ExpressGraphicsFrameBuffer.width + 4).contains(wordsPerRow) else { return false }
        if pixelsPerWord == 1, wordsPerRow < width { pixelsPerWord = wordsPerRow * 2 >= width ? 2 : 4 }
        guard wordsPerRow * pixelsPerWord >= width else { return false }
        pixelWordsForDMARead = readPixelWords(x: words[0].integer, y: words[1].integer, width: width, rowCount: height,
                                              wordsPerRow: wordsPerRow, pixelsPerWord: pixelsPerWord, topRowFirst: true,
                                              frameBuffer: frameBuffer)
        nextPixelWordForDMARead = 0
        return true
    }

    mutating func nextDMAReadWord() -> (word: UInt32, isLastWord: Bool)? {
        guard nextPixelWordForDMARead < pixelWordsForDMARead.count else { return nil }
        let word = pixelWordsForDMARead[nextPixelWordForDMARead]
        nextPixelWordForDMARead += 1
        let isLastWord = nextPixelWordForDMARead == pixelWordsForDMARead.count
        if isLastWord { pixelWordsForDMARead.removeAll(); nextPixelWordForDMARead = 0 }
        return (word, isLastWord)
    }

    /// Command 0x0ad (HQ2.h READ_RECT): left x; bottom y, width, height,
    /// words a row, 0, 0, window relative. The words go to the mailbox,
    /// bottom row first. 0x0a7 says how many pixels share a word: 0 one,
    /// 1 two, 2 four, the first in the most significant bits. IRIS GL names
    /// one word a row whatever the width, so a row takes the words its
    /// pixels need when that is more. The read is not clipped to the window
    /// (interp and cedit take colours from other windows); a pixel off the
    /// screen reads zero. Rows the shared memory has no room for are left
    /// out. nil for an unknown packing.
    func readPixelRectangle(words: [ReceivedWord], frameBuffer: ExpressGraphicsFrameBuffer) -> [UInt32]? {
        guard let pixelsPerWord = packedPixelsPerWord else { return nil }
        let width = min(max(words[2].integer, 0), ExpressGraphicsFrameBuffer.width)
        let namedWordsPerRow = pixelsPerWord == 1 ? 0 : min(max(words[4].integer, 0), ExpressGraphicsFrameBuffer.width)
        let wordsPerRow = max(namedWordsPerRow, (width + pixelsPerWord - 1) / pixelsPerWord)
        guard wordsPerRow > 0 else { return [] }
        let mailboxRoom = Int(ExpressGraphics.sharedMemorySize) / 4 - Self.readbackMailboxSharedMemoryWord
        let rowCount = min(max(words[3].integer, 0), mailboxRoom / wordsPerRow)
        return readPixelWords(x: words[0].integer, y: words[1].integer, width: width, rowCount: rowCount, wordsPerRow: wordsPerRow,
                              pixelsPerWord: pixelsPerWord, topRowFirst: false, frameBuffer: frameBuffer)
    }

    /// Window relative; pixels off the screen read zero.
    private func readPixelWords(x: Int, y: Int, width: Int, rowCount: Int, wordsPerRow: Int, pixelsPerWord: Int, topRowFirst: Bool,
                                frameBuffer: ExpressGraphicsFrameBuffer) -> [UInt32] {
        let bitsPerPixel = UInt32(32 / pixelsPerWord)
        // IRIS GL's zsource, or OpenGL's depth and stencil reads.
        let readsDepth = hasDepthPlanes && (context.readsDepthPlanes || context.keptStateWords[0x10a]?.first == 2)
        var readWords = [UInt32](repeating: 0, count: rowCount * wordsPerRow)
        for row in 0..<rowCount {
            let screenY = context.windowOriginY + y + (topRowFirst ? rowCount - 1 - row : row)
            guard screenY >= 0, screenY < ExpressGraphicsFrameBuffer.height else { continue }
            for column in 0..<width {
                let screenX = context.windowOriginX + x + column
                guard screenX >= 0, screenX < ExpressGraphicsFrameBuffer.width else { continue }
                let value = readsDepth ? frameBuffer.depthWord(x: screenX, y: screenY) & 0xff_ffff
                    : readPixelValue(ofFrameBufferWord: frameBuffer.pixelWord(x: screenX, y: screenY))
                let keptBits = bitsPerPixel == 32 ? value : value & (1 << bitsPerPixel - 1)
                readWords[row * wordsPerRow + column / pixelsPerWord]
                    |= keptBits << (32 - bitsPerPixel * UInt32(column % pixelsPerWord + 1))
            }
        }
        return readWords
    }
}
