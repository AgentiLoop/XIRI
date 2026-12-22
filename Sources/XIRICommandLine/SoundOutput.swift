// SoundOutput.swift — plays the audio system's output on the Mac.

import AVFoundation
import XIRI

/// Frames go in on the emulation thread and out on the audio thread, through
/// a ring that starts playing once it holds a little reserve.
final class SoundOutput {
    private static let capacity = 1 << 15
    /// 60 ms, against the emulator's pauses; and the most kept, 250 ms.
    private static let reserve = 2880, largestBacklog = 12000

    private let engine = AVAudioEngine()
    private var converter = AudioRateConverter(outputRate: 48000)
    private var lock = os_unfair_lock_s()
    private var samples = [(Float, Float)](repeating: (0, 0), count: capacity)
    private var writePosition = 0, readPosition = 0
    private var isFilling = true
    private(set) var playedFrameCount = 0, underrunCount = 0, droppedFrameCount = 0

    init?() {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2) else { return nil }
        let source = AVAudioSourceNode(format: format) { [unowned self] _, _, frameCount, buffers in
            render(Int(frameCount), UnsafeMutableAudioBufferListPointer(buffers))
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch {
            FileHandle.standardError.write("xiri: no sound: \(error.localizedDescription)\n".data(using: .utf8)!)
            return nil
        }
        // The engine stops when the output device changes.
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak engine] _ in
            try? engine?.start()
        }
    }

    func append(left: Float, right: Float, sampleRate: Double) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        converter.convert(left: left, right: right, sampleRate: sampleRate) { left, right in
            guard writePosition - readPosition < Self.largestBacklog else { droppedFrameCount += 1; return }
            samples[writePosition & (Self.capacity - 1)] = (left, right)
            writePosition += 1
        }
    }

    private func render(_ frameCount: Int, _ buffers: UnsafeMutableAudioBufferListPointer) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        if isFilling, writePosition - readPosition >= Self.reserve { isFilling = false }
        let left = buffers[0].mData!.assumingMemoryBound(to: Float.self)
        let right = buffers[1].mData!.assumingMemoryBound(to: Float.self)
        for frame in 0..<frameCount {
            if !isFilling, readPosition == writePosition { isFilling = true; underrunCount += 1 }
            guard !isFilling else { left[frame] = 0; right[frame] = 0; continue }
            (left[frame], right[frame]) = samples[readPosition & (Self.capacity - 1)]
            readPosition += 1
            playedFrameCount += 1
        }
    }

    var diagnosticSummary: String {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return "  played on the host: \(playedFrameCount) frames, \(underrunCount) gaps, \(droppedFrameCount) dropped\n"
    }
}
