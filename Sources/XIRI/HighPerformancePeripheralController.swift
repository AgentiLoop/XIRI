// HighPerformancePeripheralController.swift
// The HPC1.5 peripheral controller of the Indigo (physical 0x1fb80000).
// Only the registers system software probes are answered here; everything
// else in the window raises a bus error so drivers see the device as absent,
// as they would with an unpopulated board (NetBSD sgimips hpcreg.h).
//   0x0000-0x0087  Ethernet DMA channel registers (kept as storage; the
//                  Seeq 8003 behind them is not fitted)
//   0x0088-0x009f  SCSI DMA channel      (WesternDigitalSCSIController)
//   0x0120-0x0127  WD33C93A SCSI controller: address/aux status, data
//   0x00c0  endianness / revision      (HPC1_BIGENDIAN, revision 1.5 in bits 7:6)
//   0x01bf  auxiliary register         (console LED, serial EEPROM pins)
//   0x50000 system ID / board revision (read at physical 0x1fbd0000)
// The ZS serial controllers, the INT2 controller and the clock are separate
// devices placed inside this window by the machine.

import Foundation

public final class HighPerformancePeripheralController: MemoryMappedDevice {
    public var auxiliaryRegister: UInt8 = 0
    /// Board revision for the system ID register, bits 14:12.
    public var boardRevision: UInt32 = 0
    public let serialEEPROM = MicrowireSerialEEPROM()

    var dmaChannelRegisters = [UInt32](repeating: 0, count: 0xc0 / 4)
    public let scsiController: WesternDigitalSCSIController

    public init(scsiController: WesternDigitalSCSIController) {
        self.scsiController = scsiController
    }


    public func readRegister(offset: UInt32, byteCount: Int) -> UInt64? {
        switch offset {
        case 0x0088..<0x00a0:
            return UInt64(scsiController.readDMARegister(offset: offset & ~3))
        case 0x011c..<0x0124:
            let value = scsiController.readChipRegister(isDataRegister: false)
            return byteCount == 1 ? UInt64(value) : UInt64(value) << 8
        case 0x0124..<0x0128:
            let value = scsiController.readChipRegister(isDataRegister: true)
            return byteCount == 1 ? UInt64(value) : UInt64(value) << 8
        case 0x0000..<0x00c0:
            return UInt64(dmaChannelRegisters[Int(offset >> 2)])
        case 0x00c0...0x00c3:
            let revisionOneAndAHalf: UInt32 = 1 << 6
            return UInt64(revisionOneAndAHalf)
        case 0x01bc...0x01bf:
            let dataOutBit: UInt8 = serialEEPROM.dataOutputLevel ? 0x10 : 0
            return UInt64((auxiliaryRegister & ~0x10) | dataOutBit)
        case 0x50000...0x50003:
            return UInt64(boardRevision << 12)
        default:
            return nil
        }
    }

    public func writeRegister(offset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        switch offset {
        case 0x0088..<0x00a0:
            scsiController.writeDMARegister(offset: offset & ~3, value: UInt32(truncatingIfNeeded: value))
            return true
        case 0x011c..<0x0124:
            scsiController.writeChipRegister(isDataRegister: false, value: UInt8(truncatingIfNeeded: byteCount == 1 ? value : value >> 8))
            return true
        case 0x0124..<0x0128:
            scsiController.writeChipRegister(isDataRegister: true, value: UInt8(truncatingIfNeeded: byteCount == 1 ? value : value >> 8))
            return true
        case 0x0000..<0x00c0:
            dmaChannelRegisters[Int(offset >> 2)] = UInt32(truncatingIfNeeded: value)
            return true
        case 0x00c0...0x00c3:
            return true
        case 0x01bc...0x01bf:
            auxiliaryRegister = UInt8(truncatingIfNeeded: value)
            serialEEPROM.updatePins(
                chipSelect: (auxiliaryRegister & 0x02) != 0,
                serialClock: (auxiliaryRegister & 0x04) != 0,
                dataInput: (auxiliaryRegister & 0x08) != 0)
            return true
        default:
            return false
        }
    }
}

/// A 93CS56-style Microwire EEPROM (128 x 16 bits). Read command only; other
/// commands are accepted and ignored. Holds the board's identity words.
public final class MicrowireSerialEEPROM {
    public var storedWords = [UInt16](repeating: 0xffff, count: 128)
    var chipSelectWasHigh = false
    var serialClockWasHigh = false
    var shiftedInBits: UInt32 = 0
    var shiftedInBitCount = 0
    var outputWord: UInt16 = 0
    var outputBitsRemaining = 0
    public private(set) var dataOutputLevel = true

    public init() {}

    func updatePins(chipSelect: Bool, serialClock: Bool, dataInput: Bool) {
        defer { chipSelectWasHigh = chipSelect; serialClockWasHigh = serialClock }
        guard chipSelect else {
            shiftedInBits = 0; shiftedInBitCount = 0; outputBitsRemaining = 0; dataOutputLevel = true
            return
        }
        guard serialClock && !serialClockWasHigh else { return } // act on rising edges
        if outputBitsRemaining > 0 {
            outputBitsRemaining -= 1
            dataOutputLevel = ((outputWord >> UInt16(outputBitsRemaining)) & 1) != 0
            return
        }
        if shiftedInBitCount == 0 && !dataInput { return } // wait for the start bit
        shiftedInBits = (shiftedInBits << 1) | (dataInput ? 1 : 0)
        shiftedInBitCount += 1
        // Start bit + 2 opcode bits + 8 address bits (93CS56 uses 8 address bits).
        if shiftedInBitCount == 11 {
            let opcode = (shiftedInBits >> 8) & 3
            let address = Int(shiftedInBits & 0x7f)
            if opcode == 2 {
                outputWord = storedWords[address]
                outputBitsRemaining = 16
                dataOutputLevel = false // dummy zero bit precedes the data
            }
            shiftedInBits = 0
            shiftedInBitCount = 0
        }
    }
}
