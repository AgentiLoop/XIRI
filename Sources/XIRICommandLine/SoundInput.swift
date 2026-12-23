// SoundInput.swift — what the guest hears at its microphone and line jacks:
// a sound file, or the Mac's own audio input.

import AVFoundation
import CoreAudio
import XIRI

protocol SoundInput: AnyObject {
    /// The next frame at the guest's sample rate, on the emulation thread.
    func nextFrame(sampleRate: Double) -> SIMD2<Float>
    var diagnosticSummary: String { get }
}

/// A sound file of any kind the Mac can read, over and over.
final class SoundFileInput: SoundInput {
    private let frames: [SIMD2<Float>], name: String
    let fileRate: Double
    private var position = 0
    private var resampler = AudioInputResampler()

    init?(path: String) {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil, buffer.frameLength > 0, let channels = buffer.floatChannelData else { return nil }
        let right = file.processingFormat.channelCount > 1 ? 1 : 0
        frames = (0..<Int(buffer.frameLength)).map { SIMD2(channels[0][$0], channels[right][$0]) }
        fileRate = file.processingFormat.sampleRate
        name = path
    }

    func nextFrame(sampleRate: Double) -> SIMD2<Float> {
        resampler.frame(inputRate: fileRate, outputRate: sampleRate, next: nextFileFrame)
    }

    func nextFileFrame() -> SIMD2<Float> {
        defer { position = position + 1 == frames.count ? 0 : position + 1 }
        return frames[position]
    }

    var diagnosticSummary: String { "  input from \(name)\n" }
}

/// A cable from the CD-ROM drive's audio jacks to the guest's line input.
final class CompactDiscInput: SoundInput {
    /// Four sectors, against the drive's and the converter's different steps.
    private let buffer = AudioInputBuffer(reserve: 4 * 588)
    private var resampler = AudioInputResampler()

    func append(_ sector: [UInt8]) {
        let frames = audioFrames(ofSector: sector)
        buffer.append(count: frames.count) { frames[$0] }
    }

    func nextFrame(sampleRate: Double) -> SIMD2<Float> {
        resampler.frame(inputRate: 44100, outputRate: sampleRate, next: buffer.next)
    }

    var diagnosticSummary: String {
        "  input from the CD-ROM drive: \(buffer.receivedFrameCount) frames, \(buffer.gapCount) gaps, \(buffer.droppedFrameCount) dropped\n"
    }
}

/// The frames of CD audio, -1...1.
func audioFrames(ofSector sector: [UInt8]) -> [SIMD2<Float>] {
    func sample(_ index: Int) -> Float { Float(Int16(bitPattern: UInt16(sector[index]) | UInt16(sector[index + 1]) << 8)) / 32768 }
    return stride(from: 0, to: sector.count, by: 4).map { SIMD2(sample($0), sample($0 + 2)) }
}

/// A sound file as a digital source, such as a CD player: at its own rate and
/// bit for bit up to 24 bits when that is 32, 44.1 or 48 kHz, else converted
/// to 48 kHz.
func digitalSignal(fromFile path: String) -> DigitalAudioSignal? {
    guard let input = SoundFileInput(path: path) else { return nil }
    func exact(_ frame: SIMD2<Float>) -> SIMD2<Int32> {
        func sample(_ value: Float) -> Int32 { Int32(max(-8_388_608, min(8_388_607, (value * 8_388_608).rounded()))) }
        return SIMD2(sample(frame.x), sample(frame.y))
    }
    if [32000, 44100, 48000].contains(input.fileRate) {
        return DigitalAudioSignal(sampleRate: input.fileRate) { exact(input.nextFileFrame()) }
    }
    return DigitalAudioSignal(sampleRate: 48000) { exact(input.nextFrame(sampleRate: 48000)) }
}

/// The Mac's default audio input, or the one whose name contains a text. macOS asks for permission the first time;
/// until it is given, and without a device, the guest hears silence.
final class MicrophoneInput: SoundInput {
    private let engine = AVAudioEngine()
    /// Not the main queue: without a window the emulation holds the main thread.
    private let queue = DispatchQueue(label: "xiri.microphone")
    private var buffer = AudioInputBuffer(reserve: 1), captureRate = 48000.0
    private var resampler = AudioInputResampler()
    private let stateLock = NSLock()
    private var observer: NSObjectProtocol?
    private let deviceName: String?

    init(deviceName: String?) {
        self.deviceName = deviceName
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            guard granted else {
                Self.report("macOS does not allow the microphone; see System Settings > Privacy & Security > Microphone")
                return
            }
            self?.queue.async { self?.start() }
        }
        // The engine stops when the input device changes.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) {
            [weak self] _ in self?.queue.async { self?.start() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    private static func report(_ text: String) { FileHandle.standardError.write("xiri: no audio input: \(text)\n".data(using: .utf8)!) }

    /// The engine follows the default device unless its unit is given another.
    private func selectDevice(named name: String) -> Bool {
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInMicrophone, .externalUnknown], mediaType: .audio,
                                                       position: .unspecified).devices
        guard let device = devices.first(where: { $0.localizedName.localizedCaseInsensitiveContains(name) }),
              let unit = engine.inputNode.audioUnit else {
            Self.report("no device named \(name); there are \(devices.map { $0.localizedName }.joined(separator: ", "))")
            return false
        }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var identifier = device.uniqueID as CFString, number = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &identifier) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &number)
        }
        guard status == noErr, AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                    &number, size) == noErr else {
            Self.report("could not use \(device.localizedName)")
            return false
        }
        return true
    }

    private func start() {
        engine.inputNode.removeTap(onBus: 0)
        if let deviceName, !selectDevice(named: deviceName) { return }
        let format = engine.inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { Self.report("no device"); return }
        // 60 ms, more than the device hands over at a time.
        let buffer = AudioInputBuffer(reserve: Int(format.sampleRate * 0.06))
        stateLock.lock(); (self.buffer, captureRate) = (buffer, format.sampleRate); stateLock.unlock()
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { captured, _ in
            guard let channels = captured.floatChannelData else { return }
            let right = captured.format.channelCount > 1 ? 1 : 0
            buffer.append(count: Int(captured.frameLength)) { SIMD2(channels[0][$0], channels[right][$0]) }
        }
        do { try engine.start() } catch { Self.report(error.localizedDescription) }
    }

    func nextFrame(sampleRate: Double) -> SIMD2<Float> {
        stateLock.lock(); let (buffer, rate) = (self.buffer, captureRate); stateLock.unlock()
        return resampler.frame(inputRate: rate, outputRate: sampleRate, next: buffer.next)
    }

    var diagnosticSummary: String {
        stateLock.lock(); defer { stateLock.unlock() }
        return "  input from the host: \(buffer.receivedFrameCount) frames, \(buffer.gapCount) gaps, \(buffer.droppedFrameCount) dropped\n"
    }
}
