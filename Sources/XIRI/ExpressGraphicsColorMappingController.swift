// ExpressGraphicsColorMappingController.swift
// Register model of one XMAP5 multimode colour mapper. The GR2 video backend
// carries five, one per pixel of each group of five, plus a broadcast window
// that writes all of them. Storage only; no pixel composition yet.
// Port offsets: NetBSD grtworeg.h revision 1.2 (XMAP5_MISC..XMAP5_FIFOSTATUS).
// Address stepping, the three-byte and packed colour-table transfers, the
// per-display-ID mode words and the idle status value: techomancer/gr2 XMAP5.h
// and techomancer/iris iris-gr2 (both BSD-3-Clause). Facts only, no code copied.
// Zeroed power-on contents and rejecting undocumented accesses are model choices.

struct ExpressGraphicsColorMappingController {
    enum Port: UInt32 {
        case miscellaneousRegisterData = 0x00
        case displayModeData = 0x04
        case colorLookupTableData = 0x08
        case signatureRegister = 0x0c
        case addressLowByte = 0x10
        case addressHighByte = 0x14
        case byteCounter = 0x18
        case transferStatus = 0x1c
    }

    static let colorLookupTableEntryCount = 0x2000
    static let displayModeCount = 32
    /// Blackout red, green and blue, popup page, cursor page and two controls.
    static let miscellaneousRegisterCount = 7
    /// Bit 0 clear: not busy. Bit 1 set: room for a burst of colour-table writes.
    static let idleTransferStatus: UInt8 = 0x02

    /// Thirteen bits: colour-table index, display mode byte address or
    /// miscellaneous register number.
    private(set) var addressPointer: UInt16 = 0
    private(set) var miscellaneousRegisters = [UInt8](repeating: 0, count: miscellaneousRegisterCount)
    /// One 32-bit mode word for each display ID.
    private(set) var displayModes = [UInt32](repeating: 0, count: displayModeCount)
    /// Entries hold red in bits 23...16, green in 15...8 and blue in 7...0.
    private(set) var colorLookupTable = [UInt32](repeating: 0, count: colorLookupTableEntryCount)
    /// Red, then green, of a colour-table entry arriving one byte at a time.
    private var pendingColorComponents = [UInt8]()

    private mutating func advanceAddressPointer(by distance: UInt16) {
        addressPointer = (addressPointer + distance) & 0x1fff
    }

    func read(port: Port, byteCount: Int) -> UInt64? {
        guard byteCount == 1 || byteCount == 4 else { return nil }
        switch port {
        case .addressLowByte: return UInt64(addressPointer & 0xff)
        case .addressHighByte: return UInt64(addressPointer >> 8)
        case .transferStatus: return UInt64(Self.idleTransferStatus)
        default: return nil
        }
    }

    mutating func write(port: Port, byteCount: Int, value: UInt64) -> Bool {
        switch port {
        case .miscellaneousRegisterData:
            guard byteCount == 1 || byteCount == 4, value <= 0xff,
                  addressPointer < Self.miscellaneousRegisterCount else { return false }
            miscellaneousRegisters[Int(addressPointer)] = UInt8(value)
            advanceAddressPointer(by: 1)
        case .displayModeData:
            // The mode table is byte addressed: display ID times four.
            guard byteCount == 4, value <= 0xffff_ffff, addressPointer & 3 == 0,
                  addressPointer < Self.displayModeCount * 4 else { return false }
            displayModes[Int(addressPointer / 4)] = UInt32(value)
            advanceAddressPointer(by: 4)
        case .colorLookupTableData:
            if byteCount == 4 {
                // One whole entry: red, green, blue from the top byte down.
                guard value <= 0xffff_ffff else { return false }
                colorLookupTable[Int(addressPointer)] = UInt32(value) >> 8
                pendingColorComponents.removeAll()
                advanceAddressPointer(by: 1)
            } else {
                guard byteCount == 1, value <= 0xff else { return false }
                guard pendingColorComponents.count == 2 else {
                    pendingColorComponents.append(UInt8(value))
                    return true
                }
                colorLookupTable[Int(addressPointer)] = UInt32(pendingColorComponents[0]) << 16
                    | UInt32(pendingColorComponents[1]) << 8 | UInt32(value)
                pendingColorComponents.removeAll()
                advanceAddressPointer(by: 1)
            }
        case .addressLowByte:
            guard byteCount == 1 || byteCount == 4, value <= 0xff else { return false }
            addressPointer = addressPointer & 0x1f00 | UInt16(value)
            pendingColorComponents.removeAll()
        case .addressHighByte:
            guard byteCount == 1 || byteCount == 4, value <= 0x1f else { return false }
            addressPointer = addressPointer & 0x00ff | UInt16(value) << 8
            pendingColorComponents.removeAll()
        case .signatureRegister, .byteCounter, .transferStatus:
            return false
        }
        return true
    }
}
