// ExpressGraphics.swift
// Initial GR2/XS24 host interface; not yet a bootable graphics device.
// Register addresses and probe value: NetBSD grtworeg.h revision 1.2
// (2005-12-11), memory map and HQ2_MYSTERY. Only hardware facts are used.
// Shared RAM uses the machine's big-endian byte order. Subword accesses
// here are a model assumption awaiting real-board/PROM validation.
// Unknown registers deliberately fail instead of pretending commands finish.

public final class ExpressGraphics: MemoryMappedDevice {
    public static let physicalAddress: UInt32 = 0x1f00_0000
    public static let graphicsSlotLength: UInt32 = 0x0040_0000
    public static let sharedMemorySize: UInt32 = 0x0002_0000
    public static let identificationOffset: UInt32 = 0x0006_a07c

    private var sharedMemory = [UInt8](repeating: 0, count: Int(sharedMemorySize))
    // Provisional aperture ending before GE7; storage only, not HQ2 execution.
    // Zero initialization and full word retention are model assumptions.
    private var hq2Microcode = [UInt32](repeating: 0, count: 0x8000 / 4)

    private func hq2MicrocodeIndex(offset: UInt32, byteCount: Int) -> Int? {
        guard byteCount == 4, offset >= 0x60000, offset < 0x68000,
              offset & 3 == 0 else { return nil }
        return Int((offset - 0x60000) / 4)
    }

    public init() {}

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

    public func readRegister(offset: UInt32, byteCount: Int) -> UInt64? {
        let value = readRegisterUntraced(offset: offset, byteCount: byteCount)
        registerAccessHandler?(RegisterAccess(offset: offset, byteCount: byteCount, value: value,
                                              wasWrite: false, handled: value != nil))
        return value
    }

    private func readRegisterUntraced(offset: UInt32, byteCount: Int) -> UInt64? {
        if let index = hq2MicrocodeIndex(offset: offset, byteCount: byteCount) {
            return UInt64(hq2Microcode[index])
        }
        if offset == Self.identificationOffset && byteCount == 4 {
            return 0xdead_beef
        }
        if let (engine, word) = geometryEngineWindowWord(offset: offset, byteCount: byteCount) {
            return UInt64(commandEngine.geometryEngines.readWindow(engine: engine, word: word))
        }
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
            case 0x0006_c004: return 0x12 // Backend revision 1, 24 planes, no Z.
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
        guard byteCount == 4, offset >= 0x0006_a000, offset < 0x0006_a084, offset & 3 == 0 else { return nil }
        return offset - 0x0006_a000
    }

    // Only documented values are accepted; anything else stays unsupported.
    private func writeBoardControl(offset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        if let (engine, word) = geometryEngineWindowWord(offset: offset, byteCount: byteCount) {
            commandEngine.geometryEngines.writeWindow(engine: engine, word: word,
                                                      value: UInt32(truncatingIfNeeded: value))
            return true
        }
        if let registerOffset = commandEngineRegisterOffset(offset: offset, byteCount: byteCount) {
            return commandEngine.writeRegister(offset: registerOffset, value: UInt32(truncatingIfNeeded: value))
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
        } else {
            handled = range != nil || writeBoardControl(offset: offset, byteCount: byteCount, value: value)
        }
        registerAccessHandler?(RegisterAccess(offset: offset, byteCount: byteCount, value: value,
                                              wasWrite: true, handled: handled))
        return handled
    }
}
