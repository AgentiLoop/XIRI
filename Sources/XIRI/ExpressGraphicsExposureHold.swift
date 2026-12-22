// ExpressGraphicsExposureHold.swift
// Hides unfinished repaints from the host's window. When a window opens or
// closes, the X server gives the uncovered pixels another pixel format at
// once; what they hold until their new owner paints was stored in the old
// format and shows in wrong colours (a colour index read as red, say). The
// owner may then clear and redraw all of its window, not just that part.
// Both are held back: such pixels keep the colour the host showed last until
// the repaint has settled. Everything else stays live. This is a host
// convenience, not GR2 behaviour; guest pixels and readbacks are untouched.

import Foundation

struct ExpressGraphicsExposureHold {
    /// No drawing for this long ends a repaint that covered the pixels.
    static let settledInterval: TimeInterval = 0.2
    /// The same where part of them was never painted; that part stays held.
    static let partlySettledInterval: TimeInterval = 0.5
    /// Painted pixels are shown after this long even under constant drawing.
    static let longestPaintedHold: TimeInterval = 2.5
    /// Then even pixels nobody painted are shown as they are.
    static let longestHold: TimeInterval = 4
    /// A program may clear and redraw its window several times while it starts
    /// or repaints. For this long after the uncovering, drawing over a good
    /// part of the screen in the uncovered format is held until it settles.
    static let followUpInterval: TimeInterval = 6
    static let followUpScreenFraction = 50

    private enum State {
        static let live: UInt8 = 0, unpainted: UInt8 = 1, painted: UInt8 = 2
        /// In the pixel format of the uncovered part, and painted meanwhile.
        static let repainted: UInt8 = 3
    }

    private let count: Int
    /// Colours last shown, without cursor, overlay and popup planes.
    private var shown: [UInt32]
    private var formats: [UInt8]
    private var states: [UInt8]
    /// What the shown colour of an unpainted pixel was stored as.
    private var shownFormats: [UInt8]
    private var hasPreviousFrame = false
    private var isUncoveredFormat = [Bool](repeating: false, count: 256)
    private var start: TimeInterval = 0, lastPainting: TimeInterval = 0, uncoveredAt: TimeInterval = 0
    private var awaitsFollowUp = false
    /// While true the next frame may differ though the guest draws nothing.
    private(set) var isHolding = false

    init(pixelCount: Int) {
        count = pixelCount
        shown = [UInt32](repeating: 0, count: pixelCount)
        formats = [UInt8](repeating: 0, count: pixelCount)
        states = [UInt8](repeating: 0, count: pixelCount)
        shownFormats = states
    }

    /// colors: the composed frame, changed in place. planes: the same without
    /// cursor, overlay and popup planes. formats: pixel format, 0 with video
    /// off. painted: not 0 where the guest drew since the frame before.
    mutating func apply(colors: UnsafeMutablePointer<UInt32>, planes: UnsafePointer<UInt32>,
                        formats newFormats: UnsafePointer<UInt8>, painted: UnsafePointer<UInt8>, now: TimeInterval) {
        let formatsChanged = memcmp(formats, newFormats, count) != 0
        let hasVideo = hasPreviousFrame && newFormats[0] != 0 && formats[0] != 0
        if awaitsFollowUp, now - uncoveredAt >= Self.followUpInterval { forgetUncovering() }
        guard hasVideo, isHolding || formatsChanged || isFollowUp(formats: newFormats, painted: painted) else {
            if !hasVideo { endHold(); forgetUncovering() }
            hasPreviousFrame = true
            memcpy(&shown, planes, count * 4)
            if formatsChanged { memcpy(&formats, newFormats, count) }
            return
        }
        if !isHolding {
            isHolding = true
            start = now
            lastPainting = now
        }
        if formatsChanged { uncoveredAt = now }
        let count = self.count, age = now - start
        var uncoveredCount = 0, paintedCount = 0, isPainting = formatsChanged
        states.withUnsafeMutableBufferPointer { states in
            if formatsChanged {
                formats.withUnsafeMutableBufferPointer { formats in
                    for index in 0..<count where formats[index] != newFormats[index] {
                        if states[index] != State.unpainted {
                            shownFormats[index] = formats[index]
                            states[index] = State.unpainted
                        } else if shownFormats[index] == newFormats[index] {
                            // Changed back unpainted: a half-written display table.
                            states[index] = State.live
                        }
                        formats[index] = newFormats[index]
                        if states[index] != State.live { isUncoveredFormat[Int(newFormats[index])] = true }
                    }
                }
            }
            for index in 0..<count {
                if painted[index] != 0 {
                    switch states[index] {
                    case State.unpainted: states[index] = State.painted; isPainting = true
                    case State.live:
                        if age < Self.longestPaintedHold, isUncoveredFormat[Int(newFormats[index])] {
                            states[index] = State.repainted
                            isPainting = true
                        }
                    default: isPainting = true
                    }
                }
                if states[index] == State.unpainted { uncoveredCount += 1 }
                if states[index] == State.painted { uncoveredCount += 1; paintedCount += 1 }
            }
        }
        if isPainting { lastPainting = now }
        let quiet = now - lastPainting
        let showsPainted = age >= Self.longestPaintedHold || quiet >= Self.partlySettledInterval
            || quiet >= Self.settledInterval && paintedCount * 20 >= uncoveredCount * 19
        let showsAll = age >= Self.longestHold
        var heldCount = 0
        states.withUnsafeMutableBufferPointer { states in
            shown.withUnsafeMutableBufferPointer { shown in
                for index in 0..<count {
                    let state = states[index]
                    if state == State.live || showsAll || showsPainted && state != State.unpainted {
                        states[index] = State.live
                        shown[index] = planes[index]
                    } else {
                        heldCount += 1
                        // The cursor, overlays and popups stay visible on top.
                        if colors[index] == planes[index] { colors[index] = shown[index] }
                    }
                }
            }
        }
        guard heldCount == 0 else { return }
        endHold()
        // A program that never paused is animating; leave it alone.
        awaitsFollowUp = age < Self.longestPaintedHold
        if !awaitsFollowUp { forgetUncovering() }
    }

    private func isFollowUp(formats: UnsafePointer<UInt8>, painted: UnsafePointer<UInt8>) -> Bool {
        guard awaitsFollowUp else { return false }
        var paintedCount = 0
        for index in 0..<count where painted[index] != 0 && isUncoveredFormat[Int(formats[index])] { paintedCount += 1 }
        return paintedCount * Self.followUpScreenFraction >= count
    }

    private mutating func endHold() {
        guard isHolding else { return }
        isHolding = false
        for index in states.indices { states[index] = State.live }
    }

    private mutating func forgetUncovering() {
        awaitsFollowUp = false
        for index in isUncoveredFormat.indices { isUncoveredFormat[index] = false }
    }
}
