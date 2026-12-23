// HighPerformancePeripheralController.swift
// The HPC1.5 peripheral controller of the Indigo (physical 0x1fb80000).
// Only the registers system software probes are answered here; everything
// else in the window raises a bus error so drivers see the device as absent,
// as they would with an unpopulated board (NetBSD sgimips hpcreg.h).
//   0x0000-0x005f  Ethernet DMA channel  (SeeqEthernetController)
//   0x0088-0x009f  SCSI DMA channel      (WesternDigitalSCSIController)
//   0x00a8-0x00bf  Centronics port DMA channel, 0x0135 its status  (IndigoParallelPort)
//   0x0100-0x011f  Seeq 80C03 Ethernet controller registers (SeeqEthernetController)
//   0x0120-0x0127  WD33C93A SCSI controller: address/aux status, data
//   0x0180-0x01b7  Hollywood audio DSP registers  (IndigoAudioSystem)
//   0x60000-0x7ffff Hollywood DSP SRAM, 24-bit words in 32-bit slots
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
    public let ethernetController = SeeqEthernetController()
    public let audioSystem = IndigoAudioSystem()
    public let parallelPort = IndigoParallelPort()

    public init(scsiController: WesternDigitalSCSIController) {
        self.scsiController = scsiController
    }


    public func readRegister(offset: UInt32, byteCount: Int) -> UInt64? {
        switch offset {
        case 0x0088..<0x00a0:
            return UInt64(scsiController.readDMARegister(offset: offset & ~3))
        case 0x0100..<0x0120:
            return UInt64(ethernetController.readRegister(index: Int((offset - 0x100) >> 2)))
        case 0x0120..<0x0124:
            let value = scsiController.readChipRegister(isDataRegister: false)
            return byteCount == 1 ? UInt64(value) : UInt64(value) << 8
        case 0x0124..<0x0128:
            let value = scsiController.readChipRegister(isDataRegister: true)
            return byteCount == 1 ? UInt64(value) : UInt64(value) << 8
        case 0x0000..<0x0060:
            return UInt64(ethernetController.readChannelRegister(offset: offset))
        case 0x00a8..<0x00c0:
            return UInt64(parallelPort.readRegister(offset: offset & ~3))
        case 0x0134..<0x0138:
            return UInt64(parallelPort.readStatus())
        case 0x0060..<0x00c0:
            return UInt64(dmaChannelRegisters[Int(offset >> 2)])
        case 0x0180..<0x01b8:
            return UInt64(audioSystem.readHostRegister(offset: offset))
        case 0x60000..<0x80000:
            guard [1, 2, 4, 8].contains(byteCount), offset <= 0x80000 - UInt32(byteCount) else { return nil }
            var value: UInt64 = 0
            for byteIndex in 0..<byteCount {
                let address = offset - 0x60000 + UInt32(byteIndex)
                let shift = (3 - (address & 3)) * 8
                let byte = (audioSystem.sharedMemory[Int(address >> 2)] >> shift) & 0xff
                value = (value << 8) | UInt64(byte)
            }
            return value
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
        case 0x0100..<0x0120:
            ethernetController.writeRegister(index: Int((offset - 0x100) >> 2), value: UInt8(truncatingIfNeeded: value))
            return true
        case 0x0120..<0x0124:
            scsiController.writeChipRegister(isDataRegister: false, value: UInt8(truncatingIfNeeded: byteCount == 1 ? value : value >> 8))
            return true
        case 0x0124..<0x0128:
            scsiController.writeChipRegister(isDataRegister: true, value: UInt8(truncatingIfNeeded: byteCount == 1 ? value : value >> 8))
            return true
        case 0x0000..<0x0060:
            ethernetController.writeChannelRegister(offset: offset, value: UInt32(truncatingIfNeeded: value))
            return true
        case 0x00a8..<0x00c0:
            parallelPort.writeRegister(offset: offset & ~3, value: UInt32(truncatingIfNeeded: value))
            return true
        case 0x0134..<0x0138:
            parallelPort.writeStatus(UInt8(truncatingIfNeeded: value))
            return true
        case 0x0060..<0x00c0:
            dmaChannelRegisters[Int(offset >> 2)] = UInt32(truncatingIfNeeded: value)
            return true
        case 0x0180..<0x01b8:
            audioSystem.writeHostRegister(offset: offset, value: UInt32(truncatingIfNeeded: value))
            return true
        case 0x60000..<0x80000:
            guard [1, 2, 4, 8].contains(byteCount), offset <= 0x80000 - UInt32(byteCount) else { return false }
            for byteIndex in 0..<byteCount {
                let address = offset - 0x60000 + UInt32(byteIndex)
                let shift = (3 - (address & 3)) * 8
                let byte = UInt32(truncatingIfNeeded: value >> ((byteCount - 1 - byteIndex) * 8)) & 0xff
                let index = Int(address >> 2)
                audioSystem.sharedMemory[index] = ((audioSystem.sharedMemory[index] & ~(0xff << shift))
                    | (byte << shift)) & 0x00ff_ffff
            }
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

/// A 93CS56 Microwire serial EEPROM (128 x 16 bits), the Indigo's NVRAM.
/// Commands follow the 93C56 data sheet: start bit, 2-bit opcode, 8-bit
/// address (A7 ignored), then for WRITE/WRAL 16 data bits, MSB first.
///   10 READ   01 WRITE   11 ERASE   00 + address 11xxxxxx EWEN,
///   00xxxxxx EWDS, 10xxxxxx ERAL, 01xxxxxx WRAL.
/// DO presents a dummy 0 then the 16 data bits of a READ; after a write it
/// reads 1 (ready) because programming completes instantly.
public final class MicrowireSerialEEPROM {
    public var storedWords = [UInt16](repeating: 0xffff, count: 128)
    /// Called after every change so the contents can be saved to disk.
    public var contentsChangedHandler: (([UInt16]) -> Void)?
    var serialClockWasHigh = false
    var shiftedInBits: UInt32 = 0
    var shiftedInBitCount = 0
    var outputWord: UInt16 = 0
    var outputBitsRemaining = 0
    var writesEnabled = false
    var pendingWriteAddress: Int?
    var pendingWriteAll = false
    public private(set) var dataOutputLevel = true

    public init() {
        // Factory Ethernet identity at EEPROM bytes 250...255. The IP20 PROM
        // requires the SGI prefix before publishing its eaddr variable.
        storedWords[125] = 0x0800
        storedWords[126] = 0x6912
        storedWords[127] = 0x3456
    }

    public func loadContents(bigEndianBytes bytes: [UInt8]) {
        for wordIndex in 0..<min(128, bytes.count / 2) {
            storedWords[wordIndex] = UInt16(bytes[wordIndex * 2]) << 8 | UInt16(bytes[wordIndex * 2 + 1])
        }
    }

    public var contentsAsBigEndianBytes: [UInt8] { storedWords.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xff)] } }

    func resetCommandState() {
        shiftedInBits = 0; shiftedInBitCount = 0; outputBitsRemaining = 0
        pendingWriteAddress = nil; pendingWriteAll = false
    }

    func updatePins(chipSelect: Bool, serialClock: Bool, dataInput: Bool) {
        defer { serialClockWasHigh = serialClock }
        guard chipSelect else {
            resetCommandState()
            dataOutputLevel = true
            return
        }
        guard serialClock && !serialClockWasHigh else { return } // act on rising edges
        if outputBitsRemaining > 0 {
            outputBitsRemaining -= 1
            dataOutputLevel = ((outputWord >> UInt16(outputBitsRemaining)) & 1) != 0
            return
        }
        let receivingWriteData = pendingWriteAddress != nil || pendingWriteAll
        if shiftedInBitCount == 0 && !dataInput && !receivingWriteData { return } // wait for the start bit
        shiftedInBits = (shiftedInBits << 1) | (dataInput ? 1 : 0)
        shiftedInBitCount += 1
        if pendingWriteAddress != nil || pendingWriteAll {
            guard shiftedInBitCount == 16 else { return }
            let dataWord = UInt16(truncatingIfNeeded: shiftedInBits)
            if writesEnabled {
                if pendingWriteAll { for index in 0..<128 { storedWords[index] = dataWord } }
                else if let address = pendingWriteAddress { storedWords[address] = dataWord }
                contentsChangedHandler?(storedWords)
            }
            resetCommandState()
            dataOutputLevel = true
            return
        }
        guard shiftedInBitCount == 11 else { return }
        let opcode = (shiftedInBits >> 8) & 3
        let addressField = Int(shiftedInBits & 0xff)
        let address = addressField & 0x7f
        shiftedInBits = 0
        shiftedInBitCount = 0
        switch opcode {
        case 2: // READ
            outputWord = storedWords[address]
            outputBitsRemaining = 16
            dataOutputLevel = false // dummy zero bit precedes the data
        case 1: // WRITE: 16 data bits follow
            pendingWriteAddress = address
            shiftedInBitCount = 0
        case 3: // ERASE
            if writesEnabled { storedWords[address] = 0xffff; contentsChangedHandler?(storedWords) }
            dataOutputLevel = true
        default:
            switch addressField >> 6 {
            case 3: writesEnabled = true
            case 0: writesEnabled = false
            case 2: if writesEnabled { storedWords = [UInt16](repeating: 0xffff, count: 128); contentsChangedHandler?(storedWords) }
            default: pendingWriteAll = true; shiftedInBitCount = 0
            }
            dataOutputLevel = true
        }
    }
}

// MARK: Saved states

extension MicrowireSerialEEPROM {
    func transferState(_ state: MachineState) {
        state("storedWords", &storedWords)
        state("serialClockWasHigh", &serialClockWasHigh)
        state("shiftedInBits", &shiftedInBits)
        state("shiftedInBitCount", &shiftedInBitCount)
        state("outputWord", &outputWord)
        state("outputBitsRemaining", &outputBitsRemaining)
        state("writesEnabled", &writesEnabled)
        state("pendingWriteAddress", &pendingWriteAddress)
        state("pendingWriteAll", &pendingWriteAll)
        state("dataOutputLevel", &dataOutputLevel)
    }
}

// MARK: Saved states

extension HighPerformancePeripheralController {
    func transferState(_ state: MachineState) {
        state("auxiliaryRegister", &auxiliaryRegister)
        state("boardRevision", &boardRevision)
        state("dmaChannelRegisters", &dmaChannelRegisters)
    }
}
