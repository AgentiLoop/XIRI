// ExpressGraphicsDepthPlanes.swift
// The Z option of the GR2 board (an XS24Z): 24 more planes a pixel that hold
// a depth, or twenty bits of depth and four of stencil, or a second picture
// (IRIS GL's zdraw). A word keeps the depth in its low bits and the stencil
// in bits 23...20. Depths are signed 24-bit numbers without stencil planes.
// Facts: techomancer/gr2 HQ2.h and RE3.h (BSD-3-Clause, no code copied) and
// what IRIX 5.3's libgl sends. Taking depths from one plane a polygon, and
// the rounding, are model choices. The Metal shader (gr2Passes) repeats this
// file's arithmetic exactly.

struct ExpressGraphicsDepthStyle: Equatable, Codable {
    var testsDepth = false, testsStencil = false
    /// Colours go to these planes, under the depth write mask, as well as
    /// to the picture under its own.
    var drawsIntoDepthPlanes = false
    var clearsDepth = false, clearsStencil = false
    var hasStencilPlanes = false
    /// Never, less, equal, less or equal, greater, not equal, greater or
    /// equal, always; the new value on the left.
    var depthFunction: UInt32 = 3, depthWriteMask: UInt32 = 0xff_ffff
    var stencilReference: UInt32 = 0, stencilFunction: UInt32 = 7, stencilMask: UInt32 = 0
    /// 0 keep, 1 invert, 2 zero, 3 replace, 4 increment, 5 decrement.
    var stencilFailOperation: UInt32 = 0, depthFailOperation: UInt32 = 0, passOperation: UInt32 = 0
    var stencilWriteMask: UInt32 = 15

    var isActive: Bool { testsDepth || testsStencil || drawsIntoDepthPlanes || clearsDepth || clearsStencil }
    var depthPlaneMask: UInt32 { hasStencilPlanes ? 0x0f_ffff : 0xff_ffff }

    var shaderWords: [UInt32] {
        [(testsDepth ? 1 : 0) | (testsStencil ? 2 : 0) | (drawsIntoDepthPlanes ? 4 : 0) | (clearsDepth ? 8 : 0)
            | (clearsStencil ? 16 : 0) | (hasStencilPlanes ? 32 : 0),
         depthFunction & 7, depthWriteMask & depthPlaneMask, stencilReference & 15, stencilFunction & 7, stencilMask & 15,
         stencilFailOperation, depthFailOperation, passOperation, stencilWriteMask & 15]
    }

    private static func compare(_ function: UInt32, _ new: Int32, _ there: Int32) -> Bool {
        (function & 1 != 0 && new < there) || (function & 2 != 0 && new == there) || (function & 4 != 0 && new > there)
    }

    private func applying(_ operation: UInt32, to word: UInt32) -> UInt32 {
        let there = (word >> 20) & 15, result: UInt32
        switch operation {
        case 1: result = ~there & 15
        case 2: result = 0
        case 3: result = stencilReference & 15
        case 4: result = min(there + 1, 15)
        case 5: result = there == 0 ? 0 : there - 1
        default: result = there
        }
        let mask = stencilWriteMask & 15
        return word & ~(mask << 20) | (result & mask) << 20
    }

    /// Whether the pixel is drawn. Changes the depth and stencil it keeps.
    func passes(depth: Float, word: inout UInt32) -> Bool {
        let new = Int32(depth.rounded(.down)), writeMask = depthWriteMask & depthPlaneMask
        if clearsStencil { word = applying(3, to: word) }
        if clearsDepth { word = word & ~writeMask | UInt32(bitPattern: new) & writeMask }
        if testsStencil {
            let there = (word >> 20) & stencilMask & 15
            guard Self.compare(stencilFunction, Int32(stencilReference & stencilMask & 15), Int32(there)) else {
                word = applying(stencilFailOperation, to: word)
                return false
            }
        }
        if testsDepth {
            let there = hasStencilPlanes ? Int32(word & 0x0f_ffff) : Int32(bitPattern: word << 8) >> 8
            guard Self.compare(depthFunction, new, there) else {
                if testsStencil { word = applying(depthFailOperation, to: word) }
                return false
            }
            word = word & ~writeMask | UInt32(bitPattern: new) & writeMask
        }
        if testsStencil { word = applying(passOperation, to: word) }
        return true
    }
}

/// The depth of a primitive as a function of the pixel.
struct ExpressGraphicsDepthPlane: Equatable, Codable {
    var originX: Float = 0, originY: Float = 0
    var depth: Float
    var slopeX: Float = 0, slopeY: Float = 0
    var lowest: Float, highest: Float

    init(depth: Float) {
        let depth = Self.representable(depth)
        (self.depth, lowest, highest) = (depth, depth, depth)
    }

    init(originX: Float, originY: Float, depth: Float, slopeX: Float, slopeY: Float, lowest: Float, highest: Float) {
        func number(_ value: Float) -> Float { value.isFinite ? value : 0 }
        (self.originX, self.originY, self.depth) = (originX, originY, number(depth))
        (self.slopeX, self.slopeY) = (number(slopeX), number(slopeY))
        (self.lowest, self.highest) = (Self.representable(lowest), Self.representable(highest))
    }

    private static func representable(_ value: Float) -> Float { value.isNaN ? 0 : min(0x7f_ffff, max(-0x80_0000, value)) }

    func depth(x: Int, y: Int) -> Float {
        min(highest, max(lowest, depth + (Float(x) + 0.5 - originX) * slopeX + (Float(y) + 0.5 - originY) * slopeY))
    }

    var shaderWords: [UInt32] { [originX, originY, depth, slopeX, slopeY, lowest, highest].map { $0.bitPattern } }
}
