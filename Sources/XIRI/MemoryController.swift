// MemoryController.swift
// The SGI MC memory controller (physical 0x1fa00000) of the Indigo IP20.
// Registers are 32 bits wide on 8-byte boundaries, the value in the second
// word (NetBSD sgimips imcreg.h): CPU control 0x04/0x0c, watchdog 0x14,
// system id 0x1c, RPSS divider 0x2c, EEPROM 0x34, GIO64 arbitration 0x84,
// memory configuration 0xc4/0xcc, error address/status 0xe4..0xfc and the
// RPSS counter at 0x1004.

import Foundation

public final class MemoryController: MemoryMappedDevice, TimedDevice {
    var registerValues: [UInt32: UInt32] = [:]
    public var cpuErrorAddress: UInt32 = 0
    public var cpuErrorStatus: UInt32 = 0
    public var gioErrorAddress: UInt32 = 0
    public var gioErrorStatus: UInt32 = 0
    var currentInstructionCount: UInt64 = 0
    public let mainMemorySizeInBytes: UInt32
    /// MC revision. Bit 4 (EISA present) stays clear on the Indigo.
    public static let systemIdentificationValue: UInt32 = 0x0000_0001

    /// Receives the four bank descriptors whenever MEMCFG0/1 change.
    public var memoryBankConfigurationHandler: (([UInt16]) -> Void)?

    public var memoryBankDescriptors: [UInt16] {
        let first = registerValues[0xc4] ?? 0, second = registerValues[0xcc] ?? 0
        return [UInt16(first >> 16), UInt16(first & 0xffff), UInt16(second >> 16), UInt16(second & 0xffff)]
    }

    public init(mainMemorySizeInBytes: UInt32) {
        self.mainMemorySizeInBytes = mainMemorySizeInBytes
        registerValues[0x04] = 0x0000_0010 // CPU control 0: refresh enabled
        registerValues[0x2c] = 0x0000_0104 // RPSS: increment 1 every 4+1 bus clocks
        registerValues[0xc4] = memoryConfigurationValue(firstBankIndex: 0)
        registerValues[0xcc] = memoryConfigurationValue(firstBankIndex: 2)
    }

    /// Memory configuration: two 16-bit bank descriptors per register, each
    /// with a valid bit (13), a size field (12:8, in 4 MB units minus one when
    /// the bank uses 1 Mbit-deep SIMMs) and the bank base address >> 22.
    /// Memory is described as up to four equal banks starting at 0x08000000.
    func memoryConfigurationValue(firstBankIndex: Int) -> UInt32 {
        let bankCount = UInt32(PhysicalAddressSpace.memoryBankCount)
        let bankSize = mainMemorySizeInBytes / bankCount
        var descriptors: UInt32 = 0
        for slot in 0..<2 {
            let bankIndex = UInt32(firstBankIndex + slot)
            var descriptor: UInt32 = 0
            if bankIndex < bankCount {
                let bankBase = PhysicalAddressSpace.mainMemoryPhysicalBase + bankIndex * bankSize
                let sizeUnits = (bankSize / 0x0040_0000) - 1
                descriptor = 0x2000 | ((sizeUnits & 0x1f) << 8) | ((bankBase >> 22) & 0xff)
            }
            descriptors |= descriptor << (slot == 0 ? 16 : 0)
        }
        return descriptors
    }

    /// Latches a failed access. Error status bits as the IP20 PROM decodes
    /// them: CPU 0x400 = address error (nothing at that address); GIO
    /// 0x400 = bus timeout. Bits 7:0 flag the byte lanes involved.
    public func recordBusFault(_ fault: PhysicalBusFault) {
        let isGraphicsInputOutputAddress = fault.physicalAddress >= 0x1f00_0000 && fault.physicalAddress < 0x1fa0_0000
        let byteLanes: UInt32 = 0xf0 >> (fault.physicalAddress & 4)
        if isGraphicsInputOutputAddress {
            gioErrorAddress = fault.physicalAddress
            gioErrorStatus = 0x400 | byteLanes
        } else {
            cpuErrorAddress = fault.physicalAddress
            cpuErrorStatus = 0x400 | byteLanes
        }
    }

    public func advanceEmulatedTime(toInstructionCount currentInstructionCount: UInt64) {
        self.currentInstructionCount = currentInstructionCount
    }

    public func readRegister(offset: UInt32, byteCount: Int) -> UInt64? {
        let registerOffset = offset & ~0x3
        let value: UInt32
        switch registerOffset {
        case 0x1c: value = MemoryController.systemIdentificationValue
        case 0xe4: value = cpuErrorAddress
        case 0xec: value = cpuErrorStatus
        case 0xf4: value = gioErrorAddress
        case 0xfc: value = gioErrorStatus
        case 0x1004:
            // RPSS counter: 50 MHz bus clock divided by 4+1 -> one tick per 10 instructions.
            value = UInt32(truncatingIfNeeded: currentInstructionCount / 10)
        default: value = registerValues[registerOffset] ?? 0
        }
        if tracesRegisterAccess && registerOffset != 0x1004 { FileHandle.standardError.write("mc read 0x\(String(offset, radix: 16)) -> 0x\(String(value, radix: 16))\n".data(using: .utf8)!) }
        return UInt64(value)
    }

    public var tracesRegisterAccess = ProcessInfo.processInfo.environment["XIRI_TRACE_MC"] != nil

    public func writeRegister(offset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        let registerOffset = offset & ~0x3
        if tracesRegisterAccess { FileHandle.standardError.write("mc write 0x\(String(offset, radix: 16)) = 0x\(String(value, radix: 16))\n".data(using: .utf8)!) }
        switch registerOffset {
        case 0xe4, 0xec: cpuErrorStatus = 0; cpuErrorAddress = 0
        case 0xf4, 0xfc: gioErrorStatus = 0; gioErrorAddress = 0
        case 0x1c, 0x1004: break
        default: registerValues[registerOffset] = UInt32(truncatingIfNeeded: value)
        }
        if registerOffset == 0xc4 || registerOffset == 0xcc { memoryBankConfigurationHandler?(memoryBankDescriptors) }
        return true
    }
}
