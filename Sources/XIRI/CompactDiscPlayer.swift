// CompactDiscPlayer.swift — the CD-ROM drive as a CD player: it plays by
// itself, through its own headphone and line jacks, while the computer only
// tells it what to play. Commands follow SCSI-2 (X3.131-1994, chapter 14) and,
// for AUDIO TRACK SEARCH, what IRIX 5.3's CD audio library sends to a drive
// that calls itself TOSHIBA.

import Foundation

struct CompactDiscPlayer: Codable {
    /// Values are SCSI-2's audio status codes.
    enum State: UInt8, Codable { case playing = 0x11, paused = 0x12, completed = 0x13, idle = 0x15 }

    private(set) var state = State.idle
    /// The sector under the laser.
    private(set) var position = 0
    private var end = 0
    /// When the next sector is due, in seconds of the clock given to `sectorDue`.
    private var nextSectorTime: Double?

    /// Plays audio from `start` up to `end`, or stops at a data track before
    /// it; false if there is no audio at `start`.
    mutating func play(_ disc: CompactDisc, from start: Int, to end: Int, paused: Bool = false) -> Bool {
        guard var track = disc.track(at: start), track.isAudio else { return false }
        while disc.end(of: track) < end, let next = disc.track(at: disc.end(of: track)), next.isAudio { track = next }
        position = start
        self.end = min(end, disc.end(of: track))
        state = paused ? .paused : start < self.end ? .playing : .idle
        nextSectorTime = nil
        return true
    }

    /// False if nothing is being played.
    mutating func setPaused(_ paused: Bool) -> Bool {
        guard state == .playing || state == .paused else { return false }
        state = paused ? .paused : .playing
        nextSectorTime = nil
        return true
    }

    mutating func stop(at position: Int? = nil) {
        state = .idle
        self.position = position ?? self.position
    }

    /// Reports a finished play once, as SCSI-2 has it.
    mutating func takeStatus() -> UInt8 {
        defer { if state == .completed { state = .idle } }
        return state.rawValue
    }

    /// The sector that is due at `time`, if any; the caller plays it.
    mutating func sectorDue(at time: Double) -> Int? {
        guard state == .playing else { return nil }
        guard position < end else { state = .completed; return nil }
        // Start now; and after a pause of the host, or a change of clocks, go on from here.
        let due = nextSectorTime.flatMap { abs(time - $0) < 1 ? $0 : nil } ?? time
        nextSectorTime = due
        guard time >= due else { return nil }
        nextSectorTime = due + 1 / Double(CompactDisc.sectorsPerSecond)
        defer { position += 1 }
        return position
    }
}
