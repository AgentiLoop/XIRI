// SharedFolderTree.swift
// A folder of the Mac as a network file system, for the guest to read and
// write. Everything happens in the folder itself, at once.
// Links are shown as links and never followed here, not even inside a path,
// so nothing outside the folder can be reached. Users of the guest are not
// told apart: whoever asks has the rights of the person who runs XIRI, and
// files that others on the Mac could not write stay that way.

import Foundation

final class SharedFolderTree: NetworkFileTree {
    static let handleMark: [UInt8] = Array("XIRI mac folder".utf8) + [0]
    static let root = 2
    static let largestFile = 0x7fff_ffff

    struct Node: NetworkFileNode {
        let number: Int, fileNumber: UInt32
        let fileSystem: UInt32 = 3
        var mode: UInt16, linkCount: Int, size: Int, target = [UInt8]()
        let user: UInt32 = 0, group: UInt32 = 0, device: UInt32 = 0
        var accessTime: NetworkFileTime, modificationTime: NetworkFileTime, changeTime: NetworkFileTime
    }

    private let folder: Int32
    private let isReadOnly: Bool
    /// A file keeps its number while its name changes, through the guest; a
    /// file the Mac puts in its place under the same name takes the number over.
    private var paths = [root: ""], numbers = ["": root]
    private var nextNumber = root + 1

    init?(path: String, isReadOnly: Bool = false) {
        folder = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { return nil }
        self.isReadOnly = isReadOnly
    }
    deinit { close(folder) }

    // MARK: Paths

    private static func joined(_ directory: String, _ name: String) -> String { directory.isEmpty ? name : directory + "/" + name }

    private static var lastError: NetworkFileError {
        switch errno {
        // The numbers of RFC 1094 are those of the first Unix systems.
        case EPERM, ENOENT, EIO, ENXIO, EACCES, EEXIST, ENODEV, ENOTDIR, EISDIR, EFBIG, ENOSPC, EROFS, ENAMETOOLONG, ENOTEMPTY, EDQUOT:
            return NetworkFileError(status: UInt32(errno))
        // A name APFS cannot hold.
        case EILSEQ: return .accessDenied
        // A directory gave way to a link.
        case ELOOP: return .stale
        default: return .failed
        }
    }

    private func path(_ number: Int) throws -> String {
        guard let path = paths[number] else { throw NetworkFileError.stale }
        return path
    }

    private func number(of path: String) -> Int {
        if let number = numbers[path] { return number }
        defer { nextNumber += 1 }
        (paths[nextNumber], numbers[path]) = (path, nextNumber)
        return nextNumber
    }

    private func forget(_ path: String) {
        for (other, number) in numbers where other == path || other.hasPrefix(path + "/") { numbers[other] = nil; paths[number] = nil }
    }

    private func withDirectory<Result>(_ path: String, _ body: (Int32) throws -> Result) throws -> Result {
        let descriptor = openat(folder, path.isEmpty ? "." : path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.lastError }
        defer { close(descriptor) }
        return try body(descriptor)
    }

    /// The directory a file is in, and its name there.
    private func withParent<Result>(_ path: String, _ body: (Int32, String) throws -> Result) throws -> Result {
        guard !path.isEmpty else { return try body(folder, ".") }
        let parts = path.split(separator: "/")
        return try withDirectory(parts.dropLast().joined(separator: "/")) { try body($0, String(parts.last!)) }
    }

    private static func isUsable(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.utf8.contains(0x2f) && !name.utf8.contains(0)
    }

    /// The path of a name about to be made or removed.
    private func changeable(_ name: String, in number: Int) throws -> String {
        guard !isReadOnly else { throw NetworkFileError.readOnly }
        guard Self.isUsable(name) else { throw NetworkFileError.accessDenied }
        return Self.joined(try path(number), name)
    }

    // MARK: Names

    /// IRIX 5.3 shows ISO 8859-1. Names that fit are sent so, unless they
    /// would read as UTF-8; the others are sent in UTF-8.
    static func bytes(ofName name: String) -> [UInt8] {
        let scalars = name.precomposedStringWithCanonicalMapping.unicodeScalars
        guard scalars.contains(where: { $0.value > 127 }), scalars.allSatisfy({ $0.value < 256 }) else { return Array(name.utf8) }
        let bytes = scalars.map { UInt8($0.value) }
        return String(bytes: bytes, encoding: .utf8) == nil ? bytes : Array(name.utf8)
    }
    static func name(ofBytes bytes: [UInt8]) -> String {
        String(bytes: bytes, encoding: .utf8) ?? String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
    }

    /// The Mac usually takes "Makefile" and "makefile" for one file, and IRIX
    /// for two, of which the second would overwrite the first. So a name with
    /// other capitals than the file's own is not found, and not made.
    private func isSpelledOtherwise(_ path: String) -> Bool {
        (try? withParent(path) { directory, name in
            var request = attrlist()
            request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
            request.commonattr = attrgroup_t(ATTR_CMN_NAME)
            // The length, a reference to the name, and the name.
            var answer = [UInt8](repeating: 0, count: 1024)
            guard getattrlistat(directory, name, &request, &answer, answer.count, UInt(FSOPT_NOFOLLOW)) == 0 else { return false }
            let start = 4 + answer.withUnsafeBytes { Int($0.load(fromByteOffset: 4, as: Int32.self)) }
            guard start > 0, start < answer.count else { return false }
            let stored = String(decoding: answer[start...].prefix { $0 != 0 }, as: UTF8.self)
            // A file with several names may tell another of them.
            return stored != name && stored.lowercased() == name.lowercased()
        }) ?? false
    }

    // MARK: Attributes

    private static func fileNumber(_ inode: UInt64) -> UInt32 { max(1, UInt32(truncatingIfNeeded: inode ^ inode >> 32)) }

    private func node(at path: String) throws -> Node {
        try withParent(path) { directory, name in
            var status = stat()
            guard fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.lastError }
            let kind = UInt16(status.st_mode) >> 12
            // What XIRI may do is what everybody in the guest may do.
            var rights = UInt16(status.st_mode) >> 6 & 7
            if status.st_uid != geteuid(), kind != 10 {
                rights = 0
                for (right, question) in [(4, R_OK), (2, W_OK), (1, X_OK)] as [(UInt16, Int32)]
                where faccessat(directory, name, question, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0 { rights |= right }
            }
            if isReadOnly { rights &= 5 }
            func time(_ value: timespec) -> NetworkFileTime {
                NetworkFileTime(seconds: UInt32(truncatingIfNeeded: value.tv_sec), microseconds: UInt32(value.tv_nsec / 1000))
            }
            var node = Node(number: number(of: path), fileNumber: Self.fileNumber(status.st_ino), mode: kind << 12 | rights * 0o111,
                            linkCount: Int(status.st_nlink), size: min(Int(status.st_size), Self.largestFile),
                            accessTime: time(status.st_atimespec), modificationTime: time(status.st_mtimespec), changeTime: time(status.st_ctimespec))
            if kind == 10 {
                var target = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                guard readlinkat(directory, name, &target, Int(PATH_MAX)) >= 0 else { throw Self.lastError }
                node.target = Self.bytes(ofName: String(cString: target))
                node.size = node.target.count
            }
            return node
        }
    }

    func node(_ number: Int) -> Node? { paths[number].flatMap { try? node(at: $0) } }

    private func existing(_ number: Int) throws -> Node {
        let path = try path(number)
        do { return try node(at: path) } catch let error as NetworkFileError where error == .notFound { throw NetworkFileError.stale }
    }

    // MARK: Reading

    func lookup(_ name: String, in number: Int, for user: NetworkFileUser) throws -> Node {
        let directory = try path(number)
        if name == "." || name.isEmpty { return try existing(number) }
        if name == ".." { return try node(at: directory.split(separator: "/").dropLast().joined(separator: "/")) }
        guard Self.isUsable(name) else { throw NetworkFileError.notFound }
        let path = Self.joined(directory, name), node = try node(at: path)
        guard !isSpelledOtherwise(path) else { throw NetworkFileError.notFound }
        return node
    }

    /// For mount(1M), which may name a directory inside.
    func find(_ path: String) -> Node? {
        var here = node(Self.root)
        for name in path.split(separator: "/") { here = here.flatMap { try? lookup(String(name), in: $0.number, for: NetworkFileUser()) } }
        return here
    }

    /// Only regular files are opened: a pipe would wait for its other end.
    private func withFile<Result>(_ number: Int, forWriting: Bool, _ body: (Int32) throws -> Result) throws -> Result {
        let path = try path(number), flags = O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (forWriting ? O_WRONLY : O_RDONLY)
        return try withParent(path) { directory, name in
            var status = stat()
            guard fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.lastError }
            guard status.st_mode & S_IFMT == S_IFREG else { throw status.st_mode & S_IFMT == S_IFDIR ? NetworkFileError.isADirectory : .failed }
            var descriptor = openat(directory, name, flags)
            if descriptor < 0, errno == EACCES, forWriting, status.st_uid == geteuid() {
                // Its owner writes on in a file he has just closed to
                // writing, as tar(1) and cp(1) do; the guest checks rights
                // when it opens a file.
                fchmodat(directory, name, status.st_mode & 0o7777 | S_IWUSR, AT_SYMLINK_NOFOLLOW)
                descriptor = openat(directory, name, flags)
                let reason = errno
                fchmodat(directory, name, status.st_mode & 0o7777, AT_SYMLINK_NOFOLLOW)
                errno = reason
            }
            guard descriptor >= 0 else { throw Self.lastError }
            defer { close(descriptor) }
            return try body(descriptor)
        }
    }

    func read(_ number: Int, at offset: Int, count: Int, for user: NetworkFileUser) throws -> [UInt8] {
        try withFile(number, forWriting: false) { descriptor in
            var result = [UInt8](repeating: 0, count: count)
            let length = pread(descriptor, &result, count, off_t(offset))
            guard length >= 0 else { throw Self.lastError }
            return Array(result[..<length])
        }
    }

    private struct Listing: Codable {
        struct Entry: Codable { var cookie: Int, name: String, fileNumber: UInt32 }
        var entries = [Entry](), lastCookie = 2
    }
    /// A name keeps its cookie while a directory is read in steps, whatever
    /// comes and goes in it. The directories read last are remembered.
    private var listings = [Int: Listing](), listedDirectories = [Int]()

    private func listing(of number: Int, isAnew: Bool) throws -> Listing {
        if !isAnew, let known = listings[number] { return known }
        var present = [String: UInt32]()
        try withDirectory(try path(number)) { descriptor in
            let copy = dup(descriptor)
            guard copy >= 0, let stream = fdopendir(copy) else { if copy >= 0 { close(copy) }; throw Self.lastError }
            defer { closedir(stream) }
            while let entry = Darwin.readdir(stream) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
                }
                if name != ".", name != ".." { present[name] = Self.fileNumber(entry.pointee.d_ino) }
            }
        }
        var listing = listings[number] ?? Listing()
        listing.entries = listing.entries.compactMap { entry in present.removeValue(forKey: entry.name).map { Listing.Entry(cookie: entry.cookie, name: entry.name, fileNumber: $0) } }
        for name in present.keys.sorted() {
            listing.lastCookie += 1
            listing.entries.append(Listing.Entry(cookie: listing.lastCookie, name: name, fileNumber: present[name]!))
        }
        listings[number] = listing
        listedDirectories.removeAll { $0 == number }
        listedDirectories.append(number)
        if listedDirectories.count > 128 { listings[listedDirectories.removeFirst()] = nil }
        return listing
    }

    func list(_ number: Int, after cookie: Int, for user: NetworkFileUser) throws -> [(number: Int, name: String, cookie: Int)] {
        let listing = try listing(of: number, isAnew: cookie == 0)
        var result = [(number: Int, name: String, cookie: Int)]()
        if cookie < 1 { result.append((Int(try existing(number).fileNumber), ".", 1)) }
        if cookie < 2 { result.append((Int(try lookup("..", in: number, for: user).fileNumber), "..", 2)) }
        // More than fits in any answer.
        let first = listing.entries.firstIndex { $0.cookie > cookie } ?? listing.entries.count
        result += listing.entries[first...].prefix(1024).map { (Int($0.fileNumber), $0.name, $0.cookie) }
        return result
    }

    var freeSpace: Int {
        var status = statfs()
        return fstatfs(folder, &status) == 0 ? Int(clamping: UInt64(status.f_bavail) * UInt64(status.f_bsize)) : 0
    }

    // MARK: Changing

    /// Others on the Mac are never given the right to write.
    private static func hostMode(_ mode: UInt16) -> mode_t { mode_t(mode & 0o755) }

    @discardableResult
    func write(_ bytes: [UInt8], to number: Int, at offset: Int, for user: NetworkFileUser) throws -> Node {
        guard !isReadOnly else { throw NetworkFileError.readOnly }
        guard offset + bytes.count <= Self.largestFile else { throw NetworkFileError.tooLarge }
        try withFile(number, forWriting: true) {
            guard pwrite($0, bytes, bytes.count, off_t(offset)) == bytes.count else { throw errno == 0 ? NetworkFileError.noSpace : Self.lastError }
        }
        return try existing(number)
    }

    /// Owners are not kept: everything belongs to the person at the Mac.
    @discardableResult
    func change(_ number: Int, _ changes: NetworkFileChanges, for user: NetworkFileUser) throws -> Node {
        let path = try path(number), node = try existing(number)
        if changes.mode == nil, changes.size == nil, changes.accessTime == nil, changes.modificationTime == nil { return node }
        guard !isReadOnly else { throw NetworkFileError.readOnly }
        if let size = changes.size, node.kind == 8 {
            guard size <= Self.largestFile else { throw NetworkFileError.tooLarge }
            try withFile(number, forWriting: true) { guard ftruncate($0, off_t(size)) == 0 else { throw Self.lastError } }
        }
        try withParent(path) { directory, name in
            if let mode = changes.mode, node.kind != 10, mode & 0o777 != node.mode & 0o777 {
                guard fchmodat(directory, name, Self.hostMode(mode), AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.lastError }
            }
            if changes.accessTime != nil || changes.modificationTime != nil {
                func time(_ value: NetworkFileTime?) -> timespec {
                    value.map { timespec(tv_sec: Int($0.seconds), tv_nsec: Int($0.microseconds) * 1000) } ?? timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))
                }
                let times = [time(changes.accessTime), time(changes.modificationTime)]
                guard utimensat(directory, name, times, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.lastError }
            }
        }
        return try existing(number)
    }

    func create(_ name: String, in number: Int, _ changes: NetworkFileChanges, device: UInt32, for user: NetworkFileUser) throws -> Node {
        let path = try changeable(name, in: number), kind = (changes.mode ?? 0) >> 12
        // No devices or pipes among the Mac's files.
        guard kind == 0 || kind == 8 else { throw NetworkFileError.notPermitted }
        if let there = try? node(at: path) {
            guard !isSpelledOtherwise(path) else { throw NetworkFileError.exists }
            guard there.kind == 8 else { throw there.isDirectory ? NetworkFileError.isADirectory : .exists }
            return try change(there.number, NetworkFileChanges(size: changes.size), for: user)
        }
        try withParent(path) { directory, name in
            let descriptor = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, Self.hostMode(changes.mode ?? 0o644))
            guard descriptor >= 0 else { throw Self.lastError }
            defer { close(descriptor) }
            // Without the Mac's umask: the guest has applied its own.
            fchmod(descriptor, Self.hostMode(changes.mode ?? 0o644))
            if let size = changes.size, size > 0 { ftruncate(descriptor, off_t(min(size, Self.largestFile))) }
        }
        return try node(at: path)
    }

    func makeLink(_ name: String, in number: Int, to target: [UInt8], for user: NetworkFileUser) throws -> Node {
        let path = try changeable(name, in: number)
        try withParent(path) { directory, name in
            guard symlinkat(Self.name(ofBytes: target), directory, name) == 0 else { throw Self.lastError }
        }
        return try node(at: path)
    }

    func makeDirectory(_ name: String, in number: Int, _ changes: NetworkFileChanges, for user: NetworkFileUser) throws -> Node {
        let path = try changeable(name, in: number)
        try withParent(path) { directory, name in
            guard mkdirat(directory, name, Self.hostMode(changes.mode ?? 0o755)) == 0 else { throw Self.lastError }
        }
        return try node(at: path)
    }

    func addName(_ name: String, in number: Int, to file: Int, for user: NetworkFileUser) throws {
        let path = try changeable(name, in: number), original = try self.path(file)
        try withParent(original) { directory, originalName in
            try withParent(path) { newDirectory, name in
                guard linkat(directory, originalName, newDirectory, name, 0) == 0 else { throw Self.lastError }
            }
        }
    }

    func remove(_ name: String, from number: Int, for user: NetworkFileUser) throws {
        let path = try changeable(name, in: number)
        guard try !lookup(name, in: number, for: user).isDirectory else { throw NetworkFileError.isADirectory }
        try withParent(path) { directory, name in guard unlinkat(directory, name, 0) == 0 else { throw Self.lastError } }
        forget(path)
    }

    func removeDirectory(_ name: String, from number: Int, for user: NetworkFileUser) throws {
        let path = try changeable(name, in: number)
        guard !isSpelledOtherwise(path) else { throw NetworkFileError.notFound }
        try withParent(path) { directory, name in guard unlinkat(directory, name, AT_REMOVEDIR) == 0 else { throw Self.lastError } }
        forget(path)
    }

    func rename(_ name: String, in number: Int, to newName: String, in newNumber: Int, for user: NetworkFileUser) throws {
        let path = try changeable(name, in: number), newPath = try changeable(newName, in: newNumber)
        guard path != newPath else { return }
        let file = try lookup(name, in: number, for: user)
        // Other capitals for the same file are fine.
        if isSpelledOtherwise(newPath), let there = try? node(at: newPath), there.fileNumber != file.fileNumber { throw NetworkFileError.exists }
        try withParent(path) { directory, name in
            try withParent(newPath) { newDirectory, newName in
                guard renameat(directory, name, newDirectory, newName) == 0 else { throw Self.lastError }
            }
        }
        forget(newPath)
        for (other, number) in numbers where other == path || other.hasPrefix(path + "/") {
            let moved = newPath + String(decoding: other.utf8.dropFirst(path.utf8.count), as: UTF8.self)
            numbers[other] = nil
            (numbers[moved], paths[number]) = (number, moved)
        }
    }
}

// MARK: Saved states

extension SharedFolderTree {
    func transferState(_ state: MachineState) {
        state("paths", &paths)
        state("nextNumber", &nextNumber)
        state("listings", &listings)
        state("listedDirectories", &listedDirectories)
        guard state.isLoading else { return }
        numbers = Dictionary(paths.map { ($0.value, $0.key) }, uniquingKeysWith: max)
    }
}
