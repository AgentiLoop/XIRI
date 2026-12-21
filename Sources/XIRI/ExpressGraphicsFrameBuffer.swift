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

    /// Row 0 is the bottom scanline, as in the board's drawing coordinates.
    private(set) var pixelWords = [UInt32](repeating: 0, count: width * height)
    /// Advances whenever a pixel may have changed.
    private(set) var changeCount: UInt64 = 0

    func pixelWord(x: Int, y: Int) -> UInt32 {
        pixelWords[y * Self.width + x]
    }

    /// Stores into the 24 pixel planes of every pixel of an inclusive box.
    /// The box is clipped to the screen; the other planes are kept.
    mutating func fillPixelPlanes(leftX: Int, bottomY: Int, rightX: Int, topY: Int, value: UInt32) {
        let firstX = max(leftX, 0), lastX = min(rightX, Self.width - 1)
        let firstY = max(bottomY, 0), lastY = min(topY, Self.height - 1)
        guard firstX <= lastX, firstY <= lastY else { return }
        let planes = value & Self.pixelPlaneMask
        for y in firstY...lastY {
            for index in (y * Self.width + firstX)...(y * Self.width + lastX) {
                pixelWords[index] = pixelWords[index] & ~Self.pixelPlaneMask | planes
            }
        }
        changeCount &+= 1
    }

    /// Copies the pixel planes of a box to another place. The whole source is
    /// read before anything is stored, so the two boxes may overlap. Source
    /// pixels off the screen are not copied; destination pixels off the
    /// screen are not stored.
    mutating func copyPixelPlanes(sourceLeftX: Int, sourceBottomY: Int, width: Int, height: Int,
                                  destinationLeftX: Int, destinationBottomY: Int) {
        guard width > 0, height > 0, width <= Self.width, height <= Self.height else { return }
        var copiedPlanes = [UInt32?](repeating: nil, count: width * height)
        for row in 0..<height {
            let y = sourceBottomY + row
            guard y >= 0, y < Self.height else { continue }
            for column in 0..<width {
                let x = sourceLeftX + column
                guard x >= 0, x < Self.width else { continue }
                copiedPlanes[row * width + column] = pixelWords[y * Self.width + x] & Self.pixelPlaneMask
            }
        }
        for row in 0..<height {
            let y = destinationBottomY + row
            guard y >= 0, y < Self.height else { continue }
            for column in 0..<width {
                let x = destinationLeftX + column
                guard x >= 0, x < Self.width, let planes = copiedPlanes[row * width + column] else { continue }
                pixelWords[y * Self.width + x] = pixelWords[y * Self.width + x] & ~Self.pixelPlaneMask | planes
            }
        }
        changeCount &+= 1
    }
}
