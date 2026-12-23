// MemoryController.swift
// The SGI MC memory controller (physical 0x1fa00000) of the Indigo IP20.
// Registers are 32 bits wide on 8-byte boundaries, the value in the second
// word (NetBSD sgimips imcreg.h): CPU control 0x04/0x0c, watchdog 0x14,
// system id 0x1c, RPSS divider 0x2c, EEPROM 0x34, GIO64 arbitration 0x84,
// memory configuration 0xc4/0xcc, error address/status 0xe4..0xfc and the
// RPSS counter at 0x1004.
//
// The MC also holds the graphics ("virtual") DMA engine that IRIS GL uses to
// move pixel rectangles between user memory and the graphics board. Register
// names are those of IRIX <sys/mc.h>; what they do follows the IRIX 5.3
// kernel's driver (vdma.o: VdmaInit, MCdma, vdma_wait, vdma_fault,
// vdma_set_tlb):
//   0x164 DMA_CAUSE   written 0 to acknowledge
//   0x16c DMA_CTL     bit 4 interrupt when the engine stops (INT2 local 0
//                     bit 4), bit 8 translate DMA_MEMADR through the DMA TLB
//   0x184+16n / 0x18c+16n  DMA TLB entry n (0-3): the 4 MB region
//                     (address & 0xffc00000) and its page table as
//                     page frame << 6 | 2 (valid); page table entries are
//                     R4000 EntryLo words (frame << 6, bit 2 dirty, bit 1 valid)
//   0x2004 DMA_MEMADR current memory address
//   0x2014 DMA_SIZE   lines << 16 | bytes per line
//   0x201c DMA_STRIDE line zoom << 16 | bytes skipped after each line
//   0x202c DMA_GIO_ADRS  GIO address (the same for every word); starts DMA
//   0x2034 DMA_MODE   bit 1: from the GIO bus to memory; bit 3: fill, the
//                     word in the GIO address register is the data (the boot
//                     PROM clears all of memory this way, the kernel's
//                     start-up probe fills one word)
//   0x2044 DMA_STDMA  1 resumes after a fault
//   0x204c DMA_RUN    bit 6 running, bit 3 complete, bit 0 page not valid
//                     (the kernel validates it and resumes), other bits fatal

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

    // MARK: Graphics DMA

    /// Bus accessors wired by the machine; nil results are bus errors.
    public var physicalWordReader: ((UInt32) -> UInt32?)?
    public var physicalWordWriter: ((UInt32, UInt32) -> Bool)?
    /// GIO writes retain memory byte alignment and byte enables (bit 3 = MSB).
    public var graphicsDMAWordWriter: ((UInt32, UInt32, UInt8) -> Bool)?
    public var physicalByteReader: ((UInt32) -> UInt8?)?
    public var physicalByteWriter: ((UInt32, UInt8) -> Bool)?
    /// Stores bytes into main memory in one go (for fills).
    public var physicalMemoryWriter: (([UInt8], UInt32) -> Void)?
    /// Raises or lowers the "graphics DMA done" interrupt (INT2 local 0 bit 4).
    public var graphicsDMAInterruptLineSetter: ((Bool) -> Void)?
    var dmaStatus: UInt32 = 0
    var isRunningGraphicsDMA = false
    var dmaLinesRemaining = 0, dmaBytesRemainingInLine = 0, dmaLineRepeatsRemaining = 0
    var dmaLineStartAddress: UInt32 = 0
    public private(set) var graphicsDMAWordCount: UInt64 = 0

    static let dmaStatusComplete: UInt32 = 0x08
    static let dmaStatusPageNotValid: UInt32 = 0x01
    static let dmaStatusNoTranslation: UInt32 = 0x02
    static let dmaStatusMemoryError: UInt32 = 0x10
    static let dmaStatusBusError: UInt32 = 0x20

    /// Translates a DMA memory address; nil with dmaStatus set on a fault.
    func translateDMAAddress(_ address: UInt32, forWriting: Bool) -> UInt32? {
        guard (registerValues[0x16c] ?? 0) & 0x100 != 0 else { return address }
        for entry in 0..<4 {
            let high = registerValues[UInt32(0x184 + entry * 16)] ?? 0, low = registerValues[UInt32(0x18c + entry * 16)] ?? 0
            guard low & 2 != 0, high == address & 0xffc0_0000 else { continue }
            let pageTable = (low & 0x3fff_ffc0) << 6
            guard let pageTableEntry = physicalWordReader?(pageTable + ((address >> 12) & 0x3ff) * 4) else {
                dmaStatus = MemoryController.dmaStatusMemoryError; return nil
            }
            guard pageTableEntry & 2 != 0, !forWriting || pageTableEntry & 4 != 0 else {
                dmaStatus = MemoryController.dmaStatusPageNotValid; return nil
            }
            return (pageTableEntry & 0x3fff_ffc0) << 6 | (address & 0xfff)
        }
        dmaStatus = MemoryController.dmaStatusNoTranslation
        return nil
    }

    /// Runs the transfer until it completes or faults. Each word goes to or
    /// comes from the one GIO address (a REX register); memory is read and
    /// written a byte at a time so that words may straddle pages.
    func runGraphicsDMA() {
        let toMemory = (registerValues[0x2034] ?? 0) & 2 != 0
        let fills = (registerValues[0x2034] ?? 0) & 8 != 0
        let gioAddress = registerValues[0x202c] ?? 0
        let size = registerValues[0x2014] ?? 0, stride = registerValues[0x201c] ?? 0
        let bytesPerLine = Int(size & 0xffff)
        let lineSkip = UInt32(bitPattern: Int32(Int16(truncatingIfNeeded: stride)))
        let lineZoom = max(1, Int(stride >> 16))
        dmaStatus = 0
        graphicsDMAInterruptLineSetter?(false)
        isRunningGraphicsDMA = true
        defer { isRunningGraphicsDMA = false }
        if fills && toMemory && (registerValues[0x16c] ?? 0) & 0x100 == 0 && lineSkip == 0 && lineZoom == 1,
           let writer = physicalMemoryWriter, dmaBytesRemainingInLine == bytesPerLine, bytesPerLine % 4 == 0 {
            // A plain fill of physical memory: do it in large pieces.
            var remaining = dmaLinesRemaining * bytesPerLine
            var pattern = [UInt8](repeating: 0, count: min(remaining, 0x10000))
            for index in 0..<pattern.count { pattern[index] = UInt8(truncatingIfNeeded: gioAddress >> UInt32(24 - (index & 3) * 8)) }
            var address = registerValues[0x2004] ?? 0
            while remaining > 0 {
                let piece = min(remaining, pattern.count)
                writer(piece == pattern.count ? pattern : Array(pattern[0..<piece]), address)
                address &+= UInt32(piece)
                remaining -= piece
            }
            registerValues[0x2004] = address
            dmaLinesRemaining = 0
        }
        while dmaLinesRemaining > 0 {
            if dmaBytesRemainingInLine <= 0 {
                dmaLineRepeatsRemaining -= 1
                if dmaLineRepeatsRemaining > 0 {
                    registerValues[0x2004] = dmaLineStartAddress
                } else {
                    dmaLinesRemaining -= 1
                    dmaLineRepeatsRemaining = lineZoom
                    registerValues[0x2004] = (registerValues[0x2004] ?? 0) &+ lineSkip
                    dmaLineStartAddress = registerValues[0x2004] ?? 0
                }
                dmaBytesRemainingInLine = bytesPerLine
                continue
            }
            let address = registerValues[0x2004] ?? 0
            let firstLane = toMemory ? 0 : Int(address & 3)
            let byteCount = min(4 - firstLane, dmaBytesRemainingInLine)
            var physicalAddresses = [UInt32]()
            for index in 0..<byteCount {
                guard let physical = translateDMAAddress(address &+ UInt32(index), forWriting: toMemory) else { break }
                physicalAddresses.append(physical)
            }
            guard physicalAddresses.count == byteCount else { break }
            if toMemory {
                guard let word = fills ? gioAddress : physicalWordReader?(gioAddress) else { dmaStatus = MemoryController.dmaStatusBusError; break }
                for (index, physical) in physicalAddresses.enumerated() {
                    guard physicalByteWriter?(physical, UInt8(truncatingIfNeeded: word >> UInt32(24 - index * 8))) == true else {
                        dmaStatus = MemoryController.dmaStatusMemoryError; break
                    }
                }
            } else {
                var word: UInt32 = 0
                for (index, physical) in physicalAddresses.enumerated() {
                    guard let byte = physicalByteReader?(physical) else { dmaStatus = MemoryController.dmaStatusMemoryError; break }
                    word |= UInt32(byte) << UInt32(24 - (firstLane + index) * 8)
                }
                if dmaStatus == 0 {
                    let lanes = UInt8(((1 << byteCount) - 1) << (4 - firstLane - byteCount))
                    let written = graphicsDMAWordWriter?(gioAddress, word, lanes) ?? physicalWordWriter?(gioAddress, word)
                    if written != true { dmaStatus = MemoryController.dmaStatusBusError }
                }
            }
            guard dmaStatus == 0 else { break }
            graphicsDMAWordCount &+= 1
            registerValues[0x2004] = address &+ UInt32(byteCount)
            dmaBytesRemainingInLine -= byteCount
        }
        if dmaStatus == 0 { dmaStatus = MemoryController.dmaStatusComplete }
        registerValues[0x164] = dmaStatus
        if (registerValues[0x16c] ?? 0) & 0x10 != 0 { graphicsDMAInterruptLineSetter?(true) }
    }

    func startGraphicsDMA() {
        let size = registerValues[0x2014] ?? 0
        dmaLinesRemaining = Int(size >> 16)
        dmaBytesRemainingInLine = Int(size & 0xffff)
        dmaLineRepeatsRemaining = max(1, Int((registerValues[0x201c] ?? 0) >> 16))
        dmaLineStartAddress = registerValues[0x2004] ?? 0
        runGraphicsDMA()
    }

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
                let subbankFlag: UInt32 = PhysicalAddressSpace.isDoubleSided(bankMegabytes: Int(bankSize >> 20)) ? 0x4000 : 0
                descriptor = 0x2000 | subbankFlag | ((sizeUnits & 0x1f) << 8) | ((bankBase >> 22) & 0xff)
            }
            descriptors |= descriptor << (slot == 0 ? 16 : 0)
        }
        return descriptors
    }

    /// Latches a failed access. Error status bits as the IP20 PROM decodes
    /// them: CPU 0x400 = address error (nothing at that address); GIO
    /// 0x400 = bus timeout. Bits 7:0 flag the byte lanes involved.
    public func recordBusFault(_ fault: PhysicalBusFault) {
        // A failed DMA access is reported in the DMA status, not here.
        guard !isRunningGraphicsDMA else { return }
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
        case 0x204c: value = dmaStatus   // never seen running: a transfer finishes within the write that starts it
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
        case 0x1c, 0x1004, 0x204c: break
        case 0x164:
            registerValues[registerOffset] = UInt32(truncatingIfNeeded: value)
            if value == 0 { graphicsDMAInterruptLineSetter?(false) }
        case 0x202c, 0x2074:
            registerValues[registerOffset == 0x2074 ? 0x2004 : 0x202c] = UInt32(truncatingIfNeeded: value)
            startGraphicsDMA()
        case 0x200c: registerValues[0x2004] = UInt32(truncatingIfNeeded: value)
        case 0x2024: registerValues[0x202c] = UInt32(truncatingIfNeeded: value)
        case 0x2044:
            registerValues[registerOffset] = UInt32(truncatingIfNeeded: value)
            if value & 1 != 0 { runGraphicsDMA() }
        default: registerValues[registerOffset] = UInt32(truncatingIfNeeded: value)
        }
        if registerOffset == 0xc4 || registerOffset == 0xcc { memoryBankConfigurationHandler?(memoryBankDescriptors) }
        return true
    }
}

// MARK: Saved states

extension MemoryController {
    func transferState(_ state: MachineState) {
        state("registerValues", &registerValues)
        state("cpuErrorAddress", &cpuErrorAddress)
        state("cpuErrorStatus", &cpuErrorStatus)
        state("gioErrorAddress", &gioErrorAddress)
        state("gioErrorStatus", &gioErrorStatus)
        state("currentInstructionCount", &currentInstructionCount)
        state("dmaStatus", &dmaStatus)
        state("isRunningGraphicsDMA", &isRunningGraphicsDMA)
        state("dmaLinesRemaining", &dmaLinesRemaining)
        state("dmaBytesRemainingInLine", &dmaBytesRemainingInLine)
        state("dmaLineRepeatsRemaining", &dmaLineRepeatsRemaining)
        state("dmaLineStartAddress", &dmaLineStartAddress)
        state("graphicsDMAWordCount", &graphicsDMAWordCount)
    }
}
