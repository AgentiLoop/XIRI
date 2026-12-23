// PhysicalAddressSpace.swift
// The physical address map seen by the processor of an SGI Indigo (IP20).
//
// Map (physical addresses), as documented by SGI and the NetBSD/sgimips port:
//   0x00000000-0x0007ffff  alias of the first 512 KB of main memory (exception vectors)
//   0x08000000-...         main memory (bank 0 starts here on IP20/IP22)
//   0x1f000000-0x1f9fffff  GIO bus slots (graphics, expansion 0/1)
//   0x1fa00000-0x1fa1ffff  MC memory controller
//   0x1fb80000-0x1fbfffff  HPC1.5 peripheral controller and its PBUS devices
//   0x1fc00000-0x1fdfffff  boot PROM
// Loads that nothing answers raise a bus error, as the MC does on real
// hardware; operating systems rely on that to probe for optional boards.

import Foundation

/// A device that answers loads and stores inside one physical window.
/// `offset` is relative to the window start; `byteCount` is 1, 2, 4 or 8.
/// Values are right-aligned (a byte read returns the byte in bits 7:0).
/// Returning nil from a read, or false from a write, raises a bus error.
public protocol MemoryMappedDevice: AnyObject {
    func readRegister(offset: UInt32, byteCount: Int) -> UInt64?
    func writeRegister(offset: UInt32, byteCount: Int, value: UInt64) -> Bool
}

public struct PhysicalBusFault: Error {
    public let physicalAddress: UInt32
    public let wasWrite: Bool
}

public final class PhysicalAddressSpace {
    public static let mainMemoryPhysicalBase: UInt32 = 0x0800_0000
    public static let lowMemoryAliasSize: UInt32 = 0x0008_0000
    public static let bootPROMPhysicalBase: UInt32 = 0x1fc0_0000
    public static let bootPROMWindowSize: UInt32 = 0x0020_0000

    public static let memoryBankDecodeWindowSize: UInt32 = 0x1000_0000
    public let mainMemorySizeInBytes: UInt32
    /// Backing megabyte for each megabyte of the 256 MB memory window, -1 for
    /// no bank, or `decodedWithoutMemory` for a bank's empty second subbank.
    /// The MC answers the latter without a bus error: loads read zero.
    static let decodedWithoutMemory: Int32 = -2
    var bankDecodeTable = [Int32](repeating: -1, count: 256)
    public let mainMemoryBytes: UnsafeMutablePointer<UInt8>
    public private(set) var bootPROMBytes: UnsafeMutablePointer<UInt8>
    public private(set) var bootPROMSizeInBytes: UInt32

    private struct DeviceWindow {
        let physicalStart: UInt32
        let length: UInt32
        let device: MemoryMappedDevice
        let name: String
    }
    private var deviceWindows: [DeviceWindow] = []

    /// Called whenever an access faults, so the memory controller can latch
    /// the failing address into its CPU error registers.
    public var busFaultObserver: ((PhysicalBusFault) -> Void)?
    /// Main memory or the PROM has moved.
    var memoryLayoutChangedHandler: (() -> Void)?
    /// Records unclaimed accesses for bring-up diagnostics.
    public var logsUnclaimedAccesses = false

    public init(mainMemorySizeInBytes: UInt32) {
        precondition(mainMemorySizeInBytes % (4 << 20) == 0, "main memory must be a multiple of 4 MB")
        self.mainMemorySizeInBytes = mainMemorySizeInBytes
        mainMemoryBytes = UnsafeMutablePointer<UInt8>.allocate(capacity: Int(mainMemorySizeInBytes))
        mainMemoryBytes.initialize(repeating: 0, count: Int(mainMemorySizeInBytes))
        for megabyteIndex in 0..<Int(mainMemorySizeInBytes >> 20) where megabyteIndex < 256 {
            bankDecodeTable[megabyteIndex] = Int32(megabyteIndex) // contiguous until the MC is programmed
        }
        bootPROMSizeInBytes = 0x1000
        bootPROMBytes = UnsafeMutablePointer<UInt8>.allocate(capacity: Int(bootPROMSizeInBytes))
        bootPROMBytes.initialize(repeating: 0, count: Int(bootPROMSizeInBytes))
    }

    deinit {
        mainMemoryBytes.deallocate()
        bootPROMBytes.deallocate()
    }

    public func installBootPROMImage(_ image: [UInt8]) {
        defer { memoryLayoutChangedHandler?() }
        bootPROMBytes.deallocate()
        bootPROMSizeInBytes = UInt32(max(image.count, 4))
        bootPROMBytes = UnsafeMutablePointer<UInt8>.allocate(capacity: Int(bootPROMSizeInBytes))
        bootPROMBytes.initialize(repeating: 0, count: Int(bootPROMSizeInBytes))
        image.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress { bootPROMBytes.update(from: base, count: image.count) }
        }
    }

    public func attachDevice(_ device: MemoryMappedDevice, physicalStart: UInt32, length: UInt32, name: String) {
        deviceWindows.append(DeviceWindow(physicalStart: physicalStart, length: length, device: device, name: name))
        // Smaller windows first so registers nested inside a larger window win.
        deviceWindows.sort { $0.length < $1.length }
    }

    // MARK: Main memory helpers

    /// Returns the offset into main memory for a physical address, or nil.
    @inline(__always)
    public func mainMemoryOffset(forPhysicalAddress physicalAddress: UInt32) -> UInt32? {
        let offsetFromBase = physicalAddress &- PhysicalAddressSpace.mainMemoryPhysicalBase
        if offsetFromBase < PhysicalAddressSpace.memoryBankDecodeWindowSize {
            let backingMegabyte = bankDecodeTable[Int(offsetFromBase >> 20)]
            if backingMegabyte >= 0 { return UInt32(backingMegabyte) << 20 | (offsetFromBase & 0xf_ffff) }
            return nil
        }
        // The first 512 KB of physical space mirrors the start of bank 0 (exception vectors).
        if physicalAddress < PhysicalAddressSpace.lowMemoryAliasSize { return physicalAddress }
        return nil
    }

    // MARK: Memory banks

    /// The SIMMs are modelled as four equal banks, bank n occupying backing
    /// bytes n*bankSize ..< (n+1)*bankSize.
    public static let memoryBankCount = 4
    /// The boot PROM takes a bank of 4, 16 or 64 MB with one side, and finds
    /// one of 8 or 32 MB broken unless it has two, each a subbank of half the
    /// size. A bank of 128 MB is taken to be like those.
    static func isDoubleSided(bankMegabytes: Int) -> Bool { [8, 32, 128].contains(bankMegabytes) }

    public var installedBankSizeInBytes: UInt32 { mainMemorySizeInBytes / UInt32(PhysicalAddressSpace.memoryBankCount) }

    /// Rebuilds the 1 MB-granular decode of the 256 MB memory window from the
    /// MC's bank descriptors. Each descriptor (16 bits) holds a valid flag
    /// (0x2000), a two-subbank flag (0x4000), a declared size field (bits
    /// 12:8, in 4 MB units minus one)
    /// and a base address in 4 MB units (bits 7:0, address >> 22). Inside the
    /// declared size the address wraps onto the installed SIMMs, because the
    /// upper address lines of smaller SIMMs are not connected; the boot PROM
    /// sizes memory by detecting that wrap. Unmapped addresses bus-error.
    public func configureMemoryBanks(descriptors: [UInt16]) {
        defer { memoryLayoutChangedHandler?() }
        for megabyteIndex in 0..<bankDecodeTable.count { bankDecodeTable[megabyteIndex] = -1 }
        let installedMegabytesPerBank = Int(installedBankSizeInBytes >> 20)
        for (bankIndex, descriptor) in descriptors.enumerated().reversed() where bankIndex < PhysicalAddressSpace.memoryBankCount {
            guard (descriptor & 0x2000) != 0, installedMegabytesPerBank > 0 else { continue }
            let declaredMegabytes = (Int((descriptor >> 8) & 0x1f) + 1) * 4
            let bankBase = UInt32(descriptor & 0xff) << 22
            let firstWindowMegabyte = Int((bankBase &- PhysicalAddressSpace.mainMemoryPhysicalBase) >> 20)
            // 0x4000 declares the bank as two subbanks (double-sided SIMMs), the
            // second starting halfway through the declared size. With
            // single-sided SIMMs that second half has no memory.
            let declaresTwoSubbanks = (descriptor & 0x4000) != 0
            let populatedMegabytes = declaresTwoSubbanks ? declaredMegabytes / 2 : declaredMegabytes
            let hasTwoSides = PhysicalAddressSpace.isDoubleSided(bankMegabytes: installedMegabytesPerBank)
            let megabytesPerSide = hasTwoSides ? installedMegabytesPerBank / 2 : installedMegabytesPerBank
            for declaredMegabyte in populatedMegabytes..<declaredMegabytes {
                let windowMegabyte = firstWindowMegabyte + declaredMegabyte
                guard windowMegabyte >= 0 && windowMegabyte < bankDecodeTable.count else { continue }
                bankDecodeTable[windowMegabyte] = !hasTwoSides ? PhysicalAddressSpace.decodedWithoutMemory
                    : Int32(bankIndex * installedMegabytesPerBank + megabytesPerSide + (declaredMegabyte - populatedMegabytes) % megabytesPerSide)
            }
            for declaredMegabyte in 0..<populatedMegabytes {
                let windowMegabyte = firstWindowMegabyte + declaredMegabyte
                guard windowMegabyte >= 0 && windowMegabyte < bankDecodeTable.count else { continue }
                bankDecodeTable[windowMegabyte] = Int32(bankIndex * installedMegabytesPerBank + declaredMegabyte % megabytesPerSide)
            }
        }
    }

    // MARK: Loads

    @inline(__always)
    public func readWord(_ physicalAddress: UInt32) throws(PhysicalBusFault) -> UInt32 {
        if let memoryOffset = mainMemoryOffset(forPhysicalAddress: physicalAddress) {
            return UInt32(bigEndian: UnsafeRawPointer(mainMemoryBytes + Int(memoryOffset)).loadUnaligned(as: UInt32.self))
        }
        // Boot PROM fast path: instruction fetches run from here until the OS loads.
        let promOffset = physicalAddress &- PhysicalAddressSpace.bootPROMPhysicalBase
        if promOffset < bootPROMSizeInBytes &- 3 {
            return UInt32(bigEndian: UnsafeRawPointer(bootPROMBytes + Int(promOffset)).loadUnaligned(as: UInt32.self))
        }
        return UInt32(truncatingIfNeeded: try readSlowPath(physicalAddress, byteCount: 4))
    }

    @inline(__always)
    public func readHalfword(_ physicalAddress: UInt32) throws(PhysicalBusFault) -> UInt16 {
        if let memoryOffset = mainMemoryOffset(forPhysicalAddress: physicalAddress) {
            return UInt16(bigEndian: UnsafeRawPointer(mainMemoryBytes + Int(memoryOffset)).loadUnaligned(as: UInt16.self))
        }
        return UInt16(truncatingIfNeeded: try readSlowPath(physicalAddress, byteCount: 2))
    }

    @inline(__always)
    public func readByte(_ physicalAddress: UInt32) throws(PhysicalBusFault) -> UInt8 {
        if let memoryOffset = mainMemoryOffset(forPhysicalAddress: physicalAddress) {
            return mainMemoryBytes[Int(memoryOffset)]
        }
        return UInt8(truncatingIfNeeded: try readSlowPath(physicalAddress, byteCount: 1))
    }

    @inline(__always)
    public func readDoubleword(_ physicalAddress: UInt32) throws(PhysicalBusFault) -> UInt64 {
        if let memoryOffset = mainMemoryOffset(forPhysicalAddress: physicalAddress) {
            return UInt64(bigEndian: UnsafeRawPointer(mainMemoryBytes + Int(memoryOffset)).loadUnaligned(as: UInt64.self))
        }
        let upperWord = try readSlowPath(physicalAddress, byteCount: 4)
        let lowerWord = try readSlowPath(physicalAddress &+ 4, byteCount: 4)
        return (upperWord << 32) | (lowerWord & 0xffff_ffff)
    }

    // MARK: Stores

    @inline(__always)
    public func writeWord(_ physicalAddress: UInt32, _ value: UInt32) throws(PhysicalBusFault) {
        if let memoryOffset = mainMemoryOffset(forPhysicalAddress: physicalAddress) {
            UnsafeMutableRawPointer(mainMemoryBytes + Int(memoryOffset)).storeBytes(of: value.bigEndian, as: UInt32.self)
            return
        }
        try writeSlowPath(physicalAddress, byteCount: 4, value: UInt64(value))
    }

    @inline(__always)
    public func writeHalfword(_ physicalAddress: UInt32, _ value: UInt16) throws(PhysicalBusFault) {
        if let memoryOffset = mainMemoryOffset(forPhysicalAddress: physicalAddress) {
            UnsafeMutableRawPointer(mainMemoryBytes + Int(memoryOffset)).storeBytes(of: value.bigEndian, as: UInt16.self)
            return
        }
        try writeSlowPath(physicalAddress, byteCount: 2, value: UInt64(value))
    }

    @inline(__always)
    public func writeByte(_ physicalAddress: UInt32, _ value: UInt8) throws(PhysicalBusFault) {
        if let memoryOffset = mainMemoryOffset(forPhysicalAddress: physicalAddress) {
            mainMemoryBytes[Int(memoryOffset)] = value
            return
        }
        try writeSlowPath(physicalAddress, byteCount: 1, value: UInt64(value))
    }

    @inline(__always)
    public func writeDoubleword(_ physicalAddress: UInt32, _ value: UInt64) throws(PhysicalBusFault) {
        if let memoryOffset = mainMemoryOffset(forPhysicalAddress: physicalAddress) {
            UnsafeMutableRawPointer(mainMemoryBytes + Int(memoryOffset)).storeBytes(of: value.bigEndian, as: UInt64.self)
            return
        }
        try writeSlowPath(physicalAddress, byteCount: 4, value: value >> 32)
        try writeSlowPath(physicalAddress &+ 4, byteCount: 4, value: value & 0xffff_ffff)
    }

    // MARK: Devices and PROM

    func isDecodedWithoutMemory(_ physicalAddress: UInt32) -> Bool {
        let offsetFromBase = physicalAddress &- PhysicalAddressSpace.mainMemoryPhysicalBase
        return offsetFromBase < PhysicalAddressSpace.memoryBankDecodeWindowSize
            && bankDecodeTable[Int(offsetFromBase >> 20)] == PhysicalAddressSpace.decodedWithoutMemory
    }

    private func readSlowPath(_ physicalAddress: UInt32, byteCount: Int) throws(PhysicalBusFault) -> UInt64 {
        if isDecodedWithoutMemory(physicalAddress) { return 0 }
        let promOffset = physicalAddress &- PhysicalAddressSpace.bootPROMPhysicalBase
        if promOffset < PhysicalAddressSpace.bootPROMWindowSize {
            var assembledValue: UInt64 = 0
            for byteIndex in 0..<UInt32(byteCount) {
                let wrappedOffset = (promOffset + byteIndex) % bootPROMSizeInBytes
                assembledValue = (assembledValue << 8) | UInt64(bootPROMBytes[Int(wrappedOffset)])
            }
            return assembledValue
        }
        for window in deviceWindows {
            let offsetInWindow = physicalAddress &- window.physicalStart
            if offsetInWindow < window.length {
                if let value = window.device.readRegister(offset: offsetInWindow, byteCount: byteCount) {
                    return value
                }
                break
            }
        }
        if logsUnclaimedAccesses {
            FileHandle.standardError.write("xiri: bus error reading \(byteCount) bytes at physical 0x\(String(physicalAddress, radix: 16))\n".data(using: .utf8)!)
        }
        let fault = PhysicalBusFault(physicalAddress: physicalAddress, wasWrite: false)
        busFaultObserver?(fault)
        throw fault
    }

    private func writeSlowPath(_ physicalAddress: UInt32, byteCount: Int, value: UInt64) throws(PhysicalBusFault) {
        if isDecodedWithoutMemory(physicalAddress) { return }
        let promOffset = physicalAddress &- PhysicalAddressSpace.bootPROMPhysicalBase
        if promOffset < PhysicalAddressSpace.bootPROMWindowSize {
            return // The PROM ignores writes.
        }
        for window in deviceWindows {
            let offsetInWindow = physicalAddress &- window.physicalStart
            if offsetInWindow < window.length {
                if window.device.writeRegister(offset: offsetInWindow, byteCount: byteCount, value: value) {
                    return
                }
                break
            }
        }
        if logsUnclaimedAccesses {
            FileHandle.standardError.write("xiri: bus error writing \(byteCount) bytes 0x\(String(value, radix: 16)) at physical 0x\(String(physicalAddress, radix: 16))\n".data(using: .utf8)!)
        }
        // Stores to nothing are posted writes on the MC: the CPU does not take a
        // synchronous bus error, the controller only latches the address.
        busFaultObserver?(PhysicalBusFault(physicalAddress: physicalAddress, wasWrite: true))
    }

    // MARK: Host-side bulk access (loaders, DMA, firmware)

    public func copyIntoPhysicalMemory(_ bytes: [UInt8], physicalAddress: UInt32) {
        for (index, byte) in bytes.enumerated() {
            try? writeByte(physicalAddress &+ UInt32(index), byte)
        }
    }

    public func copyFromPhysicalMemory(physicalAddress: UInt32, byteCount: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        for index in 0..<byteCount {
            bytes[index] = (try? readByte(physicalAddress &+ UInt32(index))) ?? 0
        }
        return bytes
    }
}

// MARK: Saved states

extension PhysicalAddressSpace {
    func transferState(_ state: MachineState) {
        state.memory("mainMemoryBytes", mainMemoryBytes, count: Int(mainMemorySizeInBytes))
        state("bankDecodeTable", &bankDecodeTable)
    }
}
