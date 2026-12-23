import XCTest
@testable import XIRI

/// The audio DSP on its board, driven as the boot PROM and IRIX's hdsp
/// driver drive it: load a program into shared memory, release the reset.
final class IndigoAudioSystemTests: XCTestCase {
    private var machine: IndigoMachine!
    private var audio: IndigoAudioSystem { machine.audioSystem }
    private var instructionCount: UInt64 = 0

    override func setUpWithError() throws { machine = try IndigoMachine(configuration: .init()) }

    private func write(_ offset: UInt32, _ value: UInt32) {
        XCTAssertTrue(machine.peripheralController.writeRegister(offset: offset, byteCount: 4, value: UInt64(value)))
    }
    private func read(_ offset: UInt32) -> UInt32 {
        UInt32(truncatingIfNeeded: machine.peripheralController.readRegister(offset: offset, byteCount: 4)!)
    }
    /// The program starts at P:$E000, which the host sees at word $2000.
    private func start(_ program: [UInt32]) {
        write(0x1b0, 9)
        for (index, word) in program.enumerated() { write(0x68000 + UInt32(index) * 4, word) }
        write(0x1b0, 8)
    }
    private func run(milliseconds: Double) {
        let end = instructionCount + UInt64(milliseconds * 100_000)
        while instructionCount < end {
            instructionCount += 1000
            audio.advanceEmulatedTime(toInstructionCount: instructionCount)
        }
        XCTAssertNil(audio.processor.fault)
    }

    func testSharedMemoryHandshakeAndHostInterrupt() {
        write(0x60000, 0x00ab_cdef)
        write(0x1a4, 6)
        start([0x5cf000, 0x008000, // move y:$8000,a1
               0x5c7000, 0x008001, // move a1,y:$8001
               0x54f400, 0x000123, // move #$123,a1
               0x5c7000, 0x00ffe6, // move a1,y:$ffe6
               0x0af080, 0x00e008]) // jmp *
        run(milliseconds: 0.1)
        XCTAssertEqual(read(0x60004), 0x00ab_cdef)
        XCTAssertEqual(read(0x1a0) & 2, 2)
        XCTAssertEqual(machine.interruptController.localOneStatus & 0x10, 0x10)
        XCTAssertEqual(read(0x198), 0x123)
        write(0x1a0, ~2) // As the driver acknowledges it.
        XCTAssertEqual(read(0x1a0) & 2, 0)
        XCTAssertEqual(machine.interruptController.localOneStatus & 0x10, 0)
        XCTAssertTrue(audio.processor.isIdle, "a jump to itself waits for an event")
        write(0x1b0, 9)
        XCTAssertFalse(audio.processor.isRunning)
    }

    func testDMAMovesWordsBothWaysAndExtendsSigns() throws {
        let bus = machine.physicalAddressSpace, base: UInt32 = 0x0800_1000
        for (index, word) in [0x12_3456, 0xff80_0001, 7].enumerated() as EnumeratedSequence<[UInt32]> {
            try bus.writeWord(base + UInt32(index) * 4, word)
        }
        start([0x0af080, 0x00e000])
        write(0x180, 3); write(0x184, base & 0xffff); write(0x188, base >> 16); write(0x18c, 0xc100)
        write(0x190, 1)
        run(milliseconds: 0.1)
        XCTAssertEqual((0..<3).map { read(0x70400 + $0 * 4) }, [0x12_3456, 0x80_0001, 7])
        XCTAssertEqual(read(0x1a0) & 1, 1)
        for (control, second) in [(0x08, 0x0080_0001), (0x48, 0xff80_0001)] as [(UInt32, UInt32)] {
            write(0x1b0, control)
            write(0x184, (base & 0xffff) + 0x100)
            write(0x190, 3)
            run(milliseconds: 0.1)
            XCTAssertEqual(try bus.readWord(base + 0x100), 0x12_3456)
            XCTAssertEqual(try bus.readWord(base + 0x104), second)
        }
    }

    /// Two words a frame through the serial port, polled as the PROM does.
    func testSerialOutputRatesAndLevels() {
        var frames = [(Float, Float, Double)]()
        audio.outputFrameHandler = { frames.append(($0, $1, $2)) }
        start([0x08f4ac, 0x006000, 0x08f4ad, 0x003100, // movep to CRA, CRB
               0x08f4a4, 0x006a01, 0x08f4a4, 0x002a01, 0x08f4a4, 0x006a01, // output rate 48 kHz
               0x54f400, 0x0000ff, 0x5c7000, 0x00fffd, 0x54f400, 0x000080, 0x5c7000, 0x00fffc,
               0x54f400, 0x400000, 0x55f400, 0xc00000, // a1 0.5, b1 -0.5
               0x0aae86, 0x00e016, 0x547000, 0x00ffef, // wait for TDE, send a1
               0x0aae86, 0x00e01a, 0x557000, 0x00ffef, // wait for TDE, send b1
               0x0af080, 0x00e016])
        run(milliseconds: 100)
        XCTAssertEqual(Double(frames.count), 4800, accuracy: 4)
        let last = frames[frames.count - 1]
        XCTAssertEqual(last.0, 0.5, accuracy: 1e-6)
        XCTAssertEqual(last.1, -0.5 * 128 / 255, accuracy: 1e-6)
        XCTAssertEqual(last.2, 48000, accuracy: 0.01)
        XCTAssertGreaterThan(audio.playedFrameCount, 0)
    }

    // MARK: Input

    /// Writes converter registers as hdsp.lod does, then stores what arrives
    /// from word 0 of shared memory on. The input clock starts last.
    private func startReceiving(_ registers: [UInt32]) {
        var program: [UInt32] = [0x08f4ac, 0x006000, 0x08f4ad, 0x003100, 0x60f400, 0x008000] // r0 = $8000
        for register in registers { for strobe: UInt32 in [0x6000, 0x2000, 0x6000] { program += [0x08f4a4, strobe | register] } }
        let loop = 0xe000 + UInt32(program.count)
        program += [0x0aae87, loop, 0x54f000, 0x00ffef, 0x5c5800, 0x0af080, loop] // RDF, move x:$ffef,a1, move a1,y:(r0)+
        start(program)
    }
    private func received(_ index: UInt32) -> Float { Float(Int32(bitPattern: read(0x60000 + index * 4) << 8) >> 8) / 8_388_608 }

    func testLineInputKeepsChannelsApartAndAttenuatesEach() {
        var rates = Set<Double>(), count: Float = 0
        audio.inputFrameProvider = { rates.insert($0); count += 1; return SIMD2(count / 1024, -count / 1024) }
        startReceiving([0x031, 0x138, 0x921]) // Line, 12 and 14 steps, 16 kHz.
        run(milliseconds: 5)
        XCTAssertEqual(rates, [16000])
        for frame in 0..<60 as Range<UInt32> {
            XCTAssertEqual(received(frame * 2), Float(frame + 1) / 1024, accuracy: 1e-6)
            XCTAssertEqual(received(frame * 2 + 1), -Float(frame + 1) / 1024 * powf(10, -3 / 20), accuracy: 1e-6)
        }
        XCTAssertEqual(Double(audio.recordedFrameCount), 80, accuracy: 1)
    }

    func testMicrophoneIsWeakAndHasOneContact() {
        audio.inputFrameProvider = { _ in SIMD2(0.75, 0.25) }
        startReceiving([0x032, 0x130, 0x901])
        run(milliseconds: 1)
        XCTAssertEqual(received(10), 0.5 / 16, accuracy: 1e-6)
        XCTAssertEqual(received(11), 0)
    }

    func testDigitalAndUnselectedInputsAreSilentButKeepRunning() {
        audio.inputFrameProvider = { _ in SIMD2(0.5, 0.5) }
        for registers in [[0x031, 0x130, 0x900, 0x211], [0x030, 0x130, 0x901], [0x0fd, 0x1fc, 0x901]] as [[UInt32]] {
            let before = audio.recordedFrameCount
            write(0x60000 + 40, 0x123456)
            startReceiving(registers)
            run(milliseconds: 2)
            XCTAssertEqual(received(10), 0, "\(registers)")
            XCTAssertEqual(Double(audio.recordedFrameCount - before), 96, accuracy: 2)
        }
    }

    func testInputOverloadClipsInsteadOfWrapping() {
        audio.inputFrameProvider = { _ in SIMD2(0.9, -0.9) }
        startReceiving([0x001, 0x100, 0x901])
        run(milliseconds: 1)
        XCTAssertEqual(read(0x60000 + 40), 0x7f_ffff)
        XCTAssertEqual(read(0x60000 + 44), 0x80_0000)
    }

    // MARK: Digital jacks

    func testDigitalInputArrivesBitForBitAtItsOwnRate() {
        var count: Int32 = 0
        audio.digitalInput = DigitalAudioSignal(sampleRate: 32000) { count += 1; return SIMD2(8_388_607 - count, -8_388_608 + count) }
        startReceiving([0x211])
        run(milliseconds: 4)
        XCTAssertEqual(Double(audio.recordedFrameCount), 128, accuracy: 2)
        for frame in 0..<100 as Range<UInt32> {
            XCTAssertEqual(read(0x60000 + frame * 8), 0x7f_ffff - (frame + 1))
            XCTAssertEqual(read(0x60004 + frame * 8), 0x80_0000 + frame + 1)
        }
    }

    func testReceiverOnlyLocksToRatesItCanCarry() {
        audio.digitalInput = DigitalAudioSignal(sampleRate: 16000) { SIMD2(1, 1) }
        startReceiving([0x211])
        run(milliseconds: 2)
        XCTAssertEqual(Double(audio.recordedFrameCount), 96, accuracy: 2, "the receiver's own 48 kHz")
        XCTAssertEqual(read(0x60000), 0)
    }

    /// Sends 24-bit words from shared memory words 0x100 and 0x101.
    private func startSending(rateCode: UInt32) {
        write(0x60400, 0x123456); write(0x60404, 0xfedcba)
        start([0x08f4ac, 0x006000, 0x08f4ad, 0x003100, 0x08f4a4, 0x006a00 | rateCode, 0x08f4a4, 0x002a00 | rateCode, 0x08f4a4, 0x006a00 | rateCode,
               0x5cf000, 0x008100, 0x5df000, 0x008101, // a1, b1
               0x0aae86, 0x00e00e, 0x547000, 0x00ffef, 0x0aae86, 0x00e012, 0x557000, 0x00ffef, 0x0af080, 0x00e00e])
    }

    func testDigitalOutputIgnoresTheSpeakerLevelAndTakesItsClockFromTheInput() {
        var frames = [SIMD2<Int32>](), rates = Set<Double>()
        audio.digitalOutputFrameHandler = { frame, rate, _ in frames.append(frame); rates.insert(rate) }
        startSending(rateCode: 0x0d)
        run(milliseconds: 10)
        XCTAssertEqual(rates, [48000])
        XCTAssertEqual(frames.last, SIMD2(0x123456, Int32(bitPattern: 0xfffe_dcba)))
        XCTAssertEqual(audio.outputLevels.left, 0)
        audio.digitalInput = DigitalAudioSignal(sampleRate: 44100) { .zero }
        frames.removeAll(); rates.removeAll()
        run(milliseconds: 100)
        XCTAssertEqual(rates, [44100]); XCTAssertEqual(Double(frames.count), 4410, accuracy: 3)
    }

    func testLoopedCableKeepsEveryFrameInOrder() {
        // The program sends 1, 2, 3... and stores what comes in from $8200 on.
        audio.loopsDigitalOutputBack = true
        var program: [UInt32] = [0x08f4ac, 0x006000, 0x08f4ad, 0x003100, 0x60f400, 0x008200, 0x44f400, 0x000001, 0x200013]
        for register: UInt32 in [0xa05, 0x210] { for strobe: UInt32 in [0x6000, 0x2000, 0x6000] { program += [0x08f4a4, strobe | register] } }
        let send = 0xe000 + UInt32(program.count), receive = send + 5
        program += [0x0aae86, receive, 0x200040, 0x547000, 0x00ffef,         // TDE: add x0,a; move a1,x:TX
                    0x0aae87, send, 0x55f000, 0x00ffef, 0x5d5800, 0x0af080, send] // RDF: move x:RX,b1; move b1,y:(r0)+
        start(program)
        run(milliseconds: 40)
        XCTAssertEqual(Double(audio.recordedFrameCount), 1764, accuracy: 3, "44.1 kHz")
        let words = (0..<3400).map { read(0x60800 + $0 * 4) }
        let first = try! XCTUnwrap(words.firstIndex { $0 != 0 })
        XCTAssertLessThan(first, 40)
        XCTAssertEqual(first % 2, 0, "the left word first")
        XCTAssertEqual(words[first] % 2, 1)
        XCTAssertEqual(Array(words[first...]), (0..<UInt32(words.count - first)).map { words[first] + $0 })
    }

    func testChannelStatusBlocksInBothDirections() {
        var chips = DigitalAudioInterface()
        func requests() -> UInt32 { ~chips.read(register: 8)! & 0xf }
        XCTAssertEqual(requests(), 0)
        // Received: a byte every eight frames, the block's start in place of the last.
        chips.write(register: 7, value: 0x02)
        chips.startReceiver()
        for byte in 1...23 {
            chips.receiveStatusByte(of: [4, 0, 0, 3])
            XCTAssertEqual(requests(), 2)
            XCTAssertFalse(chips.interruptsProcessor, "held back but seen")
            XCTAssertEqual(chips.read(register: 3), [1: 4, 4: 3][byte] ?? 0)
            chips.write(register: 8, value: 0x12)
            XCTAssertEqual(requests(), 0)
        }
        chips.receiveStatusByte(of: [4, 0, 0, 3])
        XCTAssertEqual(requests(), 1)
        XCTAssertTrue(chips.interruptsProcessor)
        chips.write(register: 8, value: 0x01)
        XCTAssertEqual(requests(), 1, "only served with bit 4")
        chips.write(register: 8, value: 0x11)
        // Sent: what is written during a block goes out with the next.
        chips.transmitFrame()
        XCTAssertEqual(requests(), 0xc)
        chips.write(register: 8, value: 0x1c)
        chips.write(register: 12, value: 0)
        for byte in [4, 0, 0, 2] as [UInt32] { chips.write(register: 11, value: byte) }
        for _ in 1..<192 { chips.transmitFrame() }
        XCTAssertEqual(chips.sentStatus, [0, 0, 0, 0])
        XCTAssertEqual(requests(), 4)
        chips.transmitFrame()
        XCTAssertEqual(chips.sentStatus, [4, 0, 0, 2])
    }

    func testDigitalRecorderKeepsAllBitsAndStartsAFileForEachRate() throws {
        let base = NSTemporaryDirectory() + "xiri-\(UUID().uuidString)"
        defer { for name in [".wav", "-2.wav"] { try? FileManager.default.removeItem(atPath: base + name) } }
        let recorder = try XCTUnwrap(DigitalAudioFileRecorder(path: base + ".wav"))
        recorder.append(SIMD2(0x123456, -2), sampleRate: 48000)
        recorder.append(SIMD2(1, 2), sampleRate: 44100)
        recorder.flush()
        let first = [UInt8](try Data(contentsOf: URL(fileURLWithPath: base + ".wav")))
        XCTAssertEqual(Array(first[24..<28]), [0x80, 0xbb, 0, 0]); XCTAssertEqual(first[34], 24)
        XCTAssertEqual(Array(first[40...]), [6, 0, 0, 0, 0x56, 0x34, 0x12, 0xfe, 0xff, 0xff])
        let second = [UInt8](try Data(contentsOf: URL(fileURLWithPath: base + "-2.wav")))
        XCTAssertEqual(Array(second[24..<28]), [0x44, 0xac, 0, 0]); XCTAssertEqual(second.count, 50)
    }

    func testInputResamplerPassesWhatFitsAndStopsWhatWouldFold() {
        func level(tone: Double, from input: Double, to output: Double) -> (level: Double, crossings: Int) {
            var resampler = AudioInputResampler(), index = 0
            let frames = (0..<Int(output)).map { _ in
                resampler.frame(inputRate: input, outputRate: output) {
                    index += 1
                    return SIMD2(Float(sin(Double(index) / input * 2 * .pi * tone)), 0)
                }.x
            }.dropFirst(1000)
            XCTAssertEqual(Double(index), input, accuracy: 2)
            let power = frames.reduce(0.0) { $0 + Double($1 * $1) } / Double(frames.count)
            return ((2 * power).squareRoot(), zip(frames, frames.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count)
        }
        for (input, output) in [(48000, 8000), (44100, 48000), (48000, 44100), (8000, 48000), (48000, 48000)] as [(Double, Double)] {
            let passed = level(tone: 1000, from: input, to: output)
            XCTAssertEqual(passed.level, 1, accuracy: 0.002)
            XCTAssertEqual(Double(passed.crossings), 1000 * (1 - 1000 / output), accuracy: 2)
        }
        XCTAssertLessThan(level(tone: 7000, from: 48000, to: 8000).level, 0.0005)
    }

    func testInputBufferFillsFirstAndNeverLagsFarBehind() {
        let buffer = AudioInputBuffer(reserve: 100)
        XCTAssertEqual(buffer.next(), .zero)
        buffer.append(count: 99) { SIMD2(Float($0 + 1), 0) }
        XCTAssertEqual(buffer.next(), .zero)
        buffer.append(count: 1) { _ in SIMD2(100, 0) }
        XCTAssertEqual((0..<100).map { _ in buffer.next().x }, (1...100).map { Float($0) })
        XCTAssertEqual(buffer.next(), .zero)
        XCTAssertEqual(buffer.gapCount, 1)
        buffer.append(count: 1000) { SIMD2(Float($0), 0) }
        XCTAssertEqual(buffer.next().x, 900, "old frames are left out")
        XCTAssertEqual(buffer.droppedFrameCount, 900)
    }

    func testSampleRateCodes() {
        // <sys/hdsp.h>: HDSP_RATE_x with the run bit.
        let codes: [(UInt32, Double)] = [(0x00, 48000), (0x04, 44100), (0x02, 32000), (0x10, 24000), (0x14, 22050),
                                         (0x20, 16000), (0x34, 11025), (0x50, 8000), (0x0c, 48000)]
        for (code, rate) in codes { XCTAssertEqual(IndigoAudioSystem.sampleRate(rateCode: code | 1), rate, accuracy: 0.01) }
        XCTAssertEqual(IndigoAudioSystem.sampleRate(rateCode: 0), 0)
    }

    /// The DSP starts a transfer and waits for it, over and over. A long step
    /// of host time must not hold back the end of each until the step's end.
    func testDMAEndsInTimeWithinALongStep() {
        write(0x184, 0x2000); write(0x188, 0x0800); write(0x18c, 0xc000)
        start([0x09f4a0, 0x000010, // movep #16,y:$ffe0
               0x09f4a4, 0x000001, // movep #1,y:$ffe4
               0x0aa8c0, 0x00e004, // jclr #0,y:$ffe8,*
               0x09f4a8, 0xfffffe, // movep #~1,y:$ffe8
               0x0af080, 0x00e000])
        audio.advanceEmulatedTime(toInstructionCount: 1_000_000)
        XCTAssertGreaterThan(audio.completedTransferCount, 1000)
    }

    func testRateConverterKeepsPitchAndLength() {
        var converter = AudioRateConverter(outputRate: 48000)
        var output = [Float]()
        for index in 0..<16000 {
            let value = Float(sin(Double(index) / 16000 * 2 * .pi * 100))
            converter.convert(left: value, right: value, sampleRate: 16000) { left, _ in output.append(left) }
        }
        XCTAssertEqual(output.count, 48000, accuracy: 3)
        let crossings = zip(output, output.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        XCTAssertEqual(crossings, 100, accuracy: 1)
    }

    func testRecorderWritesAWaveFile() throws {
        let path = NSTemporaryDirectory() + "xiri-\(UUID().uuidString).wav"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let recorder = try XCTUnwrap(AudioFileRecorder(path: path))
        for _ in 0..<480 { recorder.append(left: 0.5, right: -1, sampleRate: 48000) }
        recorder.flush()
        let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertEqual(bytes.count, 44 + 480 * 4)
        XCTAssertEqual(Array(bytes[40..<44]), [0x80, 0x07, 0, 0])
        XCTAssertEqual(Array(bytes.suffix(4)), [0x00, 0x40, 0x00, 0x80])
    }

    // MARK: The boot PROM's startup tune

    /// Runs the tune program out of a PROM image, if one is at hand.
    func testStartupTuneIsACMajorArpeggio() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("indigo_r4400/ip20prom.070-8116-005.bin")
        guard let image = try? Data(contentsOf: path) else { throw XCTSkip("no PROM image") }
        let prom = IndigoMachine.bigEndianBootPROMImage([UInt8](image))
        func word(_ offset: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(prom[offset + $1]) } }
        var samples = [Float]()
        audio.outputFrameHandler = { left, right, rate in
            XCTAssertEqual(rate, 48000, accuracy: 0.01)
            XCTAssertEqual(left, right)
            samples.append(left)
        }
        // As the PROM does it at 0xbfc01fcc: volume, tune number, program, table.
        write(0x1b0, 1)
        write(0x60000, 0xffff_ffff); write(0x60008, 80); write(0x6000c, 0)
        let program = stride(from: 0x46480, to: 0x46ab0, by: 4).map { word($0) }
        for (index, value) in program.enumerated() { write(0x68000 + UInt32(index) * 4, value) }
        for (index, offset) in stride(from: 0x46ab0, to: 0x46d30, by: 8).enumerated() {
            let place = 0x68000 + UInt32(program.count + index) * 4
            write(place, word(offset)); write(place + 0x10000 >= 0x80000 ? place - 0x10000 : place + 0x10000, word(offset + 4))
        }
        write(0x1b0, 8)
        run(milliseconds: 300)
        XCTAssertEqual(read(0x60000), 1, "playing")
        XCTAssertEqual(read(0x60004) & 0xff, IndigoAudioSystem.converterRevision)
        // The PROM resets the DSP before the tune is over; it plays on.
        write(0x1b0, 1)
        XCTAssertFalse(audio.processor.isRunning)
        run(milliseconds: 900)
        XCTAssertGreaterThan(samples.count, 57_000)
        func strength(_ frequency: Double) -> Double {
            var sums = (0.0, 0.0)
            for (index, sample) in samples[36_000..<57_000].enumerated() {
                let phase = Double(index) / 48000 * 2 * .pi * frequency
                sums.0 += Double(sample) * cos(phase); sums.1 += Double(sample) * sin(phase)
            }
            return (sums.0 * sums.0 + sums.1 * sums.1).squareRoot()
        }
        let notes = [261.63, 329.63, 392.0, 523.25].map(strength), others = [277.18, 293.66, 349.23, 440.0, 493.88].map(strength)
        XCTAssertGreaterThan(notes.min()!, 4 * others.max()!, "notes \(notes), others \(others)")
    }
}
