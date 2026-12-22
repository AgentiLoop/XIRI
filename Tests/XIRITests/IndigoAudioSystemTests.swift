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
               0x54f400, 0x0000ff, 0x5c7000, 0x00fffc, 0x54f400, 0x000080, 0x5c7000, 0x00fffd,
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
