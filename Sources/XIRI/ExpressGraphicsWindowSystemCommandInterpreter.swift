// ExpressGraphicsWindowSystemCommandInterpreter.swift
// The two-dimensional drawing commands the IRIX X server's GR2 driver sends
// through the command FIFO once the system's own microcode runs. On the board
// each FIFO word index is an entry point of that microcode and the geometry
// and raster engines do the work; here every command is carried out directly
// on the frame buffer.
// Command numbers, argument lists, record sizes, padding conventions, plane
// selection and pixel packing: techomancer/gr2 HQ2.h ("Xsgi 2D tokens") and
// techomancer/iris iris-gr2 hq2.rs and re3.rs (both BSD-3-Clause). Facts only,
// no code copied. Those references describe IRIX 6.5 and mark several details
// as inferred; IRIX 5.3 was seen here to use the same numbers for the commands
// it sends first (300, 304, 309, 331, 332, 490). Not validated on Indigo
// hardware. Clipped and dashed lines, the points of short lists, and how lines
// step were read from IRIX 5.3's own driver, /usr/lib/X11/dyDDX/gr2.so.
// Coordinates are the window system's: y counts down from the top scanline,
// boxes exclude their right and bottom edge.

struct ExpressGraphicsWindowSystemCommandInterpreter {
    enum Command: UInt32, Codable {
        case beginDrawing = 300
        case lineSegmentsWithoutLastPoint = 301
        case connectedLines = 302
        /// Up to seven points, and those of arcs.
        case fewPoints = 303
        case solidRectangles = 304
        case solidSpans = 305
        /// The visible part of a line the driver has clipped itself: first x
        /// and y, error term, the whole line's distances, number of pixels.
        case clippedLines = 307
        case auxiliaryPlaneWriteMask = 309
        case colorForClearBits = 311
        case colorForSetBits = 312
        case opaqueStippleFlag = 313
        case tileSetup = 314
        case tileDataSixtyFourWords = 315
        case tileDataThirtyTwoWords = 316
        case tileDataSixteenWords = 317
        case tileDataEightWords = 318
        case stippledBoxPowerOfTwoWidth = 319
        case stippledBox = 320
        case tiledBox = 321
        case tiledBoxPartialWordWidth = 322
        case glyphEightWords = 323
        case glyphSixteenWords = 324
        case glyphThirtyTwoWords = 325
        case glyphSixtyFourWords = 326
        /// Sent by the kernel for the X server: pixel rows follow through the
        /// command engine's DMA data port, not the FIFO.
        case writePixelsByDMA = 327
        case lineMode = 328
        case lineClipBox = 330
        case planeGroupMode = 331
        case rasterOperation = 332
        case clippingIdentifierWrite = 336
        case imageFormat = 337
        /// Sent by the kernel: the pixel rows are then read from the DMA data port.
        case readPixelsByDMA = 338
        case copyRectangle = 340
        case synchronize = 341
        case drawImage = 342
        case drawSmallImage = 343
        case readImage = 344
        case lineSegments = 345
        case stippledSpans = 346
        case stippledSpansFullWordPattern = 347
        case stippledRectangle = 348
        case monochromeImageFourWords = 349
        case monochromeImageEightWords = 350
        case monochromeImageSixteenWords = 351
        case monochromeImageThirtyTwoWords = 352
        case points = 353
        /// Sixteen pixels of dashes, the first in the least significant bit,
        /// then both end points; the last point is not drawn.
        case dashedLines = 354
        /// 301 and 345 on boards with more geometry engines.
        case lineSegmentsWithoutLastPointAlternate = 355
        case lineSegmentsAlternate = 356
        case connectedLinesAlternate = 357
        case endPrimitive = 490

        enum Shape {
            /// The command word and a fixed number of data words.
            case fixed(totalWordCount: Int)
            /// Records of this many data words until the next command word.
            case recordStream(recordWordCount: Int)
            /// Every word, the command word included, is a tile word.
            case tileData
            /// Six header words, then pixel rows, then padding.
            case image
        }

        var shape: Shape {
            switch self {
            case .beginDrawing, .auxiliaryPlaneWriteMask, .colorForClearBits, .colorForSetBits, .opaqueStippleFlag,
                 .lineMode, .planeGroupMode, .clippingIdentifierWrite, .synchronize, .endPrimitive:
                return .fixed(totalWordCount: 1)
            case .imageFormat: return .fixed(totalWordCount: 2)
            case .rasterOperation, .lineClipBox: return .fixed(totalWordCount: 4)
            case .tileSetup, .readImage: return .fixed(totalWordCount: 5)
            case .stippledBoxPowerOfTwoWidth, .stippledBox, .stippledRectangle, .tiledBox, .tiledBoxPartialWordWidth:
                return .fixed(totalWordCount: 7)
            case .copyRectangle: return .fixed(totalWordCount: 8)
            case .readPixelsByDMA: return .fixed(totalWordCount: 7)
            case .monochromeImageFourWords: return .fixed(totalWordCount: 4 + 4)
            case .monochromeImageEightWords: return .fixed(totalWordCount: 4 + 8)
            case .monochromeImageSixteenWords: return .fixed(totalWordCount: 4 + 16)
            case .monochromeImageThirtyTwoWords: return .fixed(totalWordCount: 4 + 32)
            case .glyphEightWords: return .fixed(totalWordCount: 4 + 8)
            case .glyphSixteenWords: return .fixed(totalWordCount: 4 + 16)
            case .glyphThirtyTwoWords: return .fixed(totalWordCount: 4 + 32)
            case .glyphSixtyFourWords: return .fixed(totalWordCount: 4 + 64)
            case .solidRectangles, .lineSegmentsWithoutLastPoint, .lineSegments, .lineSegmentsWithoutLastPointAlternate,
                 .lineSegmentsAlternate, .stippledSpans, .stippledSpansFullWordPattern:
                return .recordStream(recordWordCount: 4)
            case .dashedLines: return .recordStream(recordWordCount: 5)
            case .clippedLines: return .recordStream(recordWordCount: 6)
            case .solidSpans: return .recordStream(recordWordCount: 3)
            case .connectedLines, .connectedLinesAlternate, .points, .fewPoints: return .recordStream(recordWordCount: 2)
            case .tileDataSixtyFourWords, .tileDataThirtyTwoWords, .tileDataSixteenWords, .tileDataEightWords:
                return .tileData
            case .drawImage, .drawSmallImage, .writePixelsByDMA: return .image
            }
        }
    }

    enum Outcome {
        case notAWindowSystemCommand
        case accepted
        /// The word does not fit the documented sequence or limits.
        case rejected
        /// The X server now waits for finish flag 3.
        case completedSynchronization
        /// Words for shared memory from `imageReadbackSharedMemoryWord`,
        /// after which the X server waits for finish flag 3.
        case completedImageReadback(words: [UInt32])
        /// A pixel transfer by DMA with nothing to move; the kernel waits
        /// for finish flag 2.
        case completedPixelTransfer
    }

    enum DMAWordOutcome {
        case noTransferPending
        case accepted
        /// The last row arrived; the kernel waits for finish flag 2.
        case completedTransfer
    }

    /// Where a read image lands in the board's shared memory, in words.
    static let imageReadbackSharedMemoryWord = 0x6c00
    /// The driver pads record streams with coordinates just off the screen.
    static let paddingX = Int32(ExpressGraphicsFrameBuffer.width)
    static let paddingY = Int32(ExpressGraphicsFrameBuffer.height)
    /// A tile is at most 0x1300 words, padded to a multiple of eight.
    static let largestTileWordCount = 0x1308

    // MARK: Drawing state

    /// Low byte: 8 the four overlay planes, 0xb two overlay or the two popup
    /// planes, 2 twelve-bit colour in two buffers, anything else the pixel
    /// planes as they are.
    private(set) var planeGroupMode: UInt32 = 0
    private(set) var auxiliaryPlaneWriteMask: UInt32 = 0
    /// Pixel of solid fills, spans and lines.
    private(set) var foregroundPixel: UInt32 = 0
    private(set) var planeMask: UInt32 = 0
    /// X11 numbering.
    private(set) var rasterOperation: UInt32 = 3
    /// Bit 3 names the second buffer of a twelve-bit window.
    private(set) var rasterOperationFlag: UInt32 = 0
    /// Pixels for the set and clear bits of bitmaps and stipples.
    private(set) var colorForSetBits: UInt32 = 0
    private(set) var colorForClearBits: UInt32 = 0
    private(set) var stippleDrawsClearBits = false
    /// (identifier << 8) | 0xf000 sends fills to the clipping-ID planes; 0 is off.
    private(set) var clippingIdentifierWrite: UInt32 = 0
    /// 2 eight-bit pixels, four a word; 1 sixteen-bit, two a word; 0 one a word.
    private(set) var imagePixelFormat: UInt32 = 0
    /// Where a row's first pixel sits in its first word.
    private(set) var imageFirstPixelSlot: UInt32 = 0
    private(set) var lineMode: UInt32 = 0
    /// Inclusive.
    private(set) var lineClipLeftX = 0, lineClipRightX = ExpressGraphicsFrameBuffer.width - 1
    private(set) var lineClipTopY = 0, lineClipBottomY = ExpressGraphicsFrameBuffer.height - 1
    private(set) var tileWidth = 0, tileHeight = 0
    /// As the image format, and 3 for a one-bit stipple.
    private(set) var tilePixelFormat: UInt32 = 0
    private(set) var tileWords = [UInt32]()

    private(set) var completedCommandCounts = [Command: Int]()
    private var commandBeingReceived: Command?
    private var receivedWords = [UInt32]()
    private var previousLinePoint: (x: Int, y: Int)?
    private var imageHeader = [UInt32]()
    private var imageRowWords = [UInt32]()
    private var imageRowsDrawn = 0
    /// Rows of a DMA pixel write still to come through the DMA data port.
    private var awaitsPixelRowsByDMA = false
    /// Words of a DMA pixel read not yet fetched from the DMA data port.
    private var pixelWordsForDMARead = [UInt32]()
    private var nextPixelWordForDMARead = 0

    /// True while data words belong to a command of this interpreter.
    var isReceivingDataWords: Bool { commandBeingReceived != nil }

    /// True while a fixed-length command still lacks arguments.
    var isWaitingForArguments: Bool {
        guard let command = commandBeingReceived, case .fixed = command.shape else { return false }
        return true
    }

    // MARK: Receiving

    mutating func receive(fifoWordIndex: UInt32, isDataWord: Bool, value: UInt32,
                          frameBuffer: inout ExpressGraphicsFrameBuffer) -> Outcome {
        if isDataWord {
            guard let command = commandBeingReceived else { return .notAWindowSystemCommand }
            switch command.shape {
            case .fixed(let totalWordCount):
                receivedWords.append(value)
                guard receivedWords.count == totalWordCount else { return .accepted }
                return completeFixedCommand(command, frameBuffer: &frameBuffer)
            case .recordStream(let recordWordCount):
                receivedWords.append(value)
                guard receivedWords.count == recordWordCount else { return .accepted }
                let record = receivedWords.map { Int(Int32(bitPattern: $0)) }
                receivedWords.removeAll(keepingCapacity: true)
                drawRecord(of: command, record, rawWords: record.map { UInt32(truncatingIfNeeded: $0) },
                           frameBuffer: &frameBuffer)
                return .accepted
            case .tileData:
                appendTileWord(value)
                return .accepted
            case .image:
                return receiveImageWord(value, frameBuffer: &frameBuffer)
            }
        }
        guard let command = Command(rawValue: fifoWordIndex) else { return .notAWindowSystemCommand }
        // A fixed command must be complete before the next one; a stream
        // ends at the next command word.
        guard !isWaitingForArguments, !awaitsPixelRowsByDMA else { return .rejected }
        endOpenStream()
        commandBeingReceived = command
        receivedWords.removeAll(keepingCapacity: true)
        switch command.shape {
        case .fixed(let totalWordCount):
            receivedWords.append(value)
            guard totalWordCount == 1 else { return .accepted }
            return completeFixedCommand(command, frameBuffer: &frameBuffer)
        case .recordStream:
            previousLinePoint = nil
            completedCommandCounts[command, default: 0] += 1
            return .accepted
        case .tileData:
            appendTileWord(value)
            completedCommandCounts[command, default: 0] += 1
            return .accepted
        case .image:
            imageHeader = [value]
            imageRowWords.removeAll(keepingCapacity: true)
            imageRowsDrawn = 0
            return .accepted
        }
    }

    /// A command word for another interpreter also ends an open stream.
    mutating func endOpenStream() {
        guard let command = commandBeingReceived else { return }
        if case .fixed = command.shape { return }
        // A DMA pixel write stays open until its rows have arrived.
        if awaitsPixelRowsByDMA { return }
        commandBeingReceived = nil
        receivedWords.removeAll(keepingCapacity: true)
        previousLinePoint = nil
    }

    private mutating func appendTileWord(_ word: UInt32) {
        if tileWords.count < Self.largestTileWordCount { tileWords.append(word) }
    }

    // MARK: Plane selection

    /// The frame buffer word and the bits of it a pixel value is stored in,
    /// for the planes the current mode selects. Image and tile pixels of a
    /// twelve-bit window arrive widened to eight bits a component.
    func planeWrite(forPixel pixel: UInt32, isImagePixel: Bool = false) -> (source: UInt32, writeMask: UInt32) {
        if clippingIdentifierWrite & 0xf000 != 0 {
            return (((clippingIdentifierWrite >> 8) & 0xf) << 28, 0xf000_0000)
        }
        switch planeGroupMode & 0xff {
        case 8:
            return ((pixel & 0xf) << 24, (auxiliaryPlaneWriteMask & 0xf) << 24)
        case 0xb:
            let planes = auxiliaryPlaneWriteMask & 0xc != 0 ? (pixel << 2) & 0xc : pixel & 3
            return (planes << 24, (auxiliaryPlaneWriteMask & 0xf) << 24)
        case 2:
            // Red in bits 3...0, green 7...4, blue 11...8, stored in both
            // buffers; the mask picks one.
            let twelveBits = isImagePixel
                ? ((pixel >> 4) & 0xf) | (((pixel >> 12) & 0xf) << 4) | (((pixel >> 20) & 0xf) << 8)
                : pixel & 0xfff
            let colorMask = planeMask & 0x00ff_ffff
            let writeMask = rasterOperationFlag & 8 == 0 ? colorMask & 0xfff
                : colorMask & 0xfff000 != 0 ? colorMask : colorMask << 12
            return (twelveBits | twelveBits << 12, writeMask)
        default:
            return (pixel & 0x00ff_ffff, planeMask & 0x00ff_ffff)
        }
    }

    /// The pixel value a frame buffer word holds in the selected planes.
    func pixelValue(ofFrameBufferWord word: UInt32) -> UInt32 {
        let auxiliaryPlanes = (word >> 24) & 0xf
        switch planeGroupMode & 0xff {
        case 8: return auxiliaryPlanes
        case 0xb: return auxiliaryPlaneWriteMask & 0xc != 0 ? auxiliaryPlanes >> 2 : auxiliaryPlanes & 3
        case 2:
            let twelveBits = (word >> (rasterOperationFlag & 8 == 0 ? 0 : 12)) & 0xfff
            let red = twelveBits & 0xf, green = (twelveBits >> 4) & 0xf, blue = (twelveBits >> 8) & 0xf
            return (red * 0x11) | ((green * 0x11) << 8) | ((blue * 0x11) << 16)
        default: return word & 0x00ff_ffff
        }
    }

    private func drawRun(leftX: Int, y: Int, width: Int, pixel: UInt32, isImagePixel: Bool = false,
                         frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let write = planeWrite(forPixel: pixel, isImagePixel: isImagePixel)
        frameBuffer.combineSpan(leftX: leftX, topDownY: y, width: width, source: write.source,
                                writeMask: write.writeMask, rasterOperation: rasterOperation)
    }

    private func word(_ value: Int) -> UInt32 { UInt32(truncatingIfNeeded: value) }

    /// Records a primitive for the Metal renderer in the raster state set
    /// here. y counts down; right and bottom are exclusive.
    private func record(_ kind: ExpressGraphicsMetalRenderer.Kind, leftX: Int, topY: Int, rightX: Int, bottomY: Int,
                        source: (source: UInt32, writeMask: UInt32), tile: [UInt32] = [], data: [UInt32] = [],
                        parameters: [UInt32] = [], frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let height = ExpressGraphicsFrameBuffer.height
        if frameBuffer.renderer?.draw(kind, left: leftX, bottom: height - bottomY, right: rightX, top: height - topY,
                                      source: source.source, writeMask: source.writeMask, rasterOperation: rasterOperation,
                                      tile: tile, data: data, parameters: parameters) == true {
            frameBuffer.noteChange()
        }
    }

    /// How the shader turns image pixels into planes; the cases of
    /// `planeWrite` for an image pixel, 5 being one source for all.
    private var imageConversion: UInt32 {
        if clippingIdentifierWrite & 0xf000 != 0 { return 5 }
        switch planeGroupMode & 0xff {
        case 8: return 1
        case 0xb: return auxiliaryPlaneWriteMask & 0xc != 0 ? 2 : 3
        case 2: return 4
        default: return 0
        }
    }

    /// Up to thirty-two pixels; the most significant pattern bit is the
    /// leftmost pixel. Only set bits are drawn.
    private func drawPatternedRun(leftX: Int, y: Int, width: Int, pattern: UInt32, pixel: UInt32,
                                  frameBuffer: inout ExpressGraphicsFrameBuffer) {
        var column = 0
        while column < min(width, 32) {
            guard pattern & (0x8000_0000 >> UInt32(column)) != 0 else { column += 1; continue }
            var runEnd = column + 1
            while runEnd < min(width, 32), pattern & (0x8000_0000 >> UInt32(runEnd)) != 0 { runEnd += 1 }
            drawRun(leftX: leftX + column, y: y, width: runEnd - column, pixel: pixel, frameBuffer: &frameBuffer)
            column = runEnd
        }
    }

    // MARK: Fixed commands

    private mutating func completeFixedCommand(_ command: Command,
                                               frameBuffer: inout ExpressGraphicsFrameBuffer) -> Outcome {
        let words = receivedWords
        let arguments = words.map { Int(Int32(bitPattern: $0)) }
        commandBeingReceived = nil
        receivedWords.removeAll(keepingCapacity: true)
        var outcome = Outcome.accepted
        switch command {
        case .beginDrawing:
            lineClipLeftX = 0; lineClipRightX = ExpressGraphicsFrameBuffer.width - 1
            lineClipTopY = 0; lineClipBottomY = ExpressGraphicsFrameBuffer.height - 1
        case .endPrimitive:
            break
        case .auxiliaryPlaneWriteMask: auxiliaryPlaneWriteMask = words[0]
        case .colorForClearBits: colorForClearBits = words[0]
        case .colorForSetBits: colorForSetBits = words[0]
        case .opaqueStippleFlag: stippleDrawsClearBits = words[0] & 1 != 0
        case .lineMode: lineMode = words[0]
        case .planeGroupMode: planeGroupMode = words[0]
        case .clippingIdentifierWrite: clippingIdentifierWrite = words[0]
        case .imageFormat:
            guard words[0] <= 2, words[1] <= 3 else { return .rejected }
            imagePixelFormat = words[0]
            imageFirstPixelSlot = words[1]
        case .rasterOperation:
            guard words[2] <= 15 else { return .rejected }
            foregroundPixel = words[0]
            planeMask = words[1]
            rasterOperation = words[2]
            rasterOperationFlag = words[3]
        case .lineClipBox:
            lineClipLeftX = arguments[0]; lineClipRightX = arguments[1]
            lineClipTopY = arguments[2]; lineClipBottomY = arguments[3]
        case .tileSetup:
            guard (1...ExpressGraphicsFrameBuffer.width).contains(arguments[1]),
                  (1...ExpressGraphicsFrameBuffer.height).contains(arguments[2]), words[3] <= 3 else { return .rejected }
            tileWidth = arguments[1]
            tileHeight = arguments[2]
            tilePixelFormat = words[3]
            tileWords.removeAll(keepingCapacity: true)
        case .stippledBoxPowerOfTwoWidth, .stippledBox, .stippledRectangle, .tiledBox, .tiledBoxPartialWordWidth:
            // 0; origin x, left, origin y, top, right, bottom.
            guard tileWidth > 0, tileHeight > 0 else { return .rejected }
            let isStipple = tilePixelFormat == 3
            if !isStipple, command != .tiledBox, command != .tiledBoxPartialWordWidth { return .rejected }
            fillBoxWithTile(originX: arguments[1], originY: arguments[3], leftX: arguments[2], topY: arguments[4],
                            rightX: arguments[5], bottomY: arguments[6], asStipple: isStipple, frameBuffer: &frameBuffer)
        case .monochromeImageFourWords, .monochromeImageEightWords, .monochromeImageSixteenWords,
             .monochromeImageThirtyTwoWords, .glyphEightWords, .glyphSixteenWords, .glyphThirtyTwoWords,
             .glyphSixtyFourWords:
            guard drawBitmap(arguments: arguments, bitmapWords: Array(words[4...]), frameBuffer: &frameBuffer) else {
                return .rejected
            }
        case .copyRectangle:
            // Pitch; chunk size, source x and y, width, height, destination x and y.
            let width = arguments[4], height = arguments[5]
            guard width >= 0, height >= 0, width <= ExpressGraphicsFrameBuffer.width,
                  height <= ExpressGraphicsFrameBuffer.height else { return .rejected }
            frameBuffer.copyPixelPlanes(
                sourceLeftX: arguments[2], sourceBottomY: ExpressGraphicsFrameBuffer.height - arguments[3] - height,
                width: width, height: height, destinationLeftX: arguments[6],
                destinationBottomY: ExpressGraphicsFrameBuffer.height - arguments[7] - height,
                writeMask: planeWrite(forPixel: foregroundPixel).writeMask)
        case .synchronize:
            outcome = .completedSynchronization
        case .readImage:
            let sharedMemoryWordCount = Int(ExpressGraphics.sharedMemorySize) / 4
            guard let readWords = readImage(arguments: arguments, frameBuffer: frameBuffer,
                                            largestWordCount: sharedMemoryWordCount - Self.imageReadbackSharedMemoryWord)
            else { return .rejected }
            outcome = .completedImageReadback(words: readWords)
        case .readPixelsByDMA:
            // Left x; top y, width, rows, words a row, flag, 0.
            let frameBufferPixelCount = ExpressGraphicsFrameBuffer.width * ExpressGraphicsFrameBuffer.height
            guard let readWords = readImage(arguments: [arguments[4], arguments[0], arguments[1], arguments[2], arguments[3]],
                                            frameBuffer: frameBuffer, largestWordCount: frameBufferPixelCount)
            else { return .rejected }
            pixelWordsForDMARead = readWords
            nextPixelWordForDMARead = 0
            if readWords.isEmpty { outcome = .completedPixelTransfer }
        default:
            return .rejected
        }
        completedCommandCounts[command, default: 0] += 1
        return outcome
    }

    /// Fills a box with the loaded tile, anchored at the origin. A stipple
    /// draws its set bits in one colour and, when opaque, its clear bits in
    /// the other; a pixel tile draws its own pixels.
    private func fillBoxWithTile(originX: Int, originY: Int, leftX: Int, topY: Int, rightX: Int, bottomY: Int,
                                 asStipple: Bool, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let firstX = max(leftX, 0), endX = min(rightX, ExpressGraphicsFrameBuffer.width)
        let firstY = max(topY, 0), endY = min(bottomY, ExpressGraphicsFrameBuffer.height)
        guard firstX < endX, firstY < endY else { return }
        let pixelsPerWord = asStipple ? 32 : tilePixelFormat == 2 ? 4 : tilePixelFormat == 1 ? 2 : 1
        let bitsPerPixel = UInt32(32 / pixelsPerWord)
        let wordsPerRow = (tileWidth + pixelsPerWord - 1) / pixelsPerWord
        if frameBuffer.renderer != nil {
            let source = asStipple ? planeWrite(forPixel: colorForSetBits) : planeWrite(forPixel: 0, isImagePixel: true)
            let conversion = asStipple ? (stippleDrawsClearBits ? 7 : 6) : imageConversion
            record(.tile, leftX: firstX, topY: firstY, rightX: endX, bottomY: endY, source: source,
                   tile: tileWords.isEmpty ? [0] : tileWords,
                   parameters: [word(originX), word(originY), word(tileWidth), word(tileHeight), word(pixelsPerWord),
                                word(wordsPerRow), word(tileWords.count), conversion,
                                planeWrite(forPixel: colorForClearBits).source], frameBuffer: &frameBuffer)
            return
        }
        func tilePixel(_ x: Int, _ y: Int) -> UInt32 {
            // Remainders that are never negative, whatever side of the origin.
            let tileX = ((x - originX) % tileWidth + tileWidth) % tileWidth
            let tileY = ((y - originY) % tileHeight + tileHeight) % tileHeight
            let wordIndex = tileY * wordsPerRow + tileX / pixelsPerWord
            let word = wordIndex < tileWords.count ? tileWords[wordIndex] : 0
            guard bitsPerPixel < 32 else { return word }
            return (word >> (32 - bitsPerPixel * UInt32(tileX % pixelsPerWord + 1))) & (1 << bitsPerPixel - 1)
        }
        for y in firstY..<endY {
            var x = firstX
            while x < endX {
                let pixel = tilePixel(x, y)
                var runEnd = x + 1
                while runEnd < endX, tilePixel(runEnd, y) == pixel { runEnd += 1 }
                if !asStipple {
                    drawRun(leftX: x, y: y, width: runEnd - x, pixel: pixel, isImagePixel: true, frameBuffer: &frameBuffer)
                } else if pixel != 0 {
                    drawRun(leftX: x, y: y, width: runEnd - x, pixel: colorForSetBits, frameBuffer: &frameBuffer)
                } else if stippleDrawsClearBits {
                    drawRun(leftX: x, y: y, width: runEnd - x, pixel: colorForClearBits, frameBuffer: &frameBuffer)
                }
                x = runEnd
            }
        }
    }

    /// Left x; top y, width, rows; then the bitmap. Up to sixteen pixels wide
    /// two rows share a word, the first in the high half; up to thirty-two a
    /// row is a word; wider rows are two words. Set bits only are drawn.
    private func drawBitmap(arguments: [Int], bitmapWords: [UInt32],
                            frameBuffer: inout ExpressGraphicsFrameBuffer) -> Bool {
        let leftX = arguments[0], topY = arguments[1], width = arguments[2], rowCount = arguments[3]
        guard (0...64).contains(width), rowCount >= 0 else { return false }
        let rowCapacity = width <= 16 ? bitmapWords.count * 2 : width <= 32 ? bitmapWords.count : bitmapWords.count / 2
        guard rowCount <= rowCapacity else { return false }
        if frameBuffer.renderer != nil {
            let rows = width > 16 ? bitmapWords
                : (0..<rowCount).map { $0 % 2 == 0 ? bitmapWords[$0 / 2] & 0xffff_0000 : bitmapWords[$0 / 2] << 16 }
            record(.bitmap, leftX: leftX, topY: topY, rightX: leftX + width, bottomY: topY + rowCount,
                   source: planeWrite(forPixel: colorForSetBits), data: rows,
                   parameters: [word(leftX), word(ExpressGraphicsFrameBuffer.height - 1 - topY), width > 32 ? 2 : 1, word(-1)],
                   frameBuffer: &frameBuffer)
            return true
        }
        for row in 0..<rowCount {
            let firstHalf: UInt32, secondHalf: UInt32
            if width <= 16 {
                let word = bitmapWords[row / 2]
                firstHalf = row % 2 == 0 ? word & 0xffff_0000 : word << 16
                secondHalf = 0
            } else if width <= 32 {
                firstHalf = bitmapWords[row]
                secondHalf = 0
            } else {
                firstHalf = bitmapWords[row * 2]
                secondHalf = bitmapWords[row * 2 + 1]
            }
            drawPatternedRun(leftX: leftX, y: topY + row, width: min(width, 32), pattern: firstHalf,
                             pixel: colorForSetBits, frameBuffer: &frameBuffer)
            if width > 32 {
                drawPatternedRun(leftX: leftX + 32, y: topY + row, width: width - 32, pattern: secondHalf,
                                 pixel: colorForSetBits, frameBuffer: &frameBuffer)
            }
        }
        return true
    }

    /// Words a row; left x, top y, width, rows. Rows are packed one after
    /// another, the first pixel of each in the slot the image format names,
    /// earlier pixels in the more significant bits.
    private func readImage(arguments: [Int], frameBuffer: ExpressGraphicsFrameBuffer,
                           largestWordCount: Int) -> [UInt32]? {
        let wordsPerRow = arguments[0], leftX = arguments[1], topY = arguments[2]
        let width = arguments[3], rowCount = arguments[4]
        let pixelsPerWord = imagePixelFormat == 2 ? 4 : imagePixelFormat == 1 ? 2 : 1
        let bitsPerPixel = UInt32(32 / pixelsPerWord)
        guard wordsPerRow >= 1, wordsPerRow <= ExpressGraphicsFrameBuffer.width, rowCount >= 0,
              rowCount <= ExpressGraphicsFrameBuffer.height, width >= 0, width <= ExpressGraphicsFrameBuffer.width,
              wordsPerRow * rowCount <= largestWordCount else { return nil }
        var words = [UInt32](repeating: 0, count: wordsPerRow * rowCount)
        let pixelMask: UInt32 = bitsPerPixel == 32 ? ~0 : 1 << bitsPerPixel - 1
        for row in 0..<rowCount {
            let y = topY + row
            guard y >= 0, y < ExpressGraphicsFrameBuffer.height else { continue }
            for column in 0..<width {
                let x = leftX + column
                let slot = Int(imageFirstPixelSlot) + column
                guard x >= 0, x < ExpressGraphicsFrameBuffer.width, slot / pixelsPerWord < wordsPerRow else { continue }
                let pixel = pixelValue(ofFrameBufferWord: frameBuffer.pixelWord(x: x, topDownY: y)) & pixelMask
                words[row * wordsPerRow + slot / pixelsPerWord] |= pixel << (32 - bitsPerPixel * UInt32(slot % pixelsPerWord + 1))
            }
        }
        return words
    }

    // MARK: Record streams

    private mutating func drawRecord(of command: Command, _ record: [Int], rawWords: [UInt32],
                                     frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let paddingX = Int(Self.paddingX), paddingY = Int(Self.paddingY)
        switch command {
        case .solidRectangles:
            let firstY = max(record[1], 0), endY = min(record[3], ExpressGraphicsFrameBuffer.height)
            guard firstY < endY else { return }
            if frameBuffer.renderer != nil {
                self.record(.box, leftX: record[0], topY: firstY, rightX: record[2], bottomY: endY,
                            source: planeWrite(forPixel: foregroundPixel), frameBuffer: &frameBuffer)
                return
            }
            for y in firstY..<endY {
                drawRun(leftX: record[0], y: y, width: record[2] - record[0], pixel: foregroundPixel, frameBuffer: &frameBuffer)
            }
        case .solidSpans:
            // Left x, y, width; padding names a point off the screen.
            guard rawWords[0] < UInt32(paddingX), rawWords[1] < UInt32(paddingY) else { return }
            drawRun(leftX: record[0], y: record[1], width: record[2], pixel: foregroundPixel, frameBuffer: &frameBuffer)
        case .stippledSpans, .stippledSpansFullWordPattern:
            // Left x, y, width, pattern; the pattern starts at the left x and
            // repeats every thirty-two pixels.
            let leftX = record[0], y = record[1], width = record[2], pattern = rawWords[3]
            guard width > 0, width <= ExpressGraphicsFrameBuffer.width else { return }
            if stippleDrawsClearBits {
                drawRun(leftX: leftX, y: y, width: width, pixel: colorForClearBits, frameBuffer: &frameBuffer)
            }
            if frameBuffer.renderer != nil {
                self.record(.bitmap, leftX: leftX, topY: y, rightX: leftX + width, bottomY: y + 1,
                            source: planeWrite(forPixel: colorForSetBits), data: [pattern],
                            parameters: [word(leftX), word(ExpressGraphicsFrameBuffer.height - 1 - y), 1, 1, 1],
                            frameBuffer: &frameBuffer)
                return
            }
            var drawn = 0
            while drawn < width {
                drawPatternedRun(leftX: leftX + drawn, y: y, width: width - drawn, pattern: pattern,
                                 pixel: colorForSetBits, frameBuffer: &frameBuffer)
                drawn += 32
            }
        case .points, .fewPoints:
            guard !(record[0] == paddingX && record[1] == paddingY) else { return }
            drawLine(fromX: record[0], fromY: record[1], toX: record[0], toY: record[1], drawsLastPoint: true,
                     frameBuffer: &frameBuffer)
        case .clippedLines:
            drawLine(startX: record[0], startY: record[1], distanceX: record[3], distanceY: record[4], error: record[2],
                     pixelCount: record[5], frameBuffer: &frameBuffer)
        case .dashedLines:
            drawLine(fromX: record[1], fromY: record[2], toX: record[3], toY: record[4], drawsLastPoint: false,
                     dashes: rawWords[0], frameBuffer: &frameBuffer)
        case .lineSegments, .lineSegmentsWithoutLastPoint, .lineSegmentsAlternate, .lineSegmentsWithoutLastPointAlternate:
            let isPadding = record[0] == paddingX && (record[1] == paddingY || record[2] == paddingX)
            guard !isPadding else { return }
            drawLine(fromX: record[0], fromY: record[1], toX: record[2], toY: record[3],
                     drawsLastPoint: command == .lineSegments || command == .lineSegmentsAlternate, frameBuffer: &frameBuffer)
        case .connectedLines, .connectedLinesAlternate:
            // Each piece stops before its end point; padding breaks the chain.
            guard !(record[0] == paddingX && record[1] == paddingY) else { previousLinePoint = nil; return }
            if let previous = previousLinePoint {
                drawLine(fromX: previous.x, fromY: previous.y, toX: record[0], toY: record[1], drawsLastPoint: false,
                         frameBuffer: &frameBuffer)
            }
            previousLinePoint = (record[0], record[1])
        default:
            break
        }
    }

    private func drawLine(fromX: Int, fromY: Int, toX: Int, toY: Int, drawsLastPoint: Bool, dashes: UInt32 = 0xffff,
                          frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let longer = max(abs(toX - fromX), abs(toY - fromY))
        drawLine(startX: fromX, startY: fromY, distanceX: toX - fromX, distanceY: toY - fromY, error: longer,
                 pixelCount: longer + (drawsLastPoint ? 1 : 0), dashes: dashes, frameBuffer: &frameBuffer)
    }

    /// One-pixel-wide line inside the line clip box. The error term is the
    /// longer distance at the line's own start. Every step takes twice the
    /// shorter distance from it; at zero or below there is a step sideways,
    /// which adds twice the longer one. Lines far off the screen are not
    /// walked pixel by pixel beyond a bound.
    private func drawLine(startX: Int, startY: Int, distanceX: Int, distanceY: Int, error: Int, pixelCount: Int,
                          dashes: UInt32 = 0xffff, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let bound = 1 << 14, longer = max(abs(distanceX), abs(distanceY)), shorter = min(abs(distanceX), abs(distanceY))
        guard abs(startX) < bound, abs(startY) < bound, longer <= 4 * bound, pixelCount > 0 else { return }
        let count = min(pixelCount, 2 * bound), isWide = abs(distanceX) >= abs(distanceY)
        let progress = 2 * longer - max(1, min(error, 2 * longer))
        func sideSteps(after step: Int) -> Int { longer == 0 ? 0 : (2 * step * shorter + progress) / (2 * longer) }
        let signX = distanceX.signum(), signY = distanceY.signum()
        func position(_ step: Int) -> (x: Int, y: Int) {
            let side = sideSteps(after: step)
            return isWide ? (startX + signX * step, startY + signY * side) : (startX + signX * side, startY + signY * step)
        }
        if frameBuffer.renderer != nil {
            let end = position(count - 1)
            record(.windowSystemLine, leftX: max(min(startX, end.x), lineClipLeftX), topY: max(min(startY, end.y), lineClipTopY),
                   rightX: min(max(startX, end.x), lineClipRightX) + 1, bottomY: min(max(startY, end.y), lineClipBottomY) + 1,
                   source: planeWrite(forPixel: foregroundPixel),
                   parameters: [word(startX), word(startY), word(distanceX), word(distanceY), word(count), word(progress), dashes & 0xffff],
                   frameBuffer: &frameBuffer)
            return
        }
        for step in 0..<count where dashes >> UInt32(step & 15) & 1 != 0 {
            let (x, y) = position(step)
            if x >= lineClipLeftX, x <= lineClipRightX, y >= lineClipTopY, y <= lineClipBottomY {
                drawRun(leftX: x, y: y, width: 1, pixel: foregroundPixel, frameBuffer: &frameBuffer)
            }
        }
    }

    // MARK: Images

    /// Header after the left x: top y, width, rows, words a row, pixel
    /// format, pixels to skip at the start of each row. Then the rows; words
    /// after the last row are padding.
    private mutating func receiveImageWord(_ word: UInt32, frameBuffer: inout ExpressGraphicsFrameBuffer) -> Outcome {
        guard let command = commandBeingReceived else { return .rejected }
        // The rows of a DMA pixel write do not come through the FIFO.
        guard !awaitsPixelRowsByDMA else { return .rejected }
        if imageHeader.count < 7 {
            imageHeader.append(word)
            guard imageHeader.count == 7 else { return .accepted }
            if command == .writePixelsByDMA {
                // Its header is top y, width, rows, words a row, flag, 0. The
                // pixel size follows from how many pixels share a word
                // (inferred, as in the references).
                let pixelsPerWord = imageHeader[4] == 0 ? 0 : (imageHeader[2] + imageHeader[4] - 1) / imageHeader[4]
                imageHeader[5] = pixelsPerWord >= 3 ? 2 : pixelsPerWord == 2 ? 1 : 0
                imageHeader[6] = 0
            }
            let width = Int(Int32(bitPattern: imageHeader[2])), rowCount = Int(Int32(bitPattern: imageHeader[3]))
            let wordsPerRow = Int(Int32(bitPattern: imageHeader[4]))
            guard (0...ExpressGraphicsFrameBuffer.width).contains(width), rowCount >= 0,
                  (1...ExpressGraphicsFrameBuffer.width + 4).contains(wordsPerRow), imageHeader[5] <= 2,
                  imageHeader[6] <= 3 else {
                // Nothing of a malformed image is drawn; its words are refused.
                commandBeingReceived = nil
                return .rejected
            }
            completedCommandCounts[command, default: 0] += 1
            if command == .writePixelsByDMA {
                guard rowCount > 0 else {
                    commandBeingReceived = nil
                    return .completedPixelTransfer
                }
                awaitsPixelRowsByDMA = true
            }
            return .accepted
        }
        drawImageRowWord(word, frameBuffer: &frameBuffer)
        return .accepted
    }

    /// A word written to the command engine's DMA data port.
    mutating func receiveDMAWord(_ word: UInt32, frameBuffer: inout ExpressGraphicsFrameBuffer) -> DMAWordOutcome {
        guard awaitsPixelRowsByDMA else { return .noTransferPending }
        drawImageRowWord(word, frameBuffer: &frameBuffer)
        guard imageRowsDrawn >= Int(imageHeader[3]) else { return .accepted }
        awaitsPixelRowsByDMA = false
        commandBeingReceived = nil
        return .completedTransfer
    }

    /// The next word of a DMA pixel read, and whether it was the last one.
    mutating func nextDMAReadWord() -> (word: UInt32, isLastWord: Bool)? {
        guard nextPixelWordForDMARead < pixelWordsForDMARead.count else { return nil }
        let word = pixelWordsForDMARead[nextPixelWordForDMARead]
        nextPixelWordForDMARead += 1
        let isLastWord = nextPixelWordForDMARead == pixelWordsForDMARead.count
        if isLastWord { pixelWordsForDMARead.removeAll(); nextPixelWordForDMARead = 0 }
        return (word, isLastWord)
    }

    private mutating func drawImageRowWord(_ word: UInt32, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let leftX = Int(Int32(bitPattern: imageHeader[0])), topY = Int(Int32(bitPattern: imageHeader[1]))
        let width = Int(imageHeader[2]), rowCount = Int(imageHeader[3]), wordsPerRow = Int(imageHeader[4])
        guard imageRowsDrawn < rowCount else { return }
        imageRowWords.append(word)
        guard imageRowWords.count == wordsPerRow else { return }
        let pixelsPerWord = imageHeader[5] == 2 ? 4 : imageHeader[5] == 1 ? 2 : 1
        let bitsPerPixel = UInt32(32 / pixelsPerWord)
        let skippedPixels = Int(imageHeader[6])
        if frameBuffer.renderer != nil {
            record(.imageRow, leftX: leftX, topY: topY + imageRowsDrawn, rightX: leftX + width, bottomY: topY + imageRowsDrawn + 1,
                   source: planeWrite(forPixel: 0, isImagePixel: true), data: imageRowWords,
                   parameters: [self.word(leftX), 0, self.word(pixelsPerWord), self.word(skippedPixels), self.word(wordsPerRow), imageConversion],
                   frameBuffer: &frameBuffer)
            imageRowWords.removeAll(keepingCapacity: true)
            imageRowsDrawn += 1
            return
        }
        func imagePixel(_ column: Int) -> UInt32 {
            let slot = skippedPixels + column
            guard slot / pixelsPerWord < wordsPerRow else { return 0 }
            let rowWord = imageRowWords[slot / pixelsPerWord]
            guard bitsPerPixel < 32 else { return rowWord }
            return (rowWord >> (32 - bitsPerPixel * UInt32(slot % pixelsPerWord + 1))) & (1 << bitsPerPixel - 1)
        }
        var column = 0
        while column < width {
            let pixel = imagePixel(column)
            var runEnd = column + 1
            while runEnd < width, imagePixel(runEnd) == pixel { runEnd += 1 }
            drawRun(leftX: leftX + column, y: topY + imageRowsDrawn, width: runEnd - column, pixel: pixel,
                    isImagePixel: true, frameBuffer: &frameBuffer)
            column = runEnd
        }
        imageRowWords.removeAll(keepingCapacity: true)
        imageRowsDrawn += 1
    }
}

// MARK: Saved states

extension ExpressGraphicsWindowSystemCommandInterpreter {
    mutating func transferState(_ state: MachineState) {
        state("planeGroupMode", &planeGroupMode)
        state("auxiliaryPlaneWriteMask", &auxiliaryPlaneWriteMask)
        state("foregroundPixel", &foregroundPixel)
        state("planeMask", &planeMask)
        state("rasterOperation", &rasterOperation)
        state("rasterOperationFlag", &rasterOperationFlag)
        state("colorForSetBits", &colorForSetBits)
        state("colorForClearBits", &colorForClearBits)
        state("stippleDrawsClearBits", &stippleDrawsClearBits)
        state("clippingIdentifierWrite", &clippingIdentifierWrite)
        state("imagePixelFormat", &imagePixelFormat)
        state("imageFirstPixelSlot", &imageFirstPixelSlot)
        state("lineMode", &lineMode)
        state("lineClipLeftX", &lineClipLeftX)
        state("lineClipRightX", &lineClipRightX)
        state("lineClipTopY", &lineClipTopY)
        state("lineClipBottomY", &lineClipBottomY)
        state("tileWidth", &tileWidth)
        state("tileHeight", &tileHeight)
        state("tilePixelFormat", &tilePixelFormat)
        state("tileWords", &tileWords)
        state("completedCommandCounts", &completedCommandCounts)
        state("commandBeingReceived", &commandBeingReceived)
        state("receivedWords", &receivedWords)
        state("imageHeader", &imageHeader)
        state("imageRowWords", &imageRowWords)
        state("imageRowsDrawn", &imageRowsDrawn)
        state("awaitsPixelRowsByDMA", &awaitsPixelRowsByDMA)
        state("pixelWordsForDMARead", &pixelWordsForDMARead)
        state("nextPixelWordForDMARead", &nextPixelWordForDMARead)
        // In machines saved before the words had a meaning.
        var formerWords = [UInt32]()
        state("lastUnidentifiedSetupWords", &formerWords)
        var point = previousLinePoint.map { [$0.x, $0.y] } ?? []
        state("previousLinePoint", &point)
        if state.isLoading { previousLinePoint = point.count == 2 ? (point[0], point[1]) : nil }
    }
}
