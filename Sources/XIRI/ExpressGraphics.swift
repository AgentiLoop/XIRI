// ExpressGraphics.swift
// GR2/XS24 host interface. The boot PROM's and the IRIX kernel's text
// consoles and the X server's two-dimensional commands are carried out on a
// frame buffer, as are the IRIS GL and OpenGL commands modelled so far; the
// downloaded microcode is stored, never executed.
// Register addresses and probe value: NetBSD grtworeg.h revision 1.2
// (2005-12-11), memory map and HQ2_MYSTERY. Only hardware facts are used.
// Shared RAM uses the machine's big-endian byte order. Subword accesses
// here are a model assumption awaiting real-board/PROM validation.
// Unknown registers deliberately fail instead of pretending commands finish.

import Foundation

public final class ExpressGraphics: MemoryMappedDevice, TimedDevice {
    public static let physicalAddress: UInt32 = 0x1f00_0000
    public static let graphicsSlotLength: UInt32 = 0x0040_0000
    public static let sharedMemorySize: UInt32 = 0x0002_0000
    public static let identificationOffset: UInt32 = 0x0006_a07c

    // MARK: Vertical timing
    // Sixty frames a second, as the LG1 model. The 60 Hz format the PROM
    // programs has 1065 lines a frame of which 1025 carry the picture
    // (techomancer/iris clanker/gr2/video-timing-from-vc1-tables.md), so
    // vertical blanking lasts 40 of every 1065 lines. The timing tables
    // themselves are not evaluated. The generator runs once the VC1 is out of
    // reset with system control bit 1 clear, and raises the retrace interrupt
    // while bit 0 is clear as well (both active low, NetBSD grtworeg.h).
    static let instructionsPerFrame = LightEntryGraphics.instructionsPerFrame
    static let instructionsPerVerticalBlanking = instructionsPerFrame * 40 / 1065
    /// Called with false when vertical blanking starts and true when it ends.
    public var verticalStatusLevelHandler: ((Bool) -> Void)?
    /// Called at the start of vertical blanking while the interrupt is enabled.
    public var verticalRetraceHandler: (() -> Void)?
    public private(set) var verticalRetraceCount: UInt64 = 0
    private var nextVerticalBlankingInstructionCount = ExpressGraphics.instructionsPerFrame
    private var verticalBlankingEndInstructionCount: UInt64?

    public func advanceEmulatedTime(toInstructionCount currentInstructionCount: UInt64) {
        if let blankingEnd = verticalBlankingEndInstructionCount {
            guard currentInstructionCount >= blankingEnd else { return }
            verticalBlankingEndInstructionCount = nil
            verticalStatusLevelHandler?(true)
        }
        guard currentInstructionCount >= nextVerticalBlankingInstructionCount else { return }
        nextVerticalBlankingInstructionCount += ExpressGraphics.instructionsPerFrame
        if nextVerticalBlankingInstructionCount <= currentInstructionCount {
            nextVerticalBlankingInstructionCount = currentInstructionCount + ExpressGraphics.instructionsPerFrame
        }
        guard !videoControllerResetAsserted, videoTimingController.systemControl & 0x02 == 0 else { return }
        verticalBlankingEndInstructionCount = currentInstructionCount + ExpressGraphics.instructionsPerVerticalBlanking
        verticalStatusLevelHandler?(false)
        guard videoTimingController.systemControl & 0x01 == 0 else { return }
        verticalRetraceCount &+= 1
        verticalRetraceHandler?()
    }

    private var sharedMemory = [UInt8](repeating: 0, count: Int(sharedMemorySize))
    // Provisional aperture ending before GE7; storage only, not HQ2 execution.
    // Zero initialization and full word retention are model assumptions.
    private var hq2Microcode = [UInt32](repeating: 0, count: 0x8000 / 4)

    private func hq2MicrocodeIndex(offset: UInt32, byteCount: Int) -> Int? {
        guard byteCount == 4, offset >= 0x60000, offset < 0x68000,
              offset & 3 == 0 else { return nil }
        return Int((offset - 0x60000) / 4)
    }

    /// Without Metal, or when asked not to use it, pixels are drawn in software.
    /// The Z option adds depth and stencil planes; IRIX finds it by a bit of RD1.
    public init(usesMetalRenderer: Bool = true, hasDepthPlanes: Bool = false) {
        frameBuffer = ExpressGraphicsFrameBuffer(
            renderer: usesMetalRenderer ? ExpressGraphicsMetalRenderer(hasDepthPlanes: hasDepthPlanes) : nil, hasDepthPlanes: hasDepthPlanes)
        geometryCommandInterpreter.hasDepthPlanes = hasDepthPlanes
    }

    public var drawsWithMetal: Bool { frameBuffer.renderer != nil }

    private func sharedMemoryRange(offset: UInt32, byteCount: Int) -> Range<Int>? {
        guard byteCount == 1 || byteCount == 2 || byteCount == 4 || byteCount == 8,
              offset < Self.sharedMemorySize,
              UInt32(byteCount) <= Self.sharedMemorySize - offset else { return nil }
        return Int(offset)..<(Int(offset) + byteCount)
    }

    public struct RegisterAccess {
        public let offset: UInt32
        public let byteCount: Int
        public let value: UInt64?
        public let wasWrite: Bool
        public let handled: Bool
    }
    /// Diagnostic observer, called synchronously on the emulation thread.
    public var registerAccessHandler: ((RegisterAccess) -> Void)?

    // The host's display thread reads the frame buffer and the display
    // devices while the emulation thread writes them. Accesses to the command
    // FIFO and to the board and display registers take this lock.
    let displayStateLock = NSLock()
    var displayGeneration: UInt64 = 0

    private static func touchesDisplayState(offset: UInt32) -> Bool {
        (0x0004_0000..<0x0006_0000).contains(offset) || (0x0006_c000..<0x0006_c200).contains(offset)
            || offset == Self.dmaDataPortOffset
    }

    public func readRegister(offset: UInt32, byteCount: Int) -> UInt64? {
        let locksDisplayState = Self.touchesDisplayState(offset: offset)
        if locksDisplayState { displayStateLock.lock() }
        let value = readRegisterUntraced(offset: offset, byteCount: byteCount)
        if locksDisplayState { displayStateLock.unlock() }
        registerAccessHandler?(RegisterAccess(offset: offset, byteCount: byteCount, value: value,
                                              wasWrite: false, handled: value != nil))
        return value
    }

    // The board's registers fill the lower 2 MiB of the 4 MiB graphics slot it
    // answers in. After a failed boot the IP20 -005 PROM runs its Entry
    // graphics probe on this slot with no bus error handler (stores at
    // 0xbfc12868 and 0xbfc1286c, load at 0xbfc12870, then a compare at
    // 0xbfc1288c), so with this board fitted those accesses must complete.
    // techomancer/iris models the same: the whole slot answers, unused
    // addresses read zero. Zero is that model's value, not a measured one.
    static let registerAreaLength: UInt32 = 0x0020_0000

    private func isAboveRegisterArea(offset: UInt32, byteCount: Int) -> Bool {
        (byteCount == 1 || byteCount == 2 || byteCount == 4 || byteCount == 8)
            && offset >= Self.registerAreaLength && offset <= Self.graphicsSlotLength - UInt32(byteCount)
    }

    private func readRegisterUntraced(offset: UInt32, byteCount: Int) -> UInt64? {
        if isAboveRegisterArea(offset: offset, byteCount: byteCount) { return 0 }
        if let index = hq2MicrocodeIndex(offset: offset, byteCount: byteCount) {
            return UInt64(hq2Microcode[index])
        }
        if offset == Self.identificationOffset && byteCount == 4 {
            return 0xdead_beef
        }
        if let (engine, word) = geometryEngineWindowWord(offset: offset, byteCount: byteCount) {
            return UInt64(commandEngine.geometryEngines.readWindow(engine: engine, word: word))
        }
        if offset == Self.dmaDataPortOffset, byteCount == 4 { return readDMADataPort() }
        if let registerOffset = commandEngineRegisterOffset(offset: offset, byteCount: byteCount) {
            return commandEngine.readRegister(offset: registerOffset).map { UInt64($0) }
        }
        // Provisional revision-4 profile, not a captured physical XS24 identity.
        // NetBSD grtworeg.h / grtwo.c: complemented board/backend revision,
        // RD1 bit 4 selects 24 planes, bit 5 indicates Z-buffer presence.
        // Byte reads are used by the IP20 PROM; word reads by NetBSD.
        // Zero-extension for word reads and monitor code 0 are model choices.
        if byteCount == 1 || byteCount == 4 {
            switch offset {
            case 0x0006_c000: return 0x0b // Board revision 4, monitor code 0.
            case 0x0006_c004: return frameBuffer.hasDepthPlanes ? 0x32 : 0x12 // Backend revision 1, 24 planes.
            default: break
            }
        }
        if let (channel, port) = colorChannelPort(offset: offset, byteCount: byteCount) {
            return colorChannels[channel].read(port: port).map { UInt64($0) }
        }
        if let port = videoTimingControllerPort(offset: offset) {
            return videoTimingController.read(port: port, byteCount: byteCount)
        }
        if let (controller, port) = colorMappingControllerPort(offset: offset) {
            // The broadcast window is write-only here.
            return controller < 5 ? colorMappingControllers[controller].read(port: port, byteCount: byteCount) : nil
        }
        guard let range = sharedMemoryRange(offset: offset, byteCount: byteCount) else { return nil }
        var value: UInt64 = 0
        for index in range { value = (value << 8) | UInt64(sharedMemory[index]) }
        return value
    }

    // Board controls for the revision >= 4 profile. Facts from techomancer/gr2
    // GR2.h ("Write Mode on rd0 / rd1", "Clock") and techomancer/iris iris-gr2
    // (both BSD-3-Clause); no code copied. Not validated on Indigo hardware.
    /// Last RD0 configuration write: 0x47, or 0x07 for the first graphics slot.
    /// It never changes what RD0 reads back.
    public private(set) var boardConfiguration: UInt8?
    /// RD1 write 0 asserts the VC1 reset, 1 releases it. Asserted at power-on
    /// is a model choice.
    public private(set) var videoControllerResetAsserted = true
    /// Seven bytes of the last complete 56-bit clock programming, in the order
    /// sent. nil before any programming or after a strobe at another length.
    public private(set) var clockProgram: [UInt8]?
    private var clockShiftRegister: UInt64 = 0
    private var clockBitCount = 0

    /// Red, green and blue Bt457 channels at 0x6c0a0, 0x6c0c0 and 0x6c0e0.
    /// Each has four ports on word addresses; the rest of its window is unused.
    private(set) var colorChannels = [BrooktreeBt457ColorChannel](repeating: .init(), count: 3)

    private func colorChannelPort(offset: UInt32, byteCount: Int)
        -> (channel: Int, port: BrooktreeBt457ColorChannel.Port)? {
        guard byteCount == 1 || byteCount == 4, offset >= 0x0006_c0a0, offset < 0x0006_c100,
              let port = BrooktreeBt457ColorChannel.Port(rawValue: (offset - 0x0006_c0a0) & 0x1f)
        else { return nil }
        return (Int((offset - 0x0006_c0a0) >> 5), port)
    }

    /// VC1 at 0x6c040: seven ports on word addresses.
    private(set) var videoTimingController = ExpressGraphicsVideoTimingController()

    private func videoTimingControllerPort(offset: UInt32) -> ExpressGraphicsVideoTimingController.Port? {
        guard offset >= 0x0006_c040, offset < 0x0006_c060 else { return nil }
        return ExpressGraphicsVideoTimingController.Port(rawValue: offset - 0x0006_c040)
    }

    /// Five XMAP5 colour mappers at 0x6c100...0x6c180, 0x20 apart. Writes to
    /// the sixth window at 0x6c1a0 reach all five.
    private(set) var colorMappingControllers =
        [ExpressGraphicsColorMappingController](repeating: .init(), count: 5)

    private func colorMappingControllerPort(offset: UInt32)
        -> (controller: Int, port: ExpressGraphicsColorMappingController.Port)? {
        guard offset >= 0x0006_c100, offset < 0x0006_c1c0,
              let port = ExpressGraphicsColorMappingController.Port(rawValue: (offset - 0x0006_c100) & 0x1f)
        else { return nil }
        return (Int((offset - 0x0006_c100) >> 5), port)
    }

    /// HQ2 registers at 0x6a000 and the eight GE7 windows at 0x68000, 0x400
    /// apart. An XS24 carries one geometry engine. Word accesses only.
    private(set) var commandEngine = ExpressGraphicsCommandEngine(installedGeometryEngineCount: 1)

    private func geometryEngineWindowWord(offset: UInt32, byteCount: Int) -> (engine: Int, word: Int)? {
        guard byteCount == 4, offset >= 0x0006_8000, offset < 0x0006_a000, offset & 3 == 0 else { return nil }
        return (Int((offset - 0x0006_8000) >> 10), Int((offset >> 2) & 0xff))
    }

    private func commandEngineRegisterOffset(offset: UInt32, byteCount: Int) -> UInt32? {
        guard byteCount == 4, offset & 3 == 0,
              (0x0006_a000..<0x0006_a084).contains(offset) || offset == 0x0006_b000 else { return nil }
        return offset - 0x0006_a000
    }

    /// Command FIFO at 0x40000: the word address written names the command.
    /// Only the boot PROM's text console commands are carried out.
    private(set) var frameBuffer: ExpressGraphicsFrameBuffer
    private(set) var textportCommandInterpreter = ExpressGraphicsTextportCommandInterpreter()

    /// Requests of the IRIX kernel driver to the system's own microcode.
    private(set) var kernelRequestInterpreter = ExpressGraphicsKernelRequestInterpreter()
    private var microcodeAwaitsStartArgument = false
    /// 0, 1 or 2 by board revision, as sent after the last unstall write.
    private(set) var microcodeStartArgument: UInt32?

    private func writeSharedMemoryWord(index: Int, value: UInt32) {
        for byte in 0..<4 { sharedMemory[index * 4 + byte] = UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * byte)) }
    }

    /// The X server's drawing commands to the system's own microcode.
    private(set) var windowSystemCommandInterpreter = ExpressGraphicsWindowSystemCommandInterpreter()

    private func receiveWindowSystemWord(fifoWordIndex: UInt32, isDataWord: Bool, value: UInt32) -> Bool? {
        switch windowSystemCommandInterpreter.receive(fifoWordIndex: fifoWordIndex, isDataWord: isDataWord,
                                                      value: value, frameBuffer: &frameBuffer) {
        case .notAWindowSystemCommand:
            return nil
        case .accepted:
            return true
        case .rejected:
            return false
        case .completedSynchronization:
            commandEngine.raiseFinishFlagThree()
            return true
        case .completedImageReadback(let words):
            let firstWord = ExpressGraphicsWindowSystemCommandInterpreter.imageReadbackSharedMemoryWord
            for (index, word) in words.enumerated() { writeSharedMemoryWord(index: firstWord + index, value: word) }
            commandEngine.raiseFinishFlagThree()
            return true
        case .completedPixelTransfer:
            commandEngine.raiseFinishFlagTwo()
            return true
        }
    }

    /// The command engine's DMA data port. The memory controller's graphics
    /// DMA moves the pixel rows of a transfer the kernel has announced
    /// through the FIFO; finish flag 2 follows the last word.
    static let dmaDataPortOffset: UInt32 = 0x0006_a068

    private func writeDMADataPort(value: UInt32) -> Bool {
        switch windowSystemCommandInterpreter.receiveDMAWord(value, frameBuffer: &frameBuffer) {
        case .noTransferPending:
            guard let completed = geometryCommandInterpreter.receiveDMAWord(value, frameBuffer: &frameBuffer) else { return false }
            if completed { commandEngine.raiseFinishFlagTwo() }
            return true
        case .accepted: return true
        case .completedTransfer:
            commandEngine.raiseFinishFlagTwo()
            return true
        }
    }

    private func readDMADataPort() -> UInt64? {
        guard let next = windowSystemCommandInterpreter.nextDMAReadWord() ?? geometryCommandInterpreter.nextDMAReadWord() else { return nil }
        if next.isLastWord { commandEngine.raiseFinishFlagTwo() }
        return UInt64(next.word)
    }

    /// IRIS GL and OpenGL commands of graphics programs.
    private(set) var geometryCommandInterpreter = ExpressGraphicsGeometryCommandInterpreter()

    private func receiveGeometryWord(fifoWordIndex: UInt32, value: UInt32) -> Bool? {
        switch geometryCommandInterpreter.receive(fifoWordIndex: fifoWordIndex, value: value, frameBuffer: &frameBuffer) {
        case .notAGeometryCommand:
            return nil
        case .accepted:
            return true
        case .rejected:
            return false
        case .completed(let sharedMemoryWords, let raisesFinishFlagThree):
            for word in sharedMemoryWords { writeSharedMemoryWord(index: word.wordIndex, value: word.value) }
            if raisesFinishFlagThree { commandEngine.raiseFinishFlagThree() }
            return true
        }
    }

    /// Four command sets share the FIFO: the text console's, the kernel's
    /// requests, the X server's and the graphics libraries'. Their command
    /// numbers do not overlap. Arguments arrive at a data word (FIFO word 479
    /// or 0, with or without conversion bits) and belong to the command in
    /// progress. A command word ends an open record stream; a command with a
    /// fixed number of words must be complete before the next command.
    private func receiveCommandFIFOWord(fifoWordIndex: UInt32, value: UInt32) -> Bool {
        let entry = fifoWordIndex & ExpressGraphicsGeometryCommandInterpreter.entryMask
        let isDataWord = fifoWordIndex < 0x8000 && (entry == ExpressGraphicsGeometryCommandInterpreter.dataEntry || entry == 0)
        let commandInProgress = textportCommandInterpreter.isWaitingForArguments
            || kernelRequestInterpreter.isWaitingForArguments
            || windowSystemCommandInterpreter.isReceivingDataWords
            || geometryCommandInterpreter.isWaitingForDataWords
        if microcodeAwaitsStartArgument, !commandInProgress {
            microcodeAwaitsStartArgument = false
            if isDataWord {
                // The kernel clears finish flag 2, sends this one argument
                // and waits for the flag.
                microcodeStartArgument = value
                commandEngine.raiseFinishFlagTwo()
                return true
            }
        }
        if isDataWord {
            if textportCommandInterpreter.isWaitingForArguments {
                return textportCommandInterpreter.receive(fifoWordIndex: fifoWordIndex, value: value, frameBuffer: &frameBuffer)
            }
            if kernelRequestInterpreter.isWaitingForArguments {
                return receiveKernelRequestWord(fifoWordIndex: fifoWordIndex, isDataWord: true, value: value) ?? false
            }
            if windowSystemCommandInterpreter.isReceivingDataWords {
                return receiveWindowSystemWord(fifoWordIndex: fifoWordIndex, isDataWord: true, value: value) ?? false
            }
            if geometryCommandInterpreter.isWaitingForDataWords {
                return receiveGeometryWord(fifoWordIndex: fifoWordIndex, value: value) ?? false
            }
            return false
        }
        if textportCommandInterpreter.isWaitingForArguments || kernelRequestInterpreter.isWaitingForArguments
            || windowSystemCommandInterpreter.isWaitingForArguments {
            return false
        }
        if let accepted = receiveWindowSystemWord(fifoWordIndex: fifoWordIndex, isDataWord: false, value: value) {
            geometryCommandInterpreter.abandonPendingCommand()
            return accepted
        }
        windowSystemCommandInterpreter.endOpenStream()
        if let accepted = receiveKernelRequestWord(fifoWordIndex: fifoWordIndex, isDataWord: false, value: value) {
            geometryCommandInterpreter.abandonPendingCommand()
            return accepted
        }
        if let accepted = receiveGeometryWord(fifoWordIndex: fifoWordIndex, value: value) { return accepted }
        return textportCommandInterpreter.receive(fifoWordIndex: fifoWordIndex, value: value, frameBuffer: &frameBuffer)
    }

    private func receiveKernelRequestWord(fifoWordIndex: UInt32, isDataWord: Bool, value: UInt32) -> Bool? {
        switch kernelRequestInterpreter.receive(fifoWordIndex: fifoWordIndex, isDataWord: isDataWord, value: value) {
        case .notAKernelRequest:
            return nil
        case .waitingForArguments:
            return true
        case .completed(let request):
            if request == .newContextBoardCode { return true }
            if request == .switchRenderingContext, let current = kernelRequestInterpreter.currentContext {
                // The mailbox the kernel reads next: words of main and of
                // extended context state to save. None: every context's
                // state is kept by the geometry command interpreter.
                writeSharedMemoryWord(index: 0x302, value: 0)
                writeSharedMemoryWord(index: 0x304, value: 0)
                geometryCommandInterpreter.switchContext(identifier: current.identifier, state: current.state)
            }
            commandEngine.raiseFinishFlagTwo()
            return true
        }
    }

    private func commandFIFOWordIndex(offset: UInt32, byteCount: Int) -> UInt32? {
        guard byteCount == 4, offset >= 0x0004_0000, offset < 0x0006_0000, offset & 3 == 0 else { return nil }
        return (offset - 0x0004_0000) / 4
    }

    // Board state for `--dump-state`; read on the emulation thread.
    public var diagnosticSummary: String {
        var summary = "GR2 configuration=" + (boardConfiguration.map { String(format: "%02x", $0) } ?? "none")
        summary += " videoControllerReset=\(videoControllerResetAsserted ? "asserted" : "released")"
        summary += " clock=" + (clockProgram.map { $0.map { String(format: "%02x", $0) }.joined(separator: " ") } ?? "none")
        summary += String(format: "\n  VC1 systemControl=%02x address=%04x", videoTimingController.systemControl,
                          videoTimingController.addressPointer)
        for (name, channel) in zip(["red", "green", "blue"], colorChannels) {
            summary += String(format: "\n  Bt457 %@ readMask=%02x command=%02x", name, channel.readMask, channel.commandRegister)
        }
        let firstColorMapper = colorMappingControllers[0]
        summary += String(format: "\n  XMAP5 mode[0]=%08x textport colours:", firstColorMapper.displayModes[0])
        for index in 0x1000..<0x1008 { summary += String(format: " %06x", firstColorMapper.colorLookupTable[index]) }
        summary += "\n  HQ2 microcode \(commandEngine.microcodeReleased ? "released" : "stalled")"
        summary += " textport colour=\(textportCommandInterpreter.currentColorIndex)"
        summary += " position=(\(textportCommandInterpreter.characterPositionX), \(textportCommandInterpreter.characterPositionY))"
        for (command, count) in textportCommandInterpreter.completedCommandCounts.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            summary += "\n  textport command \(command.rawValue) (\(command)) completed \(count) times"
        }
        if let microcodeStartArgument { summary += "\n  microcode start argument \(microcodeStartArgument)" }
        let geometryCounts = geometryCommandInterpreter.completedCommandCounts.sorted { $0.key < $1.key }
            .map { String(format: "%03x:%d", $0.key, $0.value) }.joined(separator: " ")
        if !geometryCounts.isEmpty {
            summary += "\n  geometry commands (entry:count) \(geometryCounts)"
            summary += "\n  geometry primitives drawn \(geometryCommandInterpreter.drawnPrimitiveCount)"
                + " abandoned commands \(geometryCommandInterpreter.abandonedCommandCount)"
        }
        for (command, count) in windowSystemCommandInterpreter.completedCommandCounts.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            summary += "\n  window system command \(command.rawValue) (\(command)) completed \(count) times"
        }
        summary += String(format: "\n  window system mode=%x planeMask=%06x rasterOperation=%d",
                          windowSystemCommandInterpreter.planeGroupMode, windowSystemCommandInterpreter.planeMask,
                          windowSystemCommandInterpreter.rasterOperation)
        for (request, count) in kernelRequestInterpreter.completedRequestCounts.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            summary += "\n  kernel request \(request.rawValue) (\(request)) completed \(count) times"
        }
        var pixelCountsByColorIndex = [UInt32: Int]()
        // The display thread may be handing work to the renderer.
        displayStateLock.lock()
        let pixelWords = frameBuffer.pixelWords
        displayStateLock.unlock()
        if let renderer = frameBuffer.renderer {
            summary += "\n  Metal renderer primitives \(renderer.recordedPrimitiveCount) batches \(renderer.submittedBatchCount)"
                + " failed \(renderer.failedBatchCount)"
        }
        for pixelWord in pixelWords { pixelCountsByColorIndex[pixelWord & 0x00ff_ffff, default: 0] += 1 }
        for (pixelPlanes, count) in pixelCountsByColorIndex.sorted(by: { $0.value > $1.value }).prefix(8) {
            summary += String(format: "\n  frame buffer pixel planes %06x: %d pixels", pixelPlanes, count)
        }
        return summary + "\n"
    }

    // Only documented values are accepted; anything else stays unsupported.
    private func writeBoardControl(offset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        if let fifoWordIndex = commandFIFOWordIndex(offset: offset, byteCount: byteCount) {
            // Nothing takes commands until the microcode has been released.
            guard commandEngine.microcodeReleased else { return false }
            return receiveCommandFIFOWord(fifoWordIndex: fifoWordIndex, value: UInt32(truncatingIfNeeded: value))
        }
        if let (engine, word) = geometryEngineWindowWord(offset: offset, byteCount: byteCount) {
            commandEngine.geometryEngines.writeWindow(engine: engine, word: word,
                                                      value: UInt32(truncatingIfNeeded: value))
            return true
        }
        if offset == Self.dmaDataPortOffset, byteCount == 4 {
            return writeDMADataPort(value: UInt32(truncatingIfNeeded: value))
        }
        if let registerOffset = commandEngineRegisterOffset(offset: offset, byteCount: byteCount) {
            let accepted = commandEngine.writeRegister(offset: registerOffset, value: UInt32(truncatingIfNeeded: value))
            // A restarted microcode takes its start argument next, unless a
            // command arrives first (the text console's initialize command).
            if accepted, registerOffset == 0x78 { microcodeAwaitsStartArgument = true }
            return accepted
        }
        if let (controller, port) = colorMappingControllerPort(offset: offset) {
            guard controller == 5 else {
                return colorMappingControllers[controller].write(port: port, byteCount: byteCount, value: value)
            }
            var everyControllerAccepted = true
            for index in colorMappingControllers.indices
            where !colorMappingControllers[index].write(port: port, byteCount: byteCount, value: value) {
                everyControllerAccepted = false
            }
            return everyControllerAccepted
        }
        if let port = videoTimingControllerPort(offset: offset) {
            return videoTimingController.write(port: port, byteCount: byteCount, value: value)
        }
        if let (channel, port) = colorChannelPort(offset: offset, byteCount: byteCount) {
            guard value <= 0xff else { return false }
            return colorChannels[channel].write(port: port, value: UInt8(value))
        }
        guard byteCount == 1 || byteCount == 4 else { return false }
        switch (offset, value) {
        case (0x0006_c000, 0x07), (0x0006_c000, 0x47):
            boardConfiguration = UInt8(value)
        case (0x0006_c004, 0), (0x0006_c004, 1):
            videoControllerResetAsserted = value == 0
        case (0x0006_c020, 0...3):
            // Bit 0 is serial data, least-significant bit of each byte first.
            // Bit 1 is the load strobe, set with the final bit only.
            if clockBitCount < 56 { clockShiftRegister |= (value & 1) << UInt64(clockBitCount) }
            clockBitCount += 1
            if value & 2 != 0 {
                clockProgram = clockBitCount == 56
                    ? (0..<7).map { UInt8(truncatingIfNeeded: clockShiftRegister >> UInt64($0 * 8)) }
                    : nil
                clockShiftRegister = 0
                clockBitCount = 0
            }
        default:
            return false
        }
        return true
    }

    public func writeRegister(offset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        let range = sharedMemoryRange(offset: offset, byteCount: byteCount)
        if let range {
            for (byte, index) in range.enumerated() {
                sharedMemory[index] = UInt8(truncatingIfNeeded: value >> ((byteCount - 1 - byte) * 8))
            }
        }
        let handled: Bool
        if let index = hq2MicrocodeIndex(offset: offset, byteCount: byteCount) {
            hq2Microcode[index] = UInt32(truncatingIfNeeded: value)
            handled = true
        } else if range != nil || isAboveRegisterArea(offset: offset, byteCount: byteCount) {
            handled = true
        } else if Self.touchesDisplayState(offset: offset) {
            displayStateLock.lock()
            let previousChangeCount = frameBuffer.changeCount
            handled = writeBoardControl(offset: offset, byteCount: byteCount, value: value)
            let isDisplayRegister = (0x0006_c000..<0x0006_c200).contains(offset)
            if handled && (isDisplayRegister || frameBuffer.changeCount != previousChangeCount) {
                displayGeneration &+= 1
            }
            displayStateLock.unlock()
        } else {
            handled = writeBoardControl(offset: offset, byteCount: byteCount, value: value)
        }
        registerAccessHandler?(RegisterAccess(offset: offset, byteCount: byteCount, value: value,
                                              wasWrite: true, handled: handled))
        return handled
    }
}

// MARK: Saved states

extension ExpressGraphics {
    func transferState(_ state: MachineState) {
        displayStateLock.lock(); defer { displayStateLock.unlock() }
        state("verticalRetraceCount", &verticalRetraceCount)
        state("nextVerticalBlankingInstructionCount", &nextVerticalBlankingInstructionCount)
        state("verticalBlankingEndInstructionCount", &verticalBlankingEndInstructionCount)
        state("sharedMemory", &sharedMemory)
        state("hq2Microcode", &hq2Microcode)
        state("boardConfiguration", &boardConfiguration)
        state("videoControllerResetAsserted", &videoControllerResetAsserted)
        state("clockProgram", &clockProgram)
        state("clockShiftRegister", &clockShiftRegister)
        state("clockBitCount", &clockBitCount)
        state("colorChannels", &colorChannels)
        state("textportCommandInterpreter", &textportCommandInterpreter)
        state("microcodeAwaitsStartArgument", &microcodeAwaitsStartArgument)
        state("microcodeStartArgument", &microcodeStartArgument)
        state.group("frameBuffer") { frameBuffer.transferState(state) }
        state.group("videoTimingController") { videoTimingController.transferState(state) }
        for index in colorMappingControllers.indices {
            state.group("colorMappingControllers\(index)") { colorMappingControllers[index].transferState(state) }
        }
        state.group("commandEngine") { commandEngine.transferState(state) }
        state.group("kernelRequestInterpreter") { kernelRequestInterpreter.transferState(state) }
        state.group("windowSystemCommandInterpreter") { windowSystemCommandInterpreter.transferState(state) }
        state.group("geometryCommandInterpreter") { geometryCommandInterpreter.transferState(state) }
        if state.isLoading { displayGeneration &+= 1 }
    }
}
