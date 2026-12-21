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
        guard let range = sharedMemoryRange(offset: offset, byteCount: byteCount) else { return nil }
        var value: UInt64 = 0
        for index in range { value = (value << 8) | UInt64(sharedMemory[index]) }
        return value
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
            handled = range != nil
        }
        registerAccessHandler?(RegisterAccess(offset: offset, byteCount: byteCount, value: value,
                                              wasWrite: true, handled: handled))
        return handled
    }
}
