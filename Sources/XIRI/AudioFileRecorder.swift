// AudioFileRecorder.swift — what the audio system plays, at one sample rate:
// for the host's loudspeaker and for sound files.

import Foundation

/// Converts frames that arrive at the guest's changing rates to a fixed one
/// by linear interpolation.
public struct AudioRateConverter {
    public let outputRate: Double
    private var previous: (Float, Float) = (0, 0)
    /// Output instant of the next frame after `previous`, in input frames.
    private var position = 0.0

    public init(outputRate: Double) { self.outputRate = outputRate }

    public mutating func convert(left: Float, right: Float, sampleRate: Double, _ body: (Float, Float) -> Void) {
        let step = sampleRate / outputRate
        while position < 1 {
            let t = Float(position)
            body(previous.0 + (left - previous.0) * t, previous.1 + (right - previous.1) * t)
            position += step
        }
        position -= 1
        previous = (left, right)
    }
}

/// A sixteen-bit stereo WAVE file at 48 kHz, playable after every flush.
public final class AudioFileRecorder {
    public static let sampleRate = 48000
    private let file: FileHandle
    private var converter = AudioRateConverter(outputRate: Double(sampleRate))
    private var pending = Data()
    private var dataByteCount = 0

    public init?(path: String) {
        guard FileManager.default.createFile(atPath: path, contents: Self.header(dataByteCount: 0)),
              let file = FileHandle(forWritingAtPath: path) else { return nil }
        self.file = file
        file.seekToEndOfFile()
    }

    public func append(left: Float, right: Float, sampleRate: Double) {
        converter.convert(left: left, right: right, sampleRate: sampleRate) { left, right in
            for sample in [left, right] {
                let value = UInt16(bitPattern: Int16(max(-32768, min(32767, (sample * 32768).rounded()))))
                pending.append(UInt8(value & 0xff)); pending.append(UInt8(value >> 8))
            }
        }
        if pending.count >= 1 << 16 { flush() }
    }

    public func flush() {
        file.write(pending)
        dataByteCount += pending.count
        pending.removeAll(keepingCapacity: true)
        file.seek(toFileOffset: 0)
        file.write(Self.header(dataByteCount: dataByteCount))
        file.seekToEndOfFile()
    }

    private static func header(dataByteCount: Int) -> Data {
        var header = Data()
        func text(_ value: String) { header.append(contentsOf: value.utf8) }
        func number(_ value: Int, _ byteCount: Int) { for byte in 0..<byteCount { header.append(UInt8(truncatingIfNeeded: value >> (8 * byte))) } }
        text("RIFF"); number(36 + dataByteCount, 4); text("WAVEfmt "); number(16, 4); number(1, 2); number(2, 2)
        number(sampleRate, 4); number(sampleRate * 4, 4); number(4, 2); number(16, 2); text("data"); number(dataByteCount, 4)
        return header
    }
}

/// The digital output as WAVE files, 24-bit stereo, every sample as sent. A
/// file has one rate, so a change of rate starts another: name-2.wav...
public final class DigitalAudioFileRecorder {
    private let path: String
    private var file: FileHandle?, sampleRate = 0, fileCount = 0
    private var pending = Data(), dataByteCount = 0

    /// nil when the first file cannot be written.
    public init?(path: String) {
        self.path = path
        guard FileManager.default.createFile(atPath: path, contents: nil) else { return nil }
    }

    public func append(_ frame: SIMD2<Int32>, sampleRate: Double) {
        let rate = Int(sampleRate.rounded())
        if rate != self.sampleRate || file == nil { startFile(sampleRate: rate) }
        for sample in [frame.x, frame.y] { for shift: Int32 in [0, 8, 16] { pending.append(UInt8(truncatingIfNeeded: sample >> shift)) } }
        if pending.count >= 1 << 16 { flush() }
    }

    private func startFile(sampleRate: Int) {
        flush()
        self.sampleRate = sampleRate
        fileCount += 1; dataByteCount = 0
        let url = URL(fileURLWithPath: path)
        let name = fileCount == 1 ? path : url.deletingPathExtension().path + "-\(fileCount)." + (url.pathExtension.isEmpty ? "wav" : url.pathExtension)
        FileManager.default.createFile(atPath: name, contents: header())
        file = FileHandle(forWritingAtPath: name)
        file?.seekToEndOfFile()
    }

    public func flush() {
        guard let file, !pending.isEmpty else { return }
        file.write(pending)
        dataByteCount += pending.count
        pending.removeAll(keepingCapacity: true)
        file.seek(toFileOffset: 0)
        file.write(header())
        file.seekToEndOfFile()
    }

    private func header() -> Data {
        var header = Data()
        func text(_ value: String) { header.append(contentsOf: value.utf8) }
        func number(_ value: Int, _ byteCount: Int) { for byte in 0..<byteCount { header.append(UInt8(truncatingIfNeeded: value >> (8 * byte))) } }
        text("RIFF"); number(36 + dataByteCount, 4); text("WAVEfmt "); number(16, 4); number(1, 2); number(2, 2)
        number(sampleRate, 4); number(sampleRate * 6, 4); number(6, 2); number(24, 2); text("data"); number(dataByteCount, 4)
        return header
    }
}
