// ExpressGraphicsVideoTimingController.swift
// The VC1 video timing controller as wired on the GR2 board: seven directly
// mapped ports instead of LG1's function-select indirection. Storage only;
// no timing generation, cursor or display-ID evaluation yet.
// Port offsets: NetBSD grtworeg.h revision 1.2 (VC1_COMMAND..VC1_SYSCTL).
// Sixteen-bit data transfers advancing the address by two, the 32 KiB table
// memory and the revision probe at test address 5: techomancer/gr2 VC1.h and
// techomancer/iris iris-gr2 (both BSD-3-Clause). Facts only, no code copied.
// Register widths reuse the masks the LG1 model checked against the IP20 PROM.
// Zeroed power-on contents and rejecting undocumented accesses are model choices.

struct ExpressGraphicsVideoTimingController {
    enum Port: UInt32 {
        case internalRegisterData = 0x00
        case displayModeData = 0x04
        case tableMemoryData = 0x08
        case testRegister = 0x0c
        case addressLowByte = 0x10
        case addressHighByte = 0x14
        case systemControl = 0x18
    }

    static let tableMemorySize = 0x8000
    /// Same value as the LG1 model's VC1; system software masks the low 3 bits.
    static let chipRevision: UInt8 = LightEntryGraphics.videoControllerChipRevision

    /// Byte address shared by the internal registers and the table memory.
    private(set) var addressPointer: UInt16 = 0
    private(set) var systemControl: UInt8 = 0
    /// Byte addressed; sixteen-bit registers hold the high byte first.
    private(set) var internalRegisters = [UInt8](repeating: 0, count: 0x100)
    /// Line and frame timing tables, cursor glyph and display-ID tables.
    private(set) var tableMemory = [UInt8](repeating: 0, count: tableMemorySize)

    func sixteenBitInternalRegister(at address: Int) -> UInt16 {
        UInt16(internalRegisters[address]) << 8 | UInt16(internalRegisters[address + 1])
    }

    func sixteenBitTableMemoryWord(at address: Int) -> UInt16 {
        UInt16(tableMemory[address]) << 8 | UInt16(tableMemory[(address + 1) % Self.tableMemorySize])
    }

    /// Data ports move sixteen bits (byteCount 2 or 4); the others one byte
    /// (byteCount 1 or 4).
    mutating func read(port: Port, byteCount: Int) -> UInt64? {
        switch port {
        case .internalRegisterData:
            guard byteCount == 2 || byteCount == 4, addressPointer < 0xff else { return nil }
            defer { addressPointer &+= 2 }
            return UInt64(sixteenBitInternalRegister(at: Int(addressPointer)))
        case .tableMemoryData:
            guard byteCount == 2 || byteCount == 4 else { return nil }
            defer { addressPointer &+= 2 }
            return UInt64(sixteenBitTableMemoryWord(at: Int(addressPointer) % Self.tableMemorySize))
        case .testRegister:
            guard byteCount == 1 || byteCount == 4, addressPointer == 5 else { return nil }
            addressPointer &+= 1
            return UInt64(Self.chipRevision)
        case .addressLowByte:
            return byteCount == 1 || byteCount == 4 ? UInt64(addressPointer & 0xff) : nil
        case .addressHighByte:
            return byteCount == 1 || byteCount == 4 ? UInt64(addressPointer >> 8) : nil
        case .systemControl:
            return byteCount == 1 || byteCount == 4 ? UInt64(systemControl) : nil
        case .displayModeData:
            return nil
        }
    }

    mutating func write(port: Port, byteCount: Int, value: UInt64) -> Bool {
        switch port {
        case .internalRegisterData:
            guard byteCount == 2 || byteCount == 4, value <= 0xffff, addressPointer < 0xff else { return false }
            let address = Int(addressPointer)
            internalRegisters[address] = UInt8(value >> 8)
                & LightEntryGraphics.videoControllerRegisterMask(address: address)
            internalRegisters[address + 1] = UInt8(value & 0xff)
                & LightEntryGraphics.videoControllerRegisterMask(address: address + 1)
            addressPointer &+= 2
        case .tableMemoryData:
            guard byteCount == 2 || byteCount == 4, value <= 0xffff else { return false }
            let address = Int(addressPointer) % Self.tableMemorySize
            tableMemory[address] = UInt8(value >> 8)
            tableMemory[(address + 1) % Self.tableMemorySize] = UInt8(value & 0xff)
            addressPointer &+= 2
        case .addressLowByte:
            guard byteCount == 1 || byteCount == 4, value <= 0xff else { return false }
            addressPointer = addressPointer & 0xff00 | UInt16(value)
        case .addressHighByte:
            guard byteCount == 1 || byteCount == 4, value <= 0xff else { return false }
            addressPointer = addressPointer & 0x00ff | UInt16(value) << 8
        case .systemControl:
            guard byteCount == 1 || byteCount == 4, value <= 0xff else { return false }
            systemControl = UInt8(value)
        case .testRegister, .displayModeData:
            return false
        }
        return true
    }
}

// MARK: Saved states

extension ExpressGraphicsVideoTimingController {
    mutating func transferState(_ state: MachineState) {
        state("addressPointer", &addressPointer)
        state("systemControl", &systemControl)
        state("internalRegisters", &internalRegisters)
        state("tableMemory", &tableMemory)
    }
}
