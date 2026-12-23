// ExpressGraphicsCommandEngine.swift
// Host-visible registers of the HQ2 command engine and the GE7 geometry
// engine windows it fronts. Storage and the microcode load/readback protocol
// only: neither microcode is executed here. The DMA data port and the
// interrupt register are not modelled yet. The finish flags are latches the
// host clears and the microcode sets; with no microcode running, whatever
// carries out a request has to raise them (see ExpressGraphics).
// Register offsets and the identification value: NetBSD grtworeg.h revision 1.2.
// Revision fields, the low-watermark status bit, the geometry engine count
// probe and the microcode load protocol: techomancer/gr2 HQ2.h and GE7.h, and
// techomancer/iris iris-gr2 (both BSD-3-Clause). Facts only, no code copied.
// Chip revisions, zeroed power-on contents, zero from absent engine windows
// and rejecting undocumented accesses are model choices.

struct ExpressGraphicsGeometryEngines {
    static let windowWordCount = 256
    static let windowCount = 8
    static let microcodeWordCount = 0x1_0000
    /// Read from bits 7...5 of window word 0xfd of the first engine.
    static let chipRevision: UInt32 = 1
    static let firstMicrocodeStagingRegister = 0xf8
    static let memoryBankSelectAndRevisionRegister = 0xfd

    /// The board has sockets for more engines than it carries. Windows of
    /// absent engines take writes without keeping them, which is how system
    /// software counts the engines.
    let installedEngineCount: Int
    private(set) var windowMemory: [[UInt32]]
    /// Five words a microword: bits 31...0, 63...32, 95...64 and 127...96 from
    /// the staging registers, then bits 159...128 held by the command engine.
    private(set) var microcodeMemory = [UInt32](repeating: 0, count: microcodeWordCount * 5)

    init(installedEngineCount: Int) {
        self.installedEngineCount = installedEngineCount
        windowMemory = [[UInt32]](repeating: [UInt32](repeating: 0, count: Self.windowWordCount),
                                  count: installedEngineCount)
    }

    func readWindow(engine: Int, word: Int) -> UInt32 {
        guard engine < installedEngineCount else { return 0 }
        guard engine == 0, word == Self.memoryBankSelectAndRevisionRegister else {
            return windowMemory[engine][word]
        }
        return Self.chipRevision << 5 | windowMemory[0][word] & 0x1f
    }

    mutating func writeWindow(engine: Int, word: Int, value: UInt32) {
        guard engine < installedEngineCount else { return }
        windowMemory[engine][word] = value
    }

    /// A microcode load write: the staging registers and the command engine's
    /// bits become the microword at the program counter.
    mutating func commitMicroword(at programCounter: UInt16, commandEngineBits: UInt32) {
        let base = Int(programCounter) * 5
        for stagingIndex in 0..<4 {
            microcodeMemory[base + stagingIndex] = windowMemory[0][Self.firstMicrocodeStagingRegister + stagingIndex]
        }
        microcodeMemory[base + 4] = commandEngineBits
    }

    /// A program counter write: the microword there returns to the staging
    /// registers; the result is the part the command engine holds.
    mutating func reloadStagingRegisters(from programCounter: UInt16) -> UInt32 {
        let base = Int(programCounter) * 5
        for stagingIndex in 0..<4 {
            windowMemory[0][Self.firstMicrocodeStagingRegister + stagingIndex] = microcodeMemory[base + stagingIndex]
        }
        return microcodeMemory[base + 4]
    }
}

struct ExpressGraphicsCommandEngine {
    /// Reported in version bits 31...23 and above the geometry program counter.
    static let chipRevision: UInt32 = 2
    /// Command FIFO at or below its low watermark; always so while no FIFO exists.
    static let fifoLowWatermarkStatus: UInt32 = 1 << 13
    static let geometryMicrocodeLoadReadbackMask: UInt32 = 0x03df_ffff
    /// Finish flag 3 has its port 0x1000 above the other registers
    /// (NetBSD grtworeg.h HQ2_FIN3).
    static let finishFlagThreePortOffset: UInt32 = 0x1000

    var geometryEngines: ExpressGraphicsGeometryEngines
    /// Sixteen words system software copies from the microcode image header.
    private(set) var attributeJumpTable = [UInt32](repeating: 0, count: 16)
    private(set) var geometryEngineCountRegister: UInt32 = 0
    private(set) var fifoFullTimeout: UInt32 = 0
    private(set) var fifoEmptyTimeout: UInt32 = 0
    private(set) var fifoHighWatermark: UInt32 = 0
    private(set) var fifoLowWatermark: UInt32 = 0
    private(set) var memoryRefreshInterval: UInt32 = 0
    private(set) var geometryProgramCounter: UInt16 = 0
    private(set) var geometryMicrocodeLoadLatch: UInt32 = 0
    /// Set by any write to the unstall register. Nothing runs yet.
    private(set) var microcodeReleased = false
    /// Completion latches: system software writes 0, queues a request and
    /// waits for the flag in the version register (flag 1 in bit 2, flag 2 in
    /// bit 1, flag 3 in bit 0). The IRIX kernel uses flag 2, user programs
    /// flag 3; no user of flag 1 is known.
    private(set) var finishFlagOne = false
    private(set) var finishFlagTwo = false
    private(set) var finishFlagThree = false
    /// 0 vertical retrace interrupt, 1 video sync, 2 clear, 3 set. Read back
    /// in version bits 4...3. Kept, not acted on: no DMA is modelled.
    private(set) var dmaSynchronizationSource: UInt32 = 0

    mutating func raiseFinishFlagTwo() { finishFlagTwo = true }
    mutating func raiseFinishFlagThree() { finishFlagThree = true }

    init(installedGeometryEngineCount: Int) {
        geometryEngines = ExpressGraphicsGeometryEngines(installedEngineCount: installedGeometryEngineCount)
    }

    /// Offsets are relative to the first command engine register.
    func readRegister(offset: UInt32) -> UInt32? {
        switch offset {
        case 0x00..<0x40: return attributeJumpTable[Int(offset / 4)]
        case 0x40:
            return Self.chipRevision << 23 | Self.fifoLowWatermarkStatus | dmaSynchronizationSource << 3
                | (finishFlagOne ? 4 : 0) | (finishFlagTwo ? 2 : 0) | (finishFlagThree ? 1 : 0)
        case 0x44: return geometryEngineCountRegister
        case 0x48: return finishFlagOne ? 1 : 0
        case 0x4c: return finishFlagTwo ? 1 : 0
        case 0x50: return dmaSynchronizationSource
        case 0x54: return fifoFullTimeout
        case 0x58: return fifoEmptyTimeout
        case 0x5c: return fifoHighWatermark
        case 0x60: return fifoLowWatermark
        case 0x64: return geometryMicrocodeLoadLatch & Self.geometryMicrocodeLoadReadbackMask
        case 0x6c: return Self.chipRevision << 16 | UInt32(geometryProgramCounter)
        case 0x70: return UInt32(geometryProgramCounter)
        case 0x80: return memoryRefreshInterval
        case Self.finishFlagThreePortOffset: return finishFlagThree ? 1 : 0
        default: return nil
        }
    }

    mutating func writeRegister(offset: UInt32, value: UInt32) -> Bool {
        switch offset {
        case 0x00..<0x40: attributeJumpTable[Int(offset / 4)] = value
        case 0x44: geometryEngineCountRegister = value
        case 0x48:
            guard value <= 1 else { return false }
            finishFlagOne = value == 1
        case 0x4c:
            guard value <= 1 else { return false }
            finishFlagTwo = value == 1
        case 0x50:
            guard value <= 3 else { return false }
            dmaSynchronizationSource = value
        case Self.finishFlagThreePortOffset:
            // System software clears the flag here, and the kernel puts a
            // context's saved flag back.
            guard value <= 1 else { return false }
            finishFlagThree = value == 1
        case 0x54: fifoFullTimeout = value
        case 0x58: fifoEmptyTimeout = value
        case 0x5c: fifoHighWatermark = value
        case 0x60: fifoLowWatermark = value
        case 0x64:
            geometryMicrocodeLoadLatch = value
            geometryEngines.commitMicroword(at: geometryProgramCounter, commandEngineBits: value)
        case 0x70:
            guard value <= 0xffff else { return false }
            geometryProgramCounter = UInt16(value)
            geometryMicrocodeLoadLatch = geometryEngines.reloadStagingRegisters(from: geometryProgramCounter)
        case 0x78: microcodeReleased = true
        case 0x80: memoryRefreshInterval = value
        default: return false
        }
        return true
    }
}

// MARK: Saved states

extension ExpressGraphicsGeometryEngines {
    mutating func transferState(_ state: MachineState) {
        state("windowMemory", &windowMemory)
        state("microcodeMemory", &microcodeMemory)
    }
}

// MARK: Saved states

extension ExpressGraphicsCommandEngine {
    mutating func transferState(_ state: MachineState) {
        state.group("geometryEngines") { geometryEngines.transferState(state) }
        state("attributeJumpTable", &attributeJumpTable)
        state("geometryEngineCountRegister", &geometryEngineCountRegister)
        state("fifoFullTimeout", &fifoFullTimeout)
        state("fifoEmptyTimeout", &fifoEmptyTimeout)
        state("fifoHighWatermark", &fifoHighWatermark)
        state("fifoLowWatermark", &fifoLowWatermark)
        state("memoryRefreshInterval", &memoryRefreshInterval)
        state("geometryProgramCounter", &geometryProgramCounter)
        state("geometryMicrocodeLoadLatch", &geometryMicrocodeLoadLatch)
        state("microcodeReleased", &microcodeReleased)
        state("finishFlagOne", &finishFlagOne)
        state("finishFlagTwo", &finishFlagTwo)
        state("finishFlagThree", &finishFlagThree)
        state("dmaSynchronizationSource", &dmaSynchronizationSource)
    }
}
