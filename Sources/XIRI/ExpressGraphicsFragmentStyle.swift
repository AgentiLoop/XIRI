// ExpressGraphicsFragmentStyle.swift
// How a graphics program's colours become frame buffer planes: the visual's
// packing, blending with what is there, and dithering of narrow components.
// Blend factor codes: techomancer/gr2 HQ2.h (0x025, 0x026), checked against
// what IRIX 5.3's blendfunction sends. The eight-bit blend arithmetic and the
// 4 x 4 ordered dither are model choices; the GE7 microcode is not decoded.
// The Metal shader (gr2Finished) repeats this file's arithmetic exactly.

struct ExpressGraphicsFragmentStyle: Equatable {
    /// As sent with command 0x004; 8 and above carry an index.
    var visualType: UInt32 = 4
    var auxiliaryPlaneWriteMask: UInt32 = 0
    var colorPlaneWriteMask: UInt32 = 0x00ff_ffff
    var blends = false
    /// 0 zero, 1 one, 2 the other colour, 3 one minus it, 4 source alpha,
    /// 5 one minus it.
    var sourceFactor: UInt32 = 1, destinationFactor: UInt32 = 0
    var dithers = false

    var isColorIndexVisual: Bool { visualType >= 8 }
    var writeMask: UInt32 {
        visualType == 8 || visualType == 11 ? auxiliaryPlaneWriteMask << 24 : colorPlaneWriteMask
    }
    /// The stored word depends on the pixel as well as on the colour.
    var dependsOnPixel: Bool { !isColorIndexVisual && (blends || (dithers && visualType <= 2)) }

    /// The buffer of a two-buffer visual that is being drawn.
    var drawnBuffer: UInt32 {
        let frontPlanes: UInt32 = visualType == 2 ? 0xfff : visualType == 1 ? 0xff : visualType == 0 ? 0xf : 0x00ff_ffff
        return colorPlaneWriteMask & frontPlanes == 0 && visualType <= 2 ? 1 : 0
    }

    /// Bit 0 always; 1 blend; 2 dither; 3 buffer; then the factors, the
    /// visual and the auxiliary planes, four bits each.
    var shaderWord: UInt32 {
        1 | (blends && !isColorIndexVisual ? 2 : 0) | (dithers ? 4 : 0) | drawnBuffer << 3
            | (sourceFactor & 15) << 4 | (destinationFactor & 15) << 8 | (visualType & 15) << 12
            | (auxiliaryPlaneWriteMask & 15) << 16
    }

    /// A component as the board quantises it: 256 steps, 255 at the top.
    static func eightBitComponent(_ value: Float) -> UInt32 {
        UInt32(min(255, max(0, (value * 256).rounded(.down))))
    }

    /// Red in the low byte to alpha in the high one, or the colour index.
    func packed(_ color: SIMD4<Float>) -> UInt32 {
        if isColorIndexVisual { return UInt32(min(4095, max(0, color.x.rounded()))) }
        return Self.eightBitComponent(color.x) | Self.eightBitComponent(color.y) << 8
            | Self.eightBitComponent(color.z) << 16 | Self.eightBitComponent(color.w) << 24
    }

    private static let ditherThresholds: [UInt32] = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5]

    /// The planes of a colour that needs no look at the pixel.
    func planes(_ packed: UInt32) -> UInt32 { planes(packed, threshold: nil) }

    private func planes(_ packed: UInt32, threshold: UInt32?) -> UInt32 {
        func narrowed(_ shift: UInt32, _ bits: UInt32) -> UInt32 {
            let value = (packed >> shift) & 0xff, dropped = 8 - bits
            let step = value >> dropped
            guard let threshold, step < (1 << bits) - 1,
                  ((value & ((1 << dropped) - 1)) * 16) >> dropped > threshold else { return step }
            return step + 1
        }
        switch visualType {
        case 8: return (packed & 0xf) << 24
        case 11: return (auxiliaryPlaneWriteMask & 0xc != 0 ? (packed << 2) & 0xc : packed & 3) << 24
        case 9: return (packed & 0xff) * 0x0101
        case 10: return (packed & 0xfff) * 0x1001
        // Red bit 3, green bits 2...1, blue bit 0, in both four-bit buffers.
        case 0: return (narrowed(0, 1) << 3 | narrowed(8, 2) << 1 | narrowed(16, 1)) * 0x11
        // Red bits 7...5, blue 4...3, green 2...0, in both eight-bit buffers.
        case 1: return (narrowed(0, 3) << 5 | narrowed(16, 2) << 3 | narrowed(8, 3)) * 0x0101
        // Four bits each, red lowest, in both twelve-bit buffers.
        case 2: return (narrowed(0, 4) | narrowed(8, 4) << 4 | narrowed(16, 4) << 8) * 0x1001
        default: return packed & 0x00ff_ffff
        }
    }

    /// A frame buffer word's colour in eight-bit components, red lowest;
    /// narrower ones widened by repetition.
    static func color(ofFrameBufferWord word: UInt32, visualType: UInt32, buffer: UInt32) -> UInt32 {
        switch visualType {
        case 0:
            let pixel = (word >> (4 * buffer)) & 0xf
            return (pixel >> 3) * 0xff | (((pixel >> 1) & 3) * 0x55) << 8 | ((pixel & 1) * 0xff) << 16
        case 1:
            let pixel = (word >> (8 * buffer)) & 0xff
            let red = pixel >> 5, blue = (pixel >> 3) & 3, green = pixel & 7
            return (red << 5 | red << 2 | red >> 1) | (green << 5 | green << 2 | green >> 1) << 8 | (blue * 0x55) << 16
        case 2:
            let pixel = (word >> (12 * buffer)) & 0xfff
            return (pixel & 0xf) * 0x11 | (((pixel >> 4) & 0xf) * 0x11) << 8 | ((pixel >> 8) * 0x11) << 16
        default:
            return word & 0x00ff_ffff
        }
    }

    /// The planes to store for a packed colour at a pixel that holds `word`.
    func finished(_ packed: UInt32, over word: UInt32, x: Int, y: Int) -> UInt32 {
        guard dependsOnPixel else { return planes(packed) }
        var result = packed
        if blends {
            let there = Self.color(ofFrameBufferWord: word, visualType: visualType, buffer: drawnBuffer)
            let alpha = packed >> 24
            func scaled(_ value: UInt32, by code: UInt32, other: UInt32) -> UInt32 {
                switch code {
                case 0: return 0
                case 2: return value * other
                case 3: return value * (255 - other)
                case 4: return value * alpha
                case 5: return value * (255 - alpha)
                default: return value * 255
                }
            }
            result = 0
            for shift: UInt32 in [0, 8, 16] {
                let source = (packed >> shift) & 0xff, destination = (there >> shift) & 0xff
                let sum = scaled(source, by: sourceFactor, other: destination)
                    + scaled(destination, by: destinationFactor, other: source)
                result |= min(255, (sum + 127) / 255) << shift
            }
        }
        return planes(result, threshold: dithers ? Self.ditherThresholds[(y & 3) * 4 + (x & 3)] : nil)
    }
}
