// IndigoAudioSystem.swift
// The Indigo's audio: a DSP56001 at 20 MHz, 32K words of static memory it
// shares with the main processor, the HPC1.5's handshake, DMA and interrupt
// registers, and the converters on the DSP's serial port. The DSP runs the
// guest's own programs: the boot PROM's, which plays the startup tune, and
// the one IRIX loads from /usr/etc/audio/hdsp.lod.
//
// Register addresses on both sides, the memory map and register widths:
// MAME src/mame/sgi/hpc1.cpp (BSD-3-Clause, comments only) and IRIX 5.3's
// <sys/hdsp_kern.h>. What the bits do was read from how three guest programs
// use them: the PROM's DSP program (P:$E000 loaded from 0xbfc46480), IRIX's
// hdsp.lod and the kernel driver hdsp.o. Not checked on Indigo hardware.
//
//   host 0x180/DSP Y:$FFE0  DMA length in words     0x198/$FFE6 HANDTX, DSP to host
//   0x184/$FFE1, 0x188/$FFE2 main memory address    0x19c/$FFE7 HANDRX, host to DSP
//   0x18c/$FFE3  DSP memory address                 0x1a0, 0x1a4 host interrupts
//   0x190/$FFE4  DMA control: 1 start, 2 to memory  $FFE8, $FFE9 DSP interrupts (IRQA)
//   0x194/$FFE5  counter                            0x1b0/$FFEC MISCSR
//   $FFFC, $FFFD right and left output level        0x1b4/$FFED DMA burst control
//
// Model choices: the counter runs at the GIO bus clock; output is the level
// registers' fraction of full scale. The digital jacks are in
// IndigoDigitalAudio.swift; the digital output carries the DSP's words as they
// are, and the receiver's clock runs at 48 kHz without a signal.
//
// Analog input, as hdsp.lod uses converter registers 0 to 2: bit 0 or 1 of
// register 0 connects the line or the microphone jack; bits 7...2 of registers
// 0 and 1 attenuate the left and right channel, 1.5 dB a step (IRIX's audio(1)
// manual page); bit 4 of register 2 takes the digital input instead. The
// manual page says the attenuators reach silence and that the microphone jack
// has only the left contact. A microphone is weak: hdsp.lod multiplies its
// samples by 16 and copies the left ones to both channels. Model choices: the
// last step is the silent one, the converter fills all 24 bits, and the host's
// full scale is the guest's at the attenuation hdsp.lod starts with, 12 steps;
// less attenuation amplifies.

import Foundation

public final class IndigoAudioSystem: TimedDevice, MotorolaDSP56001.Board {
    public static let processorClockHertz = 20_000_000
    static let counterClockHertz = 33_333_333
    static let sharedMemoryWordCount = 0x8000
    /// What hinv reports as the audio processor's revision.
    static let converterRevision: UInt32 = 10

    private(set) lazy var processor = MotorolaDSP56001(board: self)
    /// Word n is DSP Y:$8000 + n; X and P see the two halves exchanged.
    private(set) var sharedMemory = UnsafeMutablePointer<UInt32>.allocate(capacity: sharedMemoryWordCount)

    /// Local interrupt 1 bit 4 (IRIX setlclvector 12).
    var interruptLineSetter: ((Bool) -> Void)?
    var mainMemoryReader: ((UInt32) -> UInt32?)?
    var mainMemoryWriter: ((UInt32, UInt32) -> Void)?

    /// A pair of samples in -1...1 as they leave the converter, with the rate
    /// they are played at. Called on the emulation thread.
    public var outputFrameHandler: ((_ left: Float, _ right: Float, _ sampleRate: Double) -> Void)?
    /// What reaches the selected jack, -1...1, one frame for each call, at the
    /// rate given. Silence without it. Called on the emulation thread.
    public var inputFrameProvider: ((_ sampleRate: Double) -> SIMD2<Float>)?
    /// What the digital output jack sends: 24-bit samples, the rate and the
    /// first four channel status bytes. Called on the emulation thread.
    public var digitalOutputFrameHandler: ((SIMD2<Int32>, _ sampleRate: Double, _ channelStatus: [UInt8]) -> Void)?
    /// What is connected to the digital input jack.
    public var digitalInput: DigitalAudioSignal? { didSet { digitalInputChanged() } }
    /// A cable from the digital output jack to the input jack, in place of
    /// `digitalInput`.
    public var loopsDigitalOutputBack = false {
        didSet { loopedSignal = nil; digitalInputChanged() }
    }
    /// Runs the DSP and the sample clocks by the host's clock instead of the
    /// emulated processor's, so that sound keeps its pitch however fast the
    /// main processor is emulated.
    public var followsHostClock = false

    // MARK: Registers

    private var transferLength: UInt32 = 0, mainAddressLow: UInt32 = 0, mainAddressHigh: UInt32 = 0
    private var transferAddress: UInt32 = 0, transferControl: UInt32 = 0
    private var handshakeToHost: UInt32 = 0, handshakeToProcessor: UInt32 = 0
    private var hostInterruptStatus: UInt32 = 0, hostInterruptMask: UInt32 = 0
    private var processorInterruptStatus: UInt32 = 0, processorInterruptMask: UInt32 = 0
    private var interruptConfiguration: UInt32 = 0, interruptPolarity: UInt32 = 0
    private var burstControl: UInt32 = 0
    /// Bit 0 holds the DSP in reset.
    private var miscellaneousControl: UInt32 = 1
    private(set) var outputLevels: (left: UInt32, right: UInt32) = (0, 0)
    /// The converter board's registers, written through port B.
    private(set) var converterRegisters = [UInt32](repeating: 0, count: 16)

    private var digitalInterface = DigitalAudioInterface()

    private enum Bit {
        static let transferDone: UInt32 = 1, hostHandshakeWritten: UInt32 = 2, hostHandshakeRead: UInt32 = 4
        static let processorHandshakeRead: UInt32 = 0x20, processorHandshakeWritten: UInt32 = 0x40
        static let processorSelfRequest: UInt32 = 0x80
        static let signExtends: UInt32 = 0x40, unfolded: UInt32 = 0x08
    }

    // MARK: Time

    private var elapsedClocks: UInt64 = 0
    private var lastInstructionCount: UInt64 = 0
    private var hostClockStart: UInt64 = 0, hostClocksRun: UInt64 = 0
    private var transferEndClock: UInt64?
    private var nextTransmitClock = 0.0, nextReceiveClock = 0.0
    private var transmitPeriod = 0.0, receivePeriod = 0.0

    // Output frame being put together, left word first.
    private var frameWords: (UInt32, UInt32) = (0, 0)
    private var writtenWordIsRight = false, slotIsRight = false

    // Input frame being sent, left word first after the clock starts.
    private var inputFrame = SIMD2<Float>.zero, digitalFrame = SIMD2<Int32>.zero, receivesRight = false

    // Digital input: the signal of the looped cable, and the clock of the
    // channel status, which runs whichever input is recorded.
    private var loopedSignal: DigitalAudioSignal?, loopedFrames = [SIMD2<Int32>](), loopIsFilling = true
    private var nextStatusByteClock = 0.0, statusBytePeriod = 0.0, digitalInputRate = 48000.0

    public private(set) var playedFrameCount: UInt64 = 0, recordedFrameCount: UInt64 = 0
    private(set) var completedTransferCount: UInt64 = 0
    private(set) var transferredWordCount: UInt64 = 0

    private var lastCounterRead: (address: Int, writes: UInt64, instruction: UInt64) = (0, 0, 0)

    init() {
        sharedMemory.initialize(repeating: 0, count: Self.sharedMemoryWordCount)
    }

    deinit { sharedMemory.deallocate() }

    // MARK: Main processor's side

    func readHostRegister(offset: UInt32) -> UInt32 {
        switch offset & ~3 {
        case 0x180: return transferLength
        case 0x184: return mainAddressLow
        case 0x188: return mainAddressHigh
        case 0x18c: return transferAddress
        case 0x190: return transferControl
        case 0x194: return counter
        case 0x198:
            setProcessorInterrupt(Bit.processorHandshakeRead)
            return handshakeToHost
        case 0x19c: return handshakeToProcessor
        case 0x1a0: return hostInterruptStatus
        case 0x1a4: return hostInterruptMask
        case 0x1b0: return miscellaneousControl
        case 0x1b4: return burstControl
        default: return 0
        }
    }

    func writeHostRegister(offset: UInt32, value: UInt32) {
        switch offset & ~3 {
        case 0x19c:
            handshakeToProcessor = value & 0xffff
            setProcessorInterrupt(Bit.processorHandshakeWritten)
        case 0x198: handshakeToHost = value & 0xffff
        case 0x1a0:
            // A zero clears a request.
            hostInterruptStatus &= value
            updateHostInterrupt()
        case 0x1a4:
            hostInterruptMask = value & 7
            updateHostInterrupt()
        case 0x180...0x190, 0x1b0, 0x1b4: writeSharedRegister(Int(offset & ~3), value)
        default: break
        }
    }

    /// Registers both sides write, by host offset.
    private func writeSharedRegister(_ offset: Int, _ value: UInt32) {
        switch offset {
        case 0x180: transferLength = value & 0xffff
        case 0x184: mainAddressLow = value & 0xffff
        case 0x188: mainAddressHigh = value & 0xffff
        case 0x18c: transferAddress = value & 0xffff
        case 0x190:
            transferControl = value & 3
            if value & 1 != 0 { startTransfer() }
        case 0x1b0:
            let wasReset = miscellaneousControl & 1 != 0
            miscellaneousControl = value & 0xff
            if value & 1 != 0 { holdInReset() } else if wasReset { startProcessor() }
        default: burstControl = value & 0xffff
        }
    }

    /// The boot PROM starts its tune and soon resets the DSP to look for it
    /// again. The real machine ran that code, uncached, slowly enough for the
    /// tune to end; here it would be cut off after 0.3 seconds. So the DSP
    /// that plays it goes on by itself, heard but out of the guest's reach,
    /// and the guest goes on with another one. The PROM's program keeps 1 in
    /// its first shared word while it plays, and the volume in the third.
    private var tunePlayer: IndigoAudioSystem?
    private static let longestTuneClocks = UInt64(4 * processorClockHertz)

    private var isPlayingStartupTune: Bool {
        processor.isRunning && sharedMemory[0] == 1 && sharedMemory[2] != 0 && processor.clock < Self.longestTuneClocks
    }

    private func handOverStartupTune() {
        let player = IndigoAudioSystem()
        swap(&player.processor, &processor)
        swap(&player.sharedMemory, &sharedMemory)
        player.processor.board = player
        processor.board = self
        sharedMemory.update(from: player.sharedMemory, count: Self.sharedMemoryWordCount)
        player.elapsedClocks = elapsedClocks
        player.converterRegisters = converterRegisters
        player.outputLevels = outputLevels
        (player.transmitPeriod, player.nextTransmitClock) = (transmitPeriod, nextTransmitClock)
        (player.frameWords, player.writtenWordIsRight, player.slotIsRight) = (frameWords, writtenWordIsRight, slotIsRight)
        player.outputFrameHandler = outputFrameHandler
        player.digitalOutputFrameHandler = digitalOutputFrameHandler
        player.digitalInputRate = digitalInputRate
        tunePlayer = player
    }

    private func holdInReset() {
        if isPlayingStartupTune { handOverStartupTune() }
        processor.reset()
        processorInterruptStatus = 0; processorInterruptMask = 0
        interruptPolarity = 0; interruptConfiguration = 0
        transferEndClock = nil
        transmitPeriod = 0; receivePeriod = 0
        converterRegisters = [UInt32](repeating: 0, count: 16)
        outputLevels = (0, 0)
        digitalInterface = DigitalAudioInterface()
        statusBytePeriod = 0
        loopedSignal = nil
        updateProcessorInterrupt()
    }

    private func startProcessor() {
        elapsedClocks = 0
        writtenWordIsRight = false; slotIsRight = false
        frameWords = (0, 0)
        if tunePlayer == nil { hostClockStart = 0 }
        processor.startInNormalExpandedMode()
        digitalInputChanged()
    }

    private func updateHostInterrupt() {
        interruptLineSetter?(hostInterruptStatus & hostInterruptMask != 0)
    }

    private func setHostInterrupt(_ bit: UInt32) {
        hostInterruptStatus |= bit
        updateHostInterrupt()
    }

    private func setProcessorInterrupt(_ bit: UInt32) {
        processorInterruptStatus |= bit
        updateProcessorInterrupt()
    }

    private func updateProcessorInterrupt() {
        let asserted = processorInterruptStatus & processorInterruptMask != 0
        if processor.interruptRequestA != asserted { processor.interruptRequestA = asserted }
        let digitalAsserted = digitalInterface.interruptsProcessor
        if processor.interruptRequestB != digitalAsserted { processor.interruptRequestB = digitalAsserted }
    }

    private var counter: UInt32 {
        UInt32(truncatingIfNeeded: processor.clock &* UInt64(Self.counterClockHertz / 1000) / UInt64(Self.processorClockHertz / 1000)) & 0xff_ffff
    }

    // MARK: DMA

    /// Moves everything at once and reports the end when it would be over.
    private func startTransfer() {
        let count = Int(transferLength), toMainMemory = transferControl & 2 != 0
        var mainAddress = mainAddressHigh << 16 | mainAddressLow
        var index = Int(transferAddress) & 0x7fff
        let signExtends = miscellaneousControl & Bit.signExtends != 0
        func nextIndex() -> Int { defer { index = (index + 1) & 0x7fff }; return index }
        if miscellaneousControl & Bit.unfolded != 0 {
            // A 32-bit word in main memory for each DSP word.
            for _ in 0..<count {
                let place = nextIndex()
                if toMainMemory {
                    let word = sharedMemory[place]
                    mainMemoryWriter?(mainAddress, signExtends && word & 0x80_0000 != 0 ? word | 0xff00_0000 : word)
                } else {
                    sharedMemory[place] = (mainMemoryReader?(mainAddress) ?? 0) & 0xff_ffff
                }
                mainAddress &+= 4
            }
        } else {
            // Two sixteen-bit halves for a pair of DSP words, left aligned.
            for _ in 0..<(count / 2) {
                let first = nextIndex(), second = nextIndex()
                if toMainMemory {
                    mainMemoryWriter?(mainAddress, (sharedMemory[first] >> 8) << 16 | sharedMemory[second] >> 8)
                } else {
                    let word = mainMemoryReader?(mainAddress) ?? 0
                    sharedMemory[first] = (word >> 16) << 8
                    sharedMemory[second] = (word & 0xffff) << 8
                }
                mainAddress &+= 4
            }
        }
        transferredWordCount += UInt64(count)
        let end = processor.clock + UInt64(16 + 4 * count)
        transferEndClock = end
        processor.shortenRun(to: end)
    }

    private func finishTransfer() {
        transferEndClock = nil
        transferControl &= ~1
        completedTransferCount += 1
        setProcessorInterrupt(Bit.transferDone)
        setHostInterrupt(Bit.transferDone)
    }

    // MARK: DSP's side

    @inline(__always) private static func sharedIndex(space: MotorolaDSP56001.Space, address: Int) -> Int {
        space == .y ? address & 0x7fff : (address ^ 0x4000) & 0x7fff
    }

    func readExternal(space: MotorolaDSP56001.Space, address: Int) -> UInt32 {
        guard space == .y, address >= 0xffc0 else { return sharedMemory[Self.sharedIndex(space: space, address: address)] }
        switch address {
        case 0xffe0: return transferLength
        case 0xffe1: return mainAddressLow
        case 0xffe2: return mainAddressHigh
        case 0xffe3: return transferAddress
        case 0xffe4: return transferControl
        case 0xffe5:
            // A loop that only watches the counter is run in bigger steps.
            let writes = processor.memoryWriteCount, instruction = processor.executedInstructionCount
            if lastCounterRead.address == processor.programCounter, lastCounterRead.writes == writes,
               instruction &- lastCounterRead.instruction <= 16 { processor.stall(100) }
            lastCounterRead = (processor.programCounter, writes, instruction)
            return counter
        case 0xffe6: return handshakeToHost
        case 0xffe7:
            setHostInterrupt(Bit.hostHandshakeRead)
            return handshakeToProcessor
        case 0xffe8: return processorInterruptStatus
        case 0xffe9: return processorInterruptMask
        case 0xffea: return interruptConfiguration
        case 0xffeb: return interruptPolarity
        case 0xffec: return miscellaneousControl
        case 0xffed: return burstControl
        case 0xfffc: return outputLevels.right
        case 0xfffd: return outputLevels.left
        default: return 0
        }
    }

    func writeExternal(space: MotorolaDSP56001.Space, address: Int, value: UInt32) {
        guard space == .y, address >= 0xffc0 else {
            sharedMemory[Self.sharedIndex(space: space, address: address)] = value
            return
        }
        switch address {
        case 0xffe0...0xffe4: writeSharedRegister(0x180 + (address - 0xffe0) * 4, value)
        case 0xffe6:
            handshakeToHost = value & 0xffff
            setHostInterrupt(Bit.hostHandshakeWritten)
        case 0xffe7: handshakeToProcessor = value & 0xffff
        case 0xffe8:
            processorInterruptStatus &= value
            updateProcessorInterrupt()
        case 0xffe9:
            processorInterruptMask = value & 0x3ff
            updateProcessorInterrupt()
        case 0xffea: interruptConfiguration = value & 0xffff
        case 0xffeb:
            // Nothing drives this input; the program turns its polarity
            // round to interrupt itself.
            let rises = ~interruptPolarity & value & Bit.processorSelfRequest != 0
            interruptPolarity = value & 0xffff
            if rises { setProcessorInterrupt(Bit.processorSelfRequest) }
        case 0xffec: writeSharedRegister(0x1b0, value & ~1 | miscellaneousControl & 1)
        case 0xffed: writeSharedRegister(0x1b4, value)
        case 0xfffc: outputLevels.right = value & 0xff
        case 0xfffd: outputLevels.left = value & 0xff
        default: break
        }
    }

    /// Port B: data in bits 7...0, a converter register number in 11...8,
    /// and two strobes, low while reading (bit 13) or writing (bit 14).
    func readParallelPort(offset: Int) -> UInt32 {
        let latched = processor.peripheralValue(offset)
        guard offset == MotorolaDSP56001.Peripheral.portBData, latched & 0x6000 == 0x4000 else { return latched }
        let register = Int((latched >> 8) & 15)
        let value = register == 5 ? Self.converterRevision : digitalInterface.read(register: register) ?? 0
        return latched & 0x7f00 | value
    }

    func parallelPortChanged(offset: Int, value: UInt32) {
        guard offset == MotorolaDSP56001.Peripheral.portBData, value & 0x6000 == 0x2000 else { return }
        let register = Int((value >> 8) & 15), previous = converterRegisters[register]
        converterRegisters[register] = value & 0xff
        switch register {
        case 2 where (previous ^ value) & 0x10 != 0: startReceiving()
        // The sample clocks change at once.
        // A change of the running input clock keeps its place in the frame.
        case 9: startReceiving(inNewFrame: previous & 1 == 0)
        case 10: startTransmitting()
        default:
            digitalInterface.write(register: register, value: value & 0xff)
            updateProcessorInterrupt()
        }
    }

    // MARK: Digital jacks

    private var digitalSignal: DigitalAudioSignal? { loopsDigitalOutputBack ? loopedSignal : digitalInput }

    /// A receiver locks to 30 to 50 kHz (IRIX audio(1)); the rest is noise.
    private static let lockedSampleRates = 29_500.0...50_500.0

    private func digitalInputChanged() {
        guard processor.isRunning else { return }
        processor.shortenRun(to: processor.clock)
        let signal = digitalSignal.flatMap { Self.lockedSampleRates.contains($0.sampleRate) ? $0 : nil }
        digitalInterface.startReceiver()
        statusBytePeriod = signal.map { Double(DigitalAudioInterface.framesPerStatusByte * Self.processorClockHertz) / $0.sampleRate } ?? 0
        nextStatusByteClock = Double(processor.clock) + statusBytePeriod
        let rate = signal?.sampleRate ?? 48000
        guard rate != digitalInputRate else { return }
        digitalInputRate = rate
        // What takes its clock from the receiver changes with it.
        if takesDigitalInput || Self.isDigital(rateCode: converterRegisters[9]) { startReceiving(inNewFrame: false) }
        if Self.isDigital(rateCode: converterRegisters[10]) { startTransmitting() }
    }

    private static func isDigital(rateCode: UInt32) -> Bool { rateCode & 0x0c == 0x0c }

    private func nextDigitalInputFrame() -> SIMD2<Int32> {
        guard statusBytePeriod > 0, let signal = digitalSignal else { return .zero }
        if !loopsDigitalOutputBack { return signal.nextFrame() }
        if loopIsFilling { loopIsFilling = loopedFrames.count < 3 }
        guard !loopIsFilling, !loopedFrames.isEmpty else { loopIsFilling = true; return .zero }
        return loopedFrames.removeFirst()
    }

    private func transmitDigitalFrame(sampleRate: Double) {
        func sample(_ word: UInt32) -> Int32 { Int32(bitPattern: word << 8) >> 8 }
        let frame = SIMD2(sample(frameWords.0), sample(frameWords.1))
        digitalInterface.transmitFrame()
        updateProcessorInterrupt()
        digitalOutputFrameHandler?(frame, sampleRate, digitalInterface.sentStatus)
        guard loopsDigitalOutputBack else { return }
        // An output clocked by the input it feeds keeps the last rate.
        if loopedSignal == nil || (loopedSignal!.sampleRate != sampleRate && !Self.isDigital(rateCode: converterRegisters[10])) {
            loopedFrames.removeAll(); loopIsFilling = true
            loopedSignal = DigitalAudioSignal(sampleRate: sampleRate, channelStatus: digitalInterface.sentStatus) { .zero }
            digitalInputChanged()
        }
        loopedSignal!.channelStatus = digitalInterface.sentStatus
        loopedFrames.append(frame)
        if loopedFrames.count > 8 { loopedFrames.removeFirst(loopedFrames.count - 3) }
    }

    // MARK: Converters

    private var takesDigitalInput: Bool { converterRegisters[2] & 0x10 != 0 }
    private var inputRateCode: UInt32 { takesDigitalInput ? 0x0d : converterRegisters[9] }

    private func startTransmitting() {
        processor.shortenRun(to: processor.clock)
        transmitPeriod = wordPeriod(rateCode: converterRegisters[10])
        nextTransmitClock = Double(processor.clock) + transmitPeriod
    }

    private func startReceiving(inNewFrame: Bool = true) {
        processor.shortenRun(to: processor.clock)
        receivePeriod = wordPeriod(rateCode: inputRateCode)
        nextReceiveClock = Double(processor.clock) + receivePeriod
        if inNewFrame { receivesRight = false }
    }

    /// The gain of an attenuator register, 1 for the host's full scale at
    /// twelve steps.
    static func inputGain(attenuatorRegister value: UInt32) -> Float {
        let steps = (value >> 2) & 63
        return steps == 63 ? 0 : powf(10, 1.5 * (12 - Float(steps)) / 20)
    }

    private static let microphoneGainOfTheGuest: Float = 16

    private func receiveWord() {
        if takesDigitalInput {
            if !receivesRight { recordedFrameCount += 1; digitalFrame = nextDigitalInputFrame() }
            let sample = receivesRight ? digitalFrame.y : digitalFrame.x
            receivesRight.toggle()
            processor.receiveSerialWord(UInt32(bitPattern: sample) & 0xff_ffff)
            return
        }
        if !receivesRight {
            recordedFrameCount += 1
            inputFrame = .zero
            if let inputFrameProvider {
                let frame = inputFrameProvider(sampleRate(rateCode: inputRateCode)), source = converterRegisters[0] & 3
                var jack = SIMD2<Float>.zero
                if source & 1 != 0 { jack += frame }
                if source & 2 != 0 { jack.x += (frame.x + frame.y) / 2 / Self.microphoneGainOfTheGuest }
                inputFrame = jack * SIMD2(Self.inputGain(attenuatorRegister: converterRegisters[0]),
                                          Self.inputGain(attenuatorRegister: converterRegisters[1]))
            }
        }
        let sample = max(-8_388_608, min(8_388_607, ((receivesRight ? inputFrame.y : inputFrame.x) * 8_388_608).rounded()))
        receivesRight.toggle()
        processor.receiveSerialWord(UInt32(bitPattern: Int32(sample)) & 0xff_ffff)
    }

    /// <sys/hdsp.h>: bits 6...4 divide by one to eight, bits 3...2 choose the
    /// base (48 kHz, 44.1 kHz, or the digital input's clock), bit 1 scales by
    /// 2/3. Bit 0 lets it run.
    static func sampleRate(rateCode: UInt32, digitalInputRate: Double = 48000) -> Double {
        guard rateCode & 1 != 0 else { return 0 }
        let base = isDigital(rateCode: rateCode) ? digitalInputRate : (rateCode >> 2) & 3 == 1 ? 44100.0 : 48000.0
        return base * (rateCode & 2 != 0 ? 2.0 / 3 : 1) / Double((rateCode >> 4) & 7 + 1)
    }

    private func sampleRate(rateCode: UInt32) -> Double { Self.sampleRate(rateCode: rateCode, digitalInputRate: digitalInputRate) }

    private func wordPeriod(rateCode: UInt32) -> Double {
        let rate = sampleRate(rateCode: rateCode)
        return rate == 0 ? 0 : Double(Self.processorClockHertz) / (2 * rate)
    }

    // MARK: Running

    public func advanceEmulatedTime(toInstructionCount currentInstructionCount: UInt64) {
        defer { lastInstructionCount = currentInstructionCount }
        guard processor.isRunning || tunePlayer != nil else { return }
        let instructionsPerClock = EmulatedTimeBase.processorClockHertz / UInt64(Self.processorClockHertz)
        if followsHostClock {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            if hostClockStart == 0 { hostClockStart = now; hostClocksRun = 0 }
            let due = (now - hostClockStart) / 50 // One clock in 50 ns.
            // After a pause of the host, go on from here.
            if due > hostClocksRun + 2_000_000 { hostClockStart = now; hostClocksRun = 0; return }
            if due > hostClocksRun { runEverything(clocks: due - hostClocksRun); hostClocksRun = due }
        } else {
            runEverything(clocks: currentInstructionCount / instructionsPerClock - lastInstructionCount / instructionsPerClock)
        }
    }

    private func runEverything(clocks: UInt64) {
        if let player = tunePlayer {
            player.run(clocks: clocks)
            if !player.isPlayingStartupTune { tunePlayer = nil }
        }
        if processor.isRunning { run(clocks: clocks) }
    }

    private func run(clocks: UInt64) {
        elapsedClocks += clocks
        while processor.isRunning, processor.clock < elapsedClocks {
            var next = elapsedClocks
            if let end = transferEndClock { next = min(next, end) }
            if transmitPeriod > 0 { next = min(next, UInt64(nextTransmitClock.rounded(.up))) }
            if receivePeriod > 0 { next = min(next, UInt64(nextReceiveClock.rounded(.up))) }
            if statusBytePeriod > 0 { next = min(next, UInt64(nextStatusByteClock.rounded(.up))) }
            if next > processor.clock { processor.run(clocks: Int(next - processor.clock)) }
            let now = processor.clock
            if let end = transferEndClock, now >= end { finishTransfer() }
            if transmitPeriod > 0, Double(now) >= nextTransmitClock {
                nextTransmitClock += transmitPeriod
                transmitWord()
            }
            if receivePeriod > 0, Double(now) >= nextReceiveClock {
                nextReceiveClock += receivePeriod
                receiveWord()
            }
            if statusBytePeriod > 0, Double(now) >= nextStatusByteClock, let signal = digitalSignal {
                nextStatusByteClock += statusBytePeriod
                digitalInterface.receiveStatusByte(of: signal.channelStatus)
                updateProcessorInterrupt()
            }
        }
        if let fault = processor.fault, !hasReportedFault {
            hasReportedFault = true
            FileHandle.standardError.write("xiri: the audio processor stopped: \(fault)\n".data(using: .utf8)!)
        }
    }
    private var hasReportedFault = false

    private func transmitWord() {
        if let word = processor.transmitSerialWord() {
            if writtenWordIsRight { frameWords.1 = word } else { frameWords.0 = word }
            writtenWordIsRight.toggle()
        }
        slotIsRight.toggle()
        guard !slotIsRight else { return }
        playedFrameCount += 1
        guard tunePlayer == nil else { return }
        let sampleRate = sampleRate(rateCode: converterRegisters[10])
        transmitDigitalFrame(sampleRate: sampleRate)
        guard let outputFrameHandler else { return }
        func sample(_ word: UInt32, _ level: UInt32) -> Float {
            Float(Int32(bitPattern: word << 8) >> 8) / 8_388_608 * Float(level) / 255
        }
        outputFrameHandler(sample(frameWords.0, outputLevels.left), sample(frameWords.1, outputLevels.right), sampleRate)
    }

    // Board state for `--dump-state`.
    public var diagnosticSummary: String {
        String(format: "audio: DSP %@ PC=%04x instructions=%llu\n  output %.0f Hz levels %02x/%02x frames %llu; DMA transfers %llu words %llu\n  input %@ %.0f Hz attenuators %02x/%02x frames %llu\n  digital output status %@, digital input %@\n",
               processor.fault ?? (processor.isRunning ? "running" : "in reset"), processor.programCounter,
               processor.executedInstructionCount, sampleRate(rateCode: converterRegisters[10]),
               outputLevels.left, outputLevels.right, playedFrameCount, completedTransferCount, transferredWordCount,
               takesDigitalInput ? "digital" : ["none", "line", "microphone", "line and microphone"][Int(converterRegisters[0] & 3)],
               sampleRate(rateCode: inputRateCode), converterRegisters[0], converterRegisters[1], recordedFrameCount,
               digitalInterface.sentStatus.map { String(format: "%02x", $0) }.joined(separator: " "),
               statusBytePeriod == 0 ? "without a signal" : String(format: "%.0f Hz", digitalInputRate))
    }
}

// MARK: Saved states

extension IndigoAudioSystem {
    func transferState(_ state: MachineState) {
        state.group("processor") { processor.transferState(state) }
        state.memory("sharedMemory", sharedMemory, count: Self.sharedMemoryWordCount)
        state("transferLength", &transferLength)
        state("mainAddressLow", &mainAddressLow)
        state("mainAddressHigh", &mainAddressHigh)
        state("transferAddress", &transferAddress)
        state("transferControl", &transferControl)
        state("handshakeToHost", &handshakeToHost)
        state("handshakeToProcessor", &handshakeToProcessor)
        state("hostInterruptStatus", &hostInterruptStatus)
        state("hostInterruptMask", &hostInterruptMask)
        state("processorInterruptStatus", &processorInterruptStatus)
        state("processorInterruptMask", &processorInterruptMask)
        state("interruptConfiguration", &interruptConfiguration)
        state("interruptPolarity", &interruptPolarity)
        state("burstControl", &burstControl)
        state("miscellaneousControl", &miscellaneousControl)
        state("converterRegisters", &converterRegisters)
        state("digitalInterface", &digitalInterface)
        state("elapsedClocks", &elapsedClocks)
        state("lastInstructionCount", &lastInstructionCount)
        state("transferEndClock", &transferEndClock)
        state("nextTransmitClock", &nextTransmitClock)
        state("nextReceiveClock", &nextReceiveClock)
        state("transmitPeriod", &transmitPeriod)
        state("receivePeriod", &receivePeriod)
        state("writtenWordIsRight", &writtenWordIsRight)
        state("slotIsRight", &slotIsRight)
        state("inputFrame", &inputFrame)
        state("digitalFrame", &digitalFrame)
        state("receivesRight", &receivesRight)
        state("loopedFrames", &loopedFrames)
        state("loopIsFilling", &loopIsFilling)
        state("nextStatusByteClock", &nextStatusByteClock)
        state("statusBytePeriod", &statusBytePeriod)
        state("digitalInputRate", &digitalInputRate)
        state("playedFrameCount", &playedFrameCount)
        state("recordedFrameCount", &recordedFrameCount)
        state("completedTransferCount", &completedTransferCount)
        state("transferredWordCount", &transferredWordCount)
        var words = [outputLevels.left, outputLevels.right, frameWords.0, frameWords.1]
        state("outputLevels", &words)
        var counterRead = [UInt64(lastCounterRead.address), lastCounterRead.writes, lastCounterRead.instruction]
        state("lastCounterRead", &counterRead)
        var loopedRate = loopedSignal?.sampleRate, loopedStatus = loopedSignal?.channelStatus ?? []
        state("loopedSignal", &loopedRate); state("loopedStatus", &loopedStatus)
        var playsTune = tunePlayer != nil
        state("tunePlayer", &playsTune)
        if state.isLoading {
            if words.count == 4 { outputLevels = (words[0], words[1]); frameWords = (words[2], words[3]) }
            if counterRead.count == 3 { lastCounterRead = (Int(truncatingIfNeeded: counterRead[0]), counterRead[1], counterRead[2]) }
            loopedSignal = loopedRate.map { DigitalAudioSignal(sampleRate: $0, channelStatus: loopedStatus) { .zero } }
            tunePlayer = playsTune ? IndigoAudioSystem() : nil
            tunePlayer?.outputFrameHandler = outputFrameHandler
            tunePlayer?.digitalOutputFrameHandler = digitalOutputFrameHandler
            hostClockStart = 0; hostClocksRun = 0
        }
        if let tunePlayer { state.group("tune") { tunePlayer.transferState(state) } }
        guard state.isLoading else { return }
        // The cable in the digital input is the one of today.
        let signal = digitalSignal.flatMap { Self.lockedSampleRates.contains($0.sampleRate) ? $0 : nil }
        if (signal != nil) != (statusBytePeriod > 0) || signal.map({ $0.sampleRate != digitalInputRate }) == true { digitalInputChanged() }
    }
}
