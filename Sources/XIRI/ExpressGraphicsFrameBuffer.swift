// ExpressGraphicsFrameBuffer.swift
// Pixel storage of the GR2 board: 1280 x 1024, one 32-bit word a pixel.
// Word layout (pixel planes in bits 23...0, the four auxiliary overlay and
// popup planes in 27...24, the four clipping-ID planes in 31...28) and the
// bottom-up row order follow techomancer/iris docs/graphics/gr2.md
// (BSD-3-Clause); facts only, no code copied. The real board keeps these
// planes on separate memory modules; one word a pixel is a model choice, and
// so are the zeroed power-on contents.

struct ExpressGraphicsFrameBuffer {
    static let width = 1280
    static let height = 1024
    static let pixelPlaneMask: UInt32 = 0x00ff_ffff

    /// Draws and keeps the pixels when present; else they are kept here and
    /// drawn in software.
    let renderer: ExpressGraphicsMetalRenderer?
    private var softwarePixelWords: [UInt32]
    /// The planes of the Z option, see ExpressGraphicsDepthPlanes.swift.
    let hasDepthPlanes: Bool
    private var softwareDepthWords: [UInt32]

    init(renderer: ExpressGraphicsMetalRenderer? = nil, hasDepthPlanes: Bool = false) {
        self.renderer = renderer
        self.hasDepthPlanes = hasDepthPlanes
        softwareDepthWords = renderer == nil && hasDepthPlanes ? [UInt32](repeating: 0, count: Self.width * Self.height) : []
        softwarePixelWords = renderer == nil ? [UInt32](repeating: 0, count: Self.width * Self.height) : []
    }

    /// Row 0 is the bottom scanline, as in the board's drawing coordinates.
    /// With the Metal renderer a read waits for all drawing so far.
    var pixelWords: [UInt32] {
        guard let renderer else { return softwarePixelWords }
        return Array(UnsafeBufferPointer(start: renderer.finishedPixelWords(), count: Self.width * Self.height))
    }
    /// Advances whenever a pixel may have changed.
    private(set) var changeCount: UInt64 = 0

    func pixelWord(x: Int, y: Int) -> UInt32 {
        let index = y * Self.width + x
        guard let renderer else { return softwarePixelWords[index] }
        precondition((0..<Self.width * Self.height).contains(index))
        return renderer.finishedPixelWords()[index]
    }

    /// Zero without the Z option.
    func depthWord(x: Int, y: Int) -> UInt32 {
        let index = y * Self.width + x
        guard hasDepthPlanes else { return 0 }
        guard let renderer else { return softwareDepthWords[index] }
        precondition((0..<Self.width * Self.height).contains(index))
        return renderer.finishedDepthWords()[index]
    }

    /// Software path only.
    mutating func storeDepthWord(_ word: UInt32, x: Int, bottomUpY: Int) { softwareDepthWords[bottomUpY * Self.width + x] = word }

    /// Stores into the 24 pixel planes of every pixel of an inclusive box.
    /// The box is clipped to the screen; the other planes are kept.
    mutating func fillPixelPlanes(leftX: Int, bottomY: Int, rightX: Int, topY: Int, value: UInt32) {
        let firstX = max(leftX, 0), lastX = min(rightX, Self.width - 1)
        let firstY = max(bottomY, 0), lastY = min(topY, Self.height - 1)
        guard firstX <= lastX, firstY <= lastY else { return }
        let planes = value & Self.pixelPlaneMask
        if let renderer {
            renderer.draw(.box, left: firstX, bottom: firstY, right: lastX + 1, top: lastY + 1, source: planes,
                          writeMask: Self.pixelPlaneMask, rasterOperation: 3)
            changeCount &+= 1
            return
        }
        for y in firstY...lastY {
            for index in (y * Self.width + firstX)...(y * Self.width + lastX) {
                softwarePixelWords[index] = softwarePixelWords[index] & ~Self.pixelPlaneMask | planes
            }
        }
        changeCount &+= 1
    }

    /// The sixteen raster operations in X11 numbering (0 clear, 3 copy,
    /// 6 exclusive or, 10 invert, 15 set, ...), on whole pixel words.
    static func rasterOperationResult(_ operation: UInt32, source: UInt32, destination: UInt32) -> UInt32 {
        switch operation & 0xf {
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
        default: return ~0
        }
    }

    /// Combines a source word with every pixel of a horizontal run through a
    /// raster operation and stores the bits the write mask selects. y counts
    /// down from the top scanline here, as the window system's commands do.
    /// The run is clipped to the screen.
    mutating func combineSpan(leftX: Int, topDownY: Int, width: Int, source: UInt32, writeMask: UInt32,
                              rasterOperation: UInt32) {
        guard topDownY >= 0, topDownY < Self.height, writeMask != 0 else { return }
        let firstX = max(leftX, 0), endX = min(leftX + width, Self.width)
        guard firstX < endX else { return }
        if let renderer {
            renderer.draw(.box, left: firstX, bottom: Self.height - 1 - topDownY, right: endX, top: Self.height - topDownY,
                          source: source, writeMask: writeMask, rasterOperation: rasterOperation)
            changeCount &+= 1
            return
        }
        let row = (Self.height - 1 - topDownY) * Self.width
        if rasterOperation & 0xf == 3 {
            let storedBits = source & writeMask
            for index in (row + firstX)..<(row + endX) {
                softwarePixelWords[index] = softwarePixelWords[index] & ~writeMask | storedBits
            }
        } else {
            for index in (row + firstX)..<(row + endX) {
                let destination = softwarePixelWords[index]
                let result = Self.rasterOperationResult(rasterOperation, source: source, destination: destination)
                softwarePixelWords[index] = destination & ~writeMask | result & writeMask
            }
        }
        changeCount &+= 1
    }

    /// One pixel, x to the right and y up from the bottom left corner. The
    /// caller has clipped it to the screen and reports the change afterwards.
    /// Software path only.
    mutating func combinePixel(x: Int, bottomUpY: Int, source: UInt32, writeMask: UInt32, rasterOperation: UInt32) {
        let index = bottomUpY * Self.width + x
        let destination = softwarePixelWords[index]
        let result = rasterOperation & 0xf == 3 ? source
            : Self.rasterOperationResult(rasterOperation, source: source, destination: destination)
        softwarePixelWords[index] = destination & ~writeMask | result & writeMask
    }

    mutating func noteChange() { changeCount &+= 1 }

    /// The four clipping-ID planes of a pixel, bits 31...28 of its word.
    /// Software path only.
    func clippingIdentifier(x: Int, bottomUpY: Int) -> UInt32 {
        softwarePixelWords[bottomUpY * Self.width + x] >> 28
    }

    func pixelWord(x: Int, topDownY: Int) -> UInt32 {
        pixelWord(x: x, y: Self.height - 1 - topDownY)
    }

    /// Copies the planes the write mask selects from a box to another place.
    /// The whole source is read before anything is stored, so the two boxes
    /// may overlap. Source pixels off the screen are not copied; destination
    /// pixels off the screen are not stored.
    mutating func copyPixelPlanes(sourceLeftX: Int, sourceBottomY: Int, width: Int, height: Int,
                                  destinationLeftX: Int, destinationBottomY: Int,
                                  writeMask: UInt32 = ExpressGraphicsFrameBuffer.pixelPlaneMask) {
        guard width > 0, height > 0, width <= Self.width, height <= Self.height else { return }
        if let renderer {
            // The part whose source and destination are both on the screen.
            let left = max(0, -sourceLeftX, -destinationLeftX), bottom = max(0, -sourceBottomY, -destinationBottomY)
            let right = min(width, Self.width - sourceLeftX, Self.width - destinationLeftX)
            let top = min(height, Self.height - sourceBottomY, Self.height - destinationBottomY)
            renderer.copy(sourceX: sourceLeftX + left, sourceY: sourceBottomY + bottom, width: right - left, height: top - bottom,
                          destinationX: destinationLeftX + left, destinationY: destinationBottomY + bottom, writeMask: writeMask)
            changeCount &+= 1
            return
        }
        var copiedPlanes = [UInt32?](repeating: nil, count: width * height)
        for row in 0..<height {
            let y = sourceBottomY + row
            guard y >= 0, y < Self.height else { continue }
            for column in 0..<width {
                let x = sourceLeftX + column
                guard x >= 0, x < Self.width else { continue }
                copiedPlanes[row * width + column] = softwarePixelWords[y * Self.width + x] & writeMask
            }
        }
        for row in 0..<height {
            let y = destinationBottomY + row
            guard y >= 0, y < Self.height else { continue }
            for column in 0..<width {
                let x = destinationLeftX + column
                guard x >= 0, x < Self.width, let planes = copiedPlanes[row * width + column] else { continue }
                softwarePixelWords[y * Self.width + x] = softwarePixelWords[y * Self.width + x] & ~writeMask | planes
            }
        }
        changeCount &+= 1
    }
}

// MARK: Saved states

extension ExpressGraphicsFrameBuffer {
    mutating func transferState(_ state: MachineState) {
        // The same whether Metal or the CPU draws.
        if let renderer {
            renderer.transferState(state)
        } else {
            state("pixels", &softwarePixelWords)
            if hasDepthPlanes { state("depths", &softwareDepthWords) }
        }
        state("changeCount", &changeCount)
    }
}
