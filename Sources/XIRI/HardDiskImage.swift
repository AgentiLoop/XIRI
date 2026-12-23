// HardDiskImage.swift — makes empty hard disks that IRIX can be installed on.
// IRIX wants a volume header in the first block, which SGI's fx writes: the
// boot file, the geometry and the partitions, all big-endian, their sum zero
// (IRIX 5.3's sys/dvh.h). The division is that of a disk fx has labelled:
// 0 the file system, 1 swap space, 8 the volume header, 10 everything.

import Foundation

public enum HardDiskImage {
    static let blockSize = 512, headCount = 16, blocksPerTrack = 63
    static var blocksPerCylinder: Int { headCount * blocksPerTrack }
    private static let headerCylinders = 4, swapCylinders = 81

    /// The first block of a disk with this many blocks.
    static func volumeHeader(blockCount: Int) -> [UInt8] {
        var block = [UInt8](repeating: 0, count: blockSize)
        func store(_ value: Int, at offset: Int, byteCount: Int = 4) {
            for index in 0..<byteCount { block[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * (byteCount - 1 - index))) }
        }
        let cylinderCount = blockCount / blocksPerCylinder
        store(0x0be5_a941, at: 0)
        store(0, at: 4, byteCount: 2)       // The root partition,
        store(1, at: 6, byteCount: 2)       // and that for swapping.
        block.replaceSubrange(8..<13, with: Array("/unix".utf8))
        store(cylinderCount, at: 0x1c, byteCount: 2)
        store(headCount, at: 0x20, byteCount: 2)
        store(blocksPerTrack, at: 0x26, byteCount: 2)
        store(blockSize, at: 0x28, byteCount: 2)
        store(1, at: 0x2a, byteCount: 2)    // Interleave.
        store(0x34, at: 0x2c)               // Retries and tagged queueing, as fx leaves them.
        store(8, at: 0x34)
        let header = headerCylinders * blocksPerCylinder, swap = swapCylinders * blocksPerCylinder
        let end = cylinderCount * blocksPerCylinder
        for (number, count, first, type) in [(0, end - swap - header, header, 7), (1, swap, end - swap, 3), (8, header, 0, 0), (10, end, 0, 6)] {
            store(count, at: 0x138 + 12 * number)
            store(first, at: 0x138 + 12 * number + 4)
            store(type, at: 0x138 + 12 * number + 8)
        }
        var sum: UInt32 = 0
        for index in stride(from: 0, to: blockSize, by: 4) { sum &+= block[index..<index + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        store(Int(0 &- sum), at: 0x1f8)
        return block
    }

    /// A file that takes no room yet. Fails if there is one already.
    public static func create(path: String, megabytes: Int) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        let size = megabytes << 20, header = volumeHeader(blockCount: size / blockSize)
        guard write(descriptor, header, header.count) == header.count, ftruncate(descriptor, off_t(size)) == 0 else {
            let problem = errno
            unlink(path)
            throw POSIXError(.init(rawValue: problem) ?? .EIO)
        }
    }

    /// Whether a file starts like a disk IRIX or the PROM knows.
    public static func hasVolumeHeader(path: String) -> Bool {
        guard let file = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? file.close() }
        return (try? file.read(upToCount: 4)) == Data([0x0b, 0xe5, 0xa9, 0x41])
    }
}
