// NetworkBootSource.swift
// The files a network boot server offers, read-only: a folder of the Mac, or
// the EFS file system inside an SGI disk or CD image, which macOS cannot mount.
// Paths are the guest's: "/" is the folder or the root of the image.

import Foundation

public struct NetworkBootEntry: Equatable {
    public var isDirectory: Bool
    public var size: Int
    public var permissions: UInt16
    public var modificationTime: Int
    public var identifier: Int
}

/// Any thread may read.
public protocol NetworkBootFile: AnyObject {
    var size: Int { get }
    /// Fewer bytes than asked for only at the end of the file.
    func read(at offset: Int, count: Int) -> [UInt8]
}

public protocol NetworkBootSource: AnyObject {
    func entry(at path: String) -> NetworkBootEntry?
    /// Without "." and "..", sorted.
    func names(in path: String) -> [String]?
    func open(_ path: String) -> NetworkBootFile?
}

/// A folder, or an image with an EFS file system; nil for anything else.
public func openNetworkBootSource(path: String) -> NetworkBootSource? {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
    return isDirectory.boolValue ? FolderBootSource(path: path) : ExtentFileSystemBootSource(path: path)
}

/// The names of a path, without empty ones, "." and "..", which cannot lead
/// above the root.
func networkBootPathComponents(_ path: String) -> [String] {
    var components = [String]()
    for part in path.split(separator: "/") {
        if part == ".." { _ = components.popLast() } else if part != "." { components.append(String(part)) }
    }
    return components
}

private final class HostFile: NetworkBootFile {
    let descriptor: Int32, size: Int
    init?(path: String) {
        descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { close(descriptor); return nil }
        size = Int(status.st_size)
    }
    deinit { close(descriptor) }

    func read(at offset: Int, count: Int) -> [UInt8] {
        let count = min(count, size - offset)
        guard offset >= 0, count > 0 else { return [] }
        return [UInt8](unsafeUninitializedCapacity: count) { buffer, filled in
            while filled < count {
                let step = pread(descriptor, buffer.baseAddress! + filled, count - filled, off_t(offset + filled))
                if step <= 0 { break }
                filled += step
            }
        }
    }
}

final class FolderBootSource: NetworkBootSource {
    private let root: String

    init?(path: String) {
        guard let root = Self.realPath(path) else { return nil }
        self.root = root
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Links are followed, but not out of the folder.
    private func hostPath(_ path: String) -> String? {
        guard !path.utf8.contains(0),
              let resolved = Self.realPath(([root] + networkBootPathComponents(path)).joined(separator: "/")) else { return nil }
        return resolved == root || resolved.hasPrefix(root == "/" ? "/" : root + "/") ? resolved : nil
    }

    func entry(at path: String) -> NetworkBootEntry? {
        var status = stat()
        guard let path = hostPath(path), stat(path, &status) == 0 else { return nil }
        let kind = status.st_mode & S_IFMT
        guard kind == S_IFDIR || kind == S_IFREG else { return nil }
        return NetworkBootEntry(isDirectory: kind == S_IFDIR, size: Int(status.st_size), permissions: status.st_mode & 0o777,
                                modificationTime: status.st_mtimespec.tv_sec, identifier: Int(status.st_ino & 0x7fff_ffff))
    }

    func names(in path: String) -> [String]? {
        hostPath(path).flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0).sorted() }
    }

    func open(_ path: String) -> NetworkBootFile? { hostPath(path).flatMap { HostFile(path: $0) } }
}

/// SGI's Extent File System, as much as reading takes. Blocks have 512 bytes.
/// The super block is block 1 of the partition; inodes of 128 bytes lie at the
/// start of each cylinder group; an inode has up to twelve extents, or those
/// lead to blocks full of extents. Layout from <sys/fs/efs_*.h> of IRIX.
final class ExtentFileSystemBootSource: NetworkBootSource {
    private struct Extent { let block: Int, length: Int, fileBlock: Int }
    private struct Inode { let mode: UInt16, size: Int, modificationTime: Int, extents: [Extent], inlineBytes: [UInt8], bytes: [UInt8] }

    private final class File: NetworkBootFile {
        let source: ExtentFileSystemBootSource, extents: [Extent], size: Int
        init(source: ExtentFileSystemBootSource, extents: [Extent], size: Int) { (self.source, self.extents, self.size) = (source, extents, size) }

        func read(at offset: Int, count: Int) -> [UInt8] {
            let end = min(size, offset + count)
            guard offset >= 0, offset < end else { return [] }
            // What no extent covers is zero.
            var result = [UInt8](repeating: 0, count: end - offset)
            for extent in extents {
                let start = max(offset, extent.fileBlock * 512), stop = min(end, (extent.fileBlock + extent.length) * 512)
                guard start < stop else { continue }
                let bytes = source.image.read(at: (source.firstBlock + extent.block) * 512 + start - extent.fileBlock * 512, count: stop - start)
                result.replaceSubrange(start - offset..<start - offset + bytes.count, with: bytes)
            }
            return result
        }
    }

    private let image: HostFile
    private var firstBlock = 0
    /// Tells one state of the file system from another; false after a crash.
    private(set) var superBlock = [UInt8](), wasUnmounted = true
    private var firstGroup = 0, blocksInGroup = 0, inodeBlocksInGroup = 0, groupCount = 0

    init?(path: String) {
        guard let image = HostFile(path: path) else { return nil }
        self.image = image
        let header = image.read(at: 0, count: 512)
        guard header.count == 512 else { return nil }
        // Partitions of the volume header, a CD's file system first; or a
        // file system without one.
        var places = [0]
        if Self.number(header, 0, 4) == 0x0be5_a941 {
            places = [7, 0] + (1..<16).filter { $0 != 7 }
            places = places.filter { Self.number(header, 312 + 12 * $0, 4) > 0 }.map { Self.number(header, 316 + 12 * $0, 4) }
        }
        for place in places {
            let block = image.read(at: (place + 1) * 512, count: 512)
            guard block.count == 512, [0x0007_2959, 0x0007_295a].contains(Self.number(block, 28, 4)) else { continue }
            (firstBlock, firstGroup, blocksInGroup) = (place, Self.number(block, 4, 4), Self.number(block, 8, 4))
            (inodeBlocksInGroup, groupCount) = (Self.number(block, 12, 2), Self.number(block, 18, 2))
            guard inodeBlocksInGroup > 0, blocksInGroup >= inodeBlocksInGroup, groupCount > 0,
                  let root = inode(2), root.mode >> 12 == 4 else { continue }
            (superBlock, wasUnmounted) = (block, Self.number(block, 20, 2) == 0)
            return
        }
        return nil
    }

    private static func number(_ bytes: [UInt8], _ offset: Int, _ count: Int) -> Int {
        bytes[offset..<offset + count].reduce(0) { $0 << 8 | Int($1) }
    }

    private static func extents(_ bytes: [UInt8]) -> [Extent] {
        stride(from: 0, to: bytes.count - 7, by: 8).map {
            Extent(block: number(bytes, $0 + 1, 3), length: Int(bytes[$0 + 4]), fileBlock: number(bytes, $0 + 5, 3))
        }
    }

    private func inode(_ index: Int) -> Inode? {
        let inodesInGroup = inodeBlocksInGroup * 4
        guard index >= 2, index < inodesInGroup * groupCount else { return nil }
        let block = firstBlock + firstGroup + index / inodesInGroup * blocksInGroup + index % inodesInGroup / 4
        let bytes = image.read(at: block * 512 + index % 4 * 128, count: 128)
        guard bytes.count == 128 else { return nil }
        let count = Self.number(bytes, 28, 2), direct = Self.extents(Array(bytes[32...]))
        var extents = Array(direct.prefix(count))
        if count > 12 {
            // The first extent's place in the file is the number of extents
            // that lead to more.
            let leading = direct.prefix(min(12, direct[0].fileBlock))
            extents = Array(leading.flatMap { Self.extents(image.read(at: (firstBlock + $0.block) * 512, count: $0.length * 512)) }.prefix(count))
        }
        return Inode(mode: UInt16(Self.number(bytes, 0, 2)), size: Self.number(bytes, 8, 4), modificationTime: Self.number(bytes, 16, 4),
                     extents: extents, inlineBytes: count == 0 ? Array(bytes[32...]) : [], bytes: bytes)
    }

    private func contents(_ inode: Inode) -> [UInt8] { File(source: self, extents: inode.extents, size: inode.size).read(at: 0, count: inode.size) }

    private func directory(_ inode: Inode) -> [String: Int] {
        var result = [String: Int]()
        guard inode.size < 1 << 24 else { return result }
        let bytes = contents(inode)
        for start in stride(from: 0, to: bytes.count - 511, by: 512) where bytes[start] == 0xbe && bytes[start + 1] == 0xef {
            for slot in 0..<min(Int(bytes[start + 3]), 508) {
                let place = start + Int(bytes[start + 4 + slot]) * 2
                guard place > start, place + 5 <= start + 512, place + 5 + Int(bytes[place + 4]) <= start + 512 else { continue }
                result[String(decoding: bytes[place + 5..<place + 5 + Int(bytes[place + 4])], as: UTF8.self)] = Self.number(bytes, place, 4)
            }
        }
        return result
    }

    // MARK: By inode number

    struct Attributes {
        var mode: UInt16, linkCount: Int, user: UInt32, group: UInt32, size: Int
        var accessTime: Int, modificationTime: Int, changeTime: Int
        /// As NFS sends it: eight bits each, or IRIX's fourteen and eighteen.
        var device: UInt32
    }

    func attributes(ofInode index: Int) -> Attributes? {
        guard let inode = inode(index), inode.mode != 0 else { return nil }
        let old = Self.number(inode.bytes, 32, 2), kind = inode.mode >> 12
        let device = kind != 2 && kind != 6 ? 0 : old == 0xffff ? Self.number(inode.bytes, 36, 4) : old
        return Attributes(mode: inode.mode, linkCount: Self.number(inode.bytes, 2, 2), user: UInt32(Self.number(inode.bytes, 4, 2)),
                          group: UInt32(Self.number(inode.bytes, 6, 2)), size: kind == 2 || kind == 6 ? 0 : inode.size,
                          accessTime: Self.number(inode.bytes, 12, 4), modificationTime: inode.modificationTime,
                          changeTime: Self.number(inode.bytes, 20, 4), device: UInt32(device))
    }

    /// With "." and "..".
    func directoryEntries(ofInode index: Int) -> [String: Int]? { inode(index).flatMap { $0.mode >> 12 == 4 ? directory($0) : nil } }

    func linkTarget(ofInode index: Int) -> [UInt8]? {
        guard let inode = inode(index), inode.mode >> 12 == 10, inode.size <= 4096 else { return nil }
        return inode.extents.isEmpty ? Array(inode.inlineBytes.prefix(inode.size)) : contents(inode)
    }

    func file(ofInode index: Int) -> NetworkBootFile? {
        inode(index).flatMap { $0.mode >> 12 == 8 ? File(source: self, extents: $0.extents, size: $0.size) : nil }
    }

    /// Follows links, up to a number of them.
    private func find(_ path: String) -> (index: Int, inode: Inode)? {
        var remaining = path.split(separator: "/").map(String.init), indices = [2], linkCount = 0
        while !remaining.isEmpty {
            let name = remaining.removeFirst()
            if name == "." { continue }
            if name == ".." { if indices.count > 1 { indices.removeLast() }; continue }
            guard let here = inode(indices.last!), here.mode >> 12 == 4, let index = directory(here)[name], let next = inode(index) else { return nil }
            guard next.mode >> 12 == 10 else { indices.append(index); continue }
            linkCount += 1
            guard linkCount <= 16, next.size <= 4096 else { return nil }
            let target = String(decoding: next.extents.isEmpty ? Array(next.inlineBytes.prefix(next.size)) : contents(next), as: UTF8.self)
            if target.hasPrefix("/") { indices = [2] }
            remaining = target.split(separator: "/").map(String.init) + remaining
        }
        return inode(indices.last!).map { (indices.last!, $0) }
    }

    func entry(at path: String) -> NetworkBootEntry? {
        guard let (index, inode) = find(path), [4, 8].contains(inode.mode >> 12) else { return nil }
        return NetworkBootEntry(isDirectory: inode.mode >> 12 == 4, size: inode.size, permissions: inode.mode & 0o777,
                                modificationTime: inode.modificationTime, identifier: index)
    }

    func names(in path: String) -> [String]? {
        guard let (_, inode) = find(path), inode.mode >> 12 == 4 else { return nil }
        return directory(inode).keys.filter { $0 != "." && $0 != ".." }.sorted()
    }

    func open(_ path: String) -> NetworkBootFile? {
        guard let (_, inode) = find(path), inode.mode >> 12 == 8 else { return nil }
        return File(source: self, extents: inode.extents, size: inode.size)
    }
}
