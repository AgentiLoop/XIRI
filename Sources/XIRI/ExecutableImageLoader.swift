// ExecutableImageLoader.swift
// Loads big-endian MIPS programs into guest memory: ELF32 (System V ABI,
// MIPS supplement) and ECOFF (the MIPS COFF format older IRIX releases use).

import Foundation

public struct LoadedExecutableImage {
    public let entryPointAddress: UInt32
    public let lowestPhysicalAddress: UInt32
    public let highestPhysicalAddress: UInt32
}

public enum ExecutableImageLoaderError: Error, CustomStringConvertible {
    case unrecognizedFormat
    case truncatedFile
    public var description: String {
        switch self {
        case .unrecognizedFormat: return "not a big-endian MIPS ELF32 or ECOFF executable"
        case .truncatedFile: return "executable file is truncated"
        }
    }
}

public enum ExecutableImageLoader {
    static func bigEndianWord(_ bytes: [UInt8], _ offset: Int) throws -> UInt32 {
        guard offset + 4 <= bytes.count else { throw ExecutableImageLoaderError.truncatedFile }
        return UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    static func bigEndianHalfword(_ bytes: [UInt8], _ offset: Int) throws -> UInt16 {
        guard offset + 2 <= bytes.count else { throw ExecutableImageLoaderError.truncatedFile }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    /// Kernel virtual addresses in kseg0/kseg1 load at their physical alias.
    static func physicalAddress(forLoadAddress address: UInt32) -> UInt32 { address & 0x1fff_ffff }

    public static func loadExecutable(_ fileBytes: [UInt8], into physicalAddressSpace: PhysicalAddressSpace) throws -> LoadedExecutableImage {
        if fileBytes.count >= 4 && fileBytes[0] == 0x7f && fileBytes[1] == 0x45 && fileBytes[2] == 0x4c && fileBytes[3] == 0x46 {
            return try loadExecutableAndLinkableFormat(fileBytes, into: physicalAddressSpace)
        }
        if fileBytes.count >= 2, try bigEndianHalfword(fileBytes, 0) == 0x0160 || bigEndianHalfword(fileBytes, 0) == 0x0162 {
            return try loadExtendedCommonObjectFileFormat(fileBytes, into: physicalAddressSpace)
        }
        throw ExecutableImageLoaderError.unrecognizedFormat
    }

    static func loadExecutableAndLinkableFormat(_ fileBytes: [UInt8], into physicalAddressSpace: PhysicalAddressSpace) throws -> LoadedExecutableImage {
        let elfClass32 = fileBytes[4] == 1
        let bigEndianData = fileBytes[5] == 2
        guard elfClass32 && bigEndianData, try bigEndianHalfword(fileBytes, 18) == 8 else {
            throw ExecutableImageLoaderError.unrecognizedFormat
        }
        let entryPoint = try bigEndianWord(fileBytes, 24)
        let programHeaderOffset = Int(try bigEndianWord(fileBytes, 28))
        let programHeaderEntrySize = Int(try bigEndianHalfword(fileBytes, 42))
        let programHeaderCount = Int(try bigEndianHalfword(fileBytes, 44))
        var lowestAddress = UInt32.max
        var highestAddress: UInt32 = 0
        for headerIndex in 0..<programHeaderCount {
            let header = programHeaderOffset + headerIndex * programHeaderEntrySize
            let segmentType = try bigEndianWord(fileBytes, header)
            guard segmentType == 1 else { continue } // PT_LOAD
            let fileOffset = Int(try bigEndianWord(fileBytes, header + 4))
            let segmentPhysicalAddress = physicalAddress(forLoadAddress: try bigEndianWord(fileBytes, header + 12))
            let fileSize = Int(try bigEndianWord(fileBytes, header + 16))
            let memorySize = UInt32(try bigEndianWord(fileBytes, header + 20))
            guard fileOffset + fileSize <= fileBytes.count else { throw ExecutableImageLoaderError.truncatedFile }
            physicalAddressSpace.copyIntoPhysicalMemory(Array(fileBytes[fileOffset..<(fileOffset + fileSize)]), physicalAddress: segmentPhysicalAddress)
            if memorySize > UInt32(fileSize) {
                physicalAddressSpace.copyIntoPhysicalMemory([UInt8](repeating: 0, count: Int(memorySize) - fileSize), physicalAddress: segmentPhysicalAddress + UInt32(fileSize))
            }
            lowestAddress = min(lowestAddress, segmentPhysicalAddress)
            highestAddress = max(highestAddress, segmentPhysicalAddress + memorySize)
        }
        return LoadedExecutableImage(entryPointAddress: entryPoint, lowestPhysicalAddress: lowestAddress, highestPhysicalAddress: highestAddress)
    }

    /// ECOFF: 20-byte file header, 56-byte a.out header, then 40-byte section headers.
    static func loadExtendedCommonObjectFileFormat(_ fileBytes: [UInt8], into physicalAddressSpace: PhysicalAddressSpace) throws -> LoadedExecutableImage {
        let sectionCount = Int(try bigEndianHalfword(fileBytes, 2))
        let optionalHeaderSize = Int(try bigEndianHalfword(fileBytes, 16))
        let entryPoint = try bigEndianWord(fileBytes, 20 + 16)
        var lowestAddress = UInt32.max
        var highestAddress: UInt32 = 0
        let sectionHeadersStart = 20 + optionalHeaderSize
        for sectionIndex in 0..<sectionCount {
            let header = sectionHeadersStart + sectionIndex * 40
            let sectionAddress = physicalAddress(forLoadAddress: try bigEndianWord(fileBytes, header + 12))
            let sectionSize = Int(try bigEndianWord(fileBytes, header + 16))
            let sectionFileOffset = Int(try bigEndianWord(fileBytes, header + 20))
            let sectionFlags = try bigEndianWord(fileBytes, header + 36)
            let isUninitializedData = (sectionFlags & 0x80) != 0 || (sectionFlags & 0x400) != 0 // STYP_BSS / STYP_SBSS
            let isLoadable = (sectionFlags & (0x20 | 0x40 | 0x100 | 0x200 | 0x80 | 0x400 | 0x8000 | 0x10000 | 0x20000)) != 0
            guard isLoadable, sectionSize > 0, sectionAddress != 0 else { continue }
            if isUninitializedData {
                physicalAddressSpace.copyIntoPhysicalMemory([UInt8](repeating: 0, count: sectionSize), physicalAddress: sectionAddress)
            } else {
                guard sectionFileOffset + sectionSize <= fileBytes.count else { throw ExecutableImageLoaderError.truncatedFile }
                physicalAddressSpace.copyIntoPhysicalMemory(Array(fileBytes[sectionFileOffset..<(sectionFileOffset + sectionSize)]), physicalAddress: sectionAddress)
            }
            lowestAddress = min(lowestAddress, sectionAddress)
            highestAddress = max(highestAddress, sectionAddress + UInt32(sectionSize))
        }
        return LoadedExecutableImage(entryPointAddress: entryPoint, lowestPhysicalAddress: lowestAddress, highestPhysicalAddress: highestAddress)
    }
}
