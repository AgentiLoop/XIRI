// TapeCartridge.swift — a tape in a file of the Mac, in the format of the SIMH
// simulators ("SIMH Magtape Representation and Handling", R. Supnik): each
// record between two copies of its length, 32 bits with the low byte first,
// padded to an even length; a length of 0 is a filemark, 0xffffffff the end.
// DAT's setmarks, which that format lacks, are one of its private markers.
//
// Any other file is a tape that can only be read: its bytes in records of
// 10,240, as tar writes them, and one filemark.

import CryptoKit
import Foundation

public struct TapeError: LocalizedError {
    public let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

final class TapeCartridge {
    enum Item: Equatable { case record(offset: Int, length: Int), fileMark, setMark, damaged, end, beginning }

    private static let setMark: UInt32 = 0x7358_534d, endOfMedium: UInt32 = 0xffff_ffff, gap: UInt32 = 0xffff_fffe
    static let foreignRecordLength = 10_240
    static let longestRecord = 0xff_ffff

    let path: String
    /// The write protection of the cassette: a file that is locked, or not a tape image.
    let isReadOnly: Bool
    private let isForeign: Bool
    private let descriptor: Int32
    private(set) var size: Int
    /// The place in the file, always between two items.
    private(set) var offset = 0

    /// A file that is not there becomes a new, empty tape.
    init(path: String) throws {
        self.path = path
        var descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644), isReadOnly = false
        if descriptor < 0, [EACCES, EPERM, EROFS].contains(errno) {
            descriptor = open(path, O_RDONLY | O_CLOEXEC)
            isReadOnly = true
        }
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw TapeError("\(path) is not a file")
        }
        self.descriptor = descriptor
        size = Int(status.st_size)
        isForeign = !Self.isTapeImage(descriptor, size: size)
        self.isReadOnly = isReadOnly || isForeign
        if !self.isReadOnly, flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            close(descriptor)
            throw TapeError("another tape drive has the tape \(path)")
        }
    }

    deinit { close(descriptor) }

    private static func isTapeImage(_ descriptor: Int32, size: Int) -> Bool {
        guard size > 0 else { return true }
        guard size >= 4, let first = word(descriptor, at: 0) else { return false }
        if [0, setMark, endOfMedium, gap].contains(first) { return true }
        let length = Int(first & 0x0fff_ffff)
        return [0, 8].contains(first >> 28) && length <= longestRecord && word(descriptor, at: 4 + length + length % 2) == first
    }

    // MARK: The file

    private static func word(_ descriptor: Int32, at offset: Int) -> UInt32? {
        var value: UInt32 = 0
        guard offset >= 0, pread(descriptor, &value, 4, off_t(offset)) == 4 else { return nil }
        return UInt32(littleEndian: value)
    }

    private func word(at offset: Int) -> UInt32? { offset + 4 <= size ? Self.word(descriptor, at: offset) : nil }

    /// The bytes of a record that `next` or `previous` has found.
    func bytes(at offset: Int, count: Int) -> [UInt8]? {
        let bytes = [UInt8](unsafeUninitializedCapacity: count) { buffer, filled in
            while filled < count {
                let done = pread(descriptor, buffer.baseAddress! + filled, count - filled, off_t(offset + filled))
                guard done > 0 else { break }
                filled += done
            }
        }
        return bytes.count == count ? bytes : nil
    }

    /// Everything from the present place on goes, as on a real tape.
    private func append(_ bytes: [UInt8]) -> Bool {
        guard offset == size || ftruncate(descriptor, off_t(offset)) == 0 else { return false }
        size = offset
        var written = 0
        while written < bytes.count {
            let done = bytes.withUnsafeBytes { pwrite(descriptor, $0.baseAddress! + written, bytes.count - written, off_t(offset + written)) }
            guard done > 0 else { _ = ftruncate(descriptor, off_t(offset)); return false }
            written += done
        }
        offset += bytes.count
        size = offset
        return true
    }

    // MARK: Moving

    func rewind() { offset = 0 }

    /// Tells by its beginning and what comes before a place whether a tape is
    /// still the one it was. What was written after that place does not matter.
    func fingerprint(at offset: Int) -> [UInt8] {
        let end = min(offset, size), length = min(end, 4096)
        return Array(SHA256.hash(data: (bytes(at: 0, count: length) ?? []) + (bytes(at: end - length, count: length) ?? [])))
    }

    /// To the place a saved machine had the tape at; false if it is another tape now.
    func move(to offset: Int, fingerprint: [UInt8], smallestSize: Int) -> Bool {
        guard offset >= 0, size >= smallestSize, self.fingerprint(at: offset) == fingerprint else { return false }
        self.offset = offset
        return true
    }

    /// Passes the next item; stays where it is at the end.
    func next() -> Item {
        if isForeign {
            if offset >= size + 1 { return .end }
            if offset == size { offset += 1; return .fileMark }
            defer { offset = min(size, offset + Self.foreignRecordLength) }
            return .record(offset: offset, length: min(Self.foreignRecordLength, size - offset))
        }
        while word(at: offset) == Self.gap { offset += 4 }
        guard let mark = word(at: offset), mark != Self.endOfMedium else { return .end }
        if mark == 0 || mark == Self.setMark { offset += 4; return mark == 0 ? .fileMark : .setMark }
        let start = offset + 4, length = Int(mark & 0x0fff_ffff), end = start + length + length % 2
        // One that was cut short, or something that is no record, ends the tape.
        guard [0, 8].contains(mark >> 28), word(at: end) == mark else { return .end }
        offset = end + 4
        return mark >> 28 == 0 ? .record(offset: start, length: length) : .damaged
    }

    /// Passes the item before; stays where it is at the beginning.
    func previous() -> Item {
        guard offset > 0 else { return .beginning }
        if isForeign {
            if offset > size { offset = size; return .fileMark }
            offset = (offset - 1) / Self.foreignRecordLength * Self.foreignRecordLength
            return .record(offset: offset, length: min(Self.foreignRecordLength, size - offset))
        }
        while offset >= 4, word(at: offset - 4) == Self.gap { offset -= 4 }
        guard offset > 0 else { return .beginning }
        guard let mark = word(at: offset - 4) else { offset = 0; return .beginning }
        if mark == 0 || mark == Self.setMark { offset -= 4; return mark == 0 ? .fileMark : .setMark }
        let length = Int(mark & 0x0fff_ffff), start = offset - 4 - length - length % 2
        guard [0, 8].contains(mark >> 28), start >= 4, word(at: start - 4) == mark else { return .damaged }
        offset = start - 4
        return mark >> 28 == 0 ? .record(offset: start, length: length) : .damaged
    }

    // MARK: Writing

    /// All of them, or none and false.
    func write(records: [ArraySlice<UInt8>]) -> Bool {
        var bytes = [UInt8]()
        bytes.reserveCapacity(records.reduce(0) { $0 + $1.count + 9 })
        for record in records {
            let mark = withUnsafeBytes(of: UInt32(record.count).littleEndian, Array.init)
            bytes += mark
            bytes += record
            if record.count % 2 != 0 { bytes.append(0) }
            bytes += mark
        }
        return append(bytes)
    }

    func write(marks count: Int, areSetMarks: Bool) -> Bool {
        let mark = withUnsafeBytes(of: (areSetMarks ? Self.setMark : 0).littleEndian, Array.init)
        return append([UInt8]([[UInt8]](repeating: mark, count: count).joined()))
    }

    func erase() -> Bool { append([]) }

    func flush() { fsync(descriptor) }
}
