// AudioInput.swift — sound from the host for the audio system's inputs.

import Foundation

/// Brings frames of one rate to another, frame by frame, through a windowed
/// sinc that also keeps out what the lower rate cannot carry. The converters
/// of the real board filter their inputs too; without it a microphone at
/// 48 kHz would fold back into an 8 kHz recording.
public struct AudioInputResampler {
    /// Zero crossings of the sinc on each side, and table steps between two.
    private static let crossings = 16, stepsPerCrossing = 256

    private var inputRate = 0.0, outputRate = 0.0
    /// One side of the kernel, over `crossings` crossings.
    private static let kernel: [Float] = (0...crossings * stepsPerCrossing + 1).map { index in
        let x = Double(index) / Double(stepsPerCrossing), edge = x / Double(crossings)
        guard edge < 1 else { return 0 }
        let window = 0.42 + 0.5 * cos(.pi * edge) + 0.08 * cos(2 * .pi * edge)
        return Float((x == 0 ? 1 : sin(.pi * x) / (.pi * x)) * window)
    }
    /// The last frames, as a ring; `position` lies between its middle two.
    private var frames = [SIMD2<Float>](), newest = 0
    private var position = 0.0, cutoff = 1.0

    public init() {}

    private mutating func setRates(input: Double, output: Double) {
        (inputRate, outputRate) = (input, output)
        // A little below half the lower rate, where the slope of the filter is.
        cutoff = 0.92 * min(1, output / input)
        let count = 2 * Int((Double(Self.crossings) / cutoff).rounded(.up)) + 2
        if frames.count != count { frames = [SIMD2<Float>](repeating: .zero, count: count); newest = 0; position = 0 }
    }

    /// The next frame at the output rate; `next` gives those at the input rate.
    public mutating func frame(inputRate: Double, outputRate: Double, next: () -> SIMD2<Float>) -> SIMD2<Float> {
        if inputRate != self.inputRate || outputRate != self.outputRate { setRates(input: inputRate, output: outputRate) }
        position += inputRate / outputRate
        while position >= 1 {
            newest = newest + 1 == frames.count ? 0 : newest + 1
            frames[newest] = next()
            position -= 1
        }
        var sum = SIMD2<Float>.zero, index = newest
        // Distance of the newest frame from the output instant, in frames.
        var distance = Double(frames.count / 2) - position
        for _ in frames.indices {
            let place = abs(distance) * cutoff * Double(Self.stepsPerCrossing), step = Int(place)
            if step < Self.kernel.count - 1 {
                let weight = Self.kernel[step] + (Self.kernel[step + 1] - Self.kernel[step]) * Float(place - Double(step))
                sum += frames[index] * weight
            }
            distance -= 1
            index = index == 0 ? frames.count - 1 : index - 1
        }
        return sum * Float(cutoff)
    }
}

/// Frames from a host device, which writes on its own thread and by its own
/// clock. A pause of either side costs a gap or old frames, never a growing
/// delay.
public final class AudioInputBuffer {
    private static let capacity = 1 << 15
    private let lock = NSLock()
    private var frames = [SIMD2<Float>](repeating: .zero, count: capacity)
    private var writePosition = 0, readPosition = 0, isFilling = true
    private let reserve: Int
    private(set) public var receivedFrameCount = 0, gapCount = 0, droppedFrameCount = 0

    /// `reserve` frames are gathered before the first is given out.
    public init(reserve: Int) { self.reserve = min(reserve, Self.capacity / 8) }

    public func append(count: Int, _ frame: (Int) -> SIMD2<Float>) {
        lock.lock(); defer { lock.unlock() }
        for index in 0..<count { frames[(writePosition + index) & (Self.capacity - 1)] = frame(index) }
        writePosition += count
        receivedFrameCount += count
        if writePosition - readPosition > 4 * reserve {
            droppedFrameCount += writePosition - reserve - readPosition
            readPosition = writePosition - reserve
        }
    }

    /// Silence while there is nothing.
    public func next() -> SIMD2<Float> {
        lock.lock(); defer { lock.unlock() }
        if isFilling {
            guard writePosition - readPosition >= reserve, reserve > 0 else { return .zero }
            isFilling = false
        }
        guard readPosition < writePosition else { isFilling = true; gapCount += 1; return .zero }
        defer { readPosition += 1 }
        return frames[readPosition & (Self.capacity - 1)]
    }
}
