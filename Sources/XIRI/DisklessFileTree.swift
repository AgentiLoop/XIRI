// DisklessFileTree.swift
// The files of a diskless Indigo: an installed IRIX in a disk image, which is
// only read, and over it the machine's own changes, kept in a folder of the
// Mac. Several machines can share an image, each with a folder of its own.
// The folder holds a journal of names and attributes and, by number, the
// contents of every file that was written; a file is copied there before its
// first change. Each line of the journal is written at once, so a machine that
// is stopped at any time finds its files again.

import Foundation

/// Whom a request is from.
struct NetworkFileUser {
    var user: UInt32 = 0, group: UInt32 = 0, groups = [UInt32]()
    func isIn(_ other: UInt32) -> Bool { group == other || groups.contains(other) }
}

struct NetworkFileTime: Equatable {
    var seconds: UInt32, microseconds: UInt32 = 0
    static var now: NetworkFileTime {
        var time = timeval()
        gettimeofday(&time, nil)
        return NetworkFileTime(seconds: UInt32(truncatingIfNeeded: time.tv_sec), microseconds: UInt32(time.tv_usec))
    }
}

/// What a request sets; nil stays as it is.
struct NetworkFileChanges {
    var mode: UInt16?, user: UInt32?, group: UInt32?, size: Int?
    var accessTime: NetworkFileTime?, modificationTime: NetworkFileTime?
}

public final class DisklessFileTree: NetworkBootSource, NetworkFileTree {
    static let handleMark: [UInt8] = Array("XIRI diskless 1".utf8) + [0]

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    final class Node: NetworkFileNode {
        let number: Int
        /// With the kind of file in the top four bits, as IRIX has it.
        var mode: UInt16
        var linkCount: Int, user: UInt32, group: UInt32, device: UInt32 = 0
        var size = 0
        var accessTime: NetworkFileTime, modificationTime: NetworkFileTime, changeTime: NetworkFileTime
        var target = [UInt8]()
        fileprivate var original: NetworkBootFile?
        fileprivate var hasOwnContent = false, isRecorded = false
        fileprivate var entries: [String: (number: Int, cookie: Int)]?
        /// The names in the order they are listed. A name's cookie never
        /// changes, so a listing in several steps misses nothing.
        fileprivate var listing = [(cookie: Int, name: String)]()
        fileprivate var parent = 0

        var fileNumber: UInt32 { UInt32(number) }
        /// The paging space is one of its own.
        var fileSystem: UInt32 { number == DisklessFileTree.swapDirectory || number == DisklessFileTree.swapFile ? 2 : 1 }

        fileprivate init(number: Int, mode: UInt16, user: UInt32, group: UInt32, time: NetworkFileTime) {
            (self.number, self.mode, self.user, self.group) = (number, mode, user, group)
            linkCount = mode >> 12 == 4 ? 2 : 1
            (accessTime, modificationTime, changeTime) = (time, time, time)
        }

        fileprivate func add(_ name: String, _ number: Int) {
            let cookie = (listing.last?.cookie ?? 2) + 1
            entries![name] = (number, cookie)
            listing.append((cookie, name))
        }
        fileprivate func removeName(_ name: String) {
            guard let cookie = entries!.removeValue(forKey: name)?.cookie else { return }
            listing.remove(at: listing.partition { $0 >= cookie })
        }
    }

    static let root = 2
    /// New files are numbered from here, above every inode of an image.
    static let firstNewNumber = 0x0100_0000
    /// The paging space: a directory outside the tree with one file, made
    /// anew at every start.
    static let swapDirectory = firstNewNumber - 2, swapFile = firstNewNumber - 1
    static let swapSize = 128 << 20
    static let largestFile = 0x7fff_ffff

    private let image: ExtentFileSystemBootSource
    private let folder: String
    private var folderLock: Int32 = -1, journal: Int32 = -1
    private var nodes = [Int: Node](), removedNumbers = Set<Int>(), changedDirectories = Set<Int>()
    private var nextNumber = firstNewNumber
    /// Set when the image was in use at its last end; its files may be damaged.
    public private(set) var imageWasNotUnmounted = false
    public private(set) var isNew = false

    // MARK: Opening

    /// `guestAddress` replaces the address every new IRIS has in /etc/hosts.
    public init(imagePath: String, changesFolder: String, guestAddress: String = "10.0.2.15", serverAddress: String = "10.0.2.2") throws {
        guard let image = ExtentFileSystemBootSource(path: imagePath) else {
            throw Failure(description: "\(imagePath) is not an SGI disk image with an EFS file system")
        }
        self.image = image
        folder = changesFolder
        imageWasNotUnmounted = !image.wasUnmounted
        guard image.open("/unix") != nil, image.open("/sbin/init") != nil, image.entry(at: "/usr/sbin") != nil else {
            throw Failure(description: "\(imagePath) holds no installed IRIX with /usr on its root file system")
        }
        do {
            try FileManager.default.createDirectory(atPath: changesFolder + "/files", withIntermediateDirectories: true)
        } catch { throw Failure(description: "could not make \(changesFolder): \(error.localizedDescription)") }
        folderLock = Darwin.open(changesFolder + "/lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard folderLock >= 0, flock(folderLock, LOCK_EX | LOCK_NB) == 0 else {
            if folderLock >= 0 { close(folderLock); folderLock = -1 }
            throw Failure(description: "\(changesFolder) is in use by another machine; give each its own with --diskless-changes")
        }
        try readJournal()
        try makeSwap()
        if isNew { try setUp(guestAddress: guestAddress, serverAddress: serverAddress) }
    }

    deinit {
        if journal >= 0 { close(journal) }
        if folderLock >= 0 { close(folderLock) }
    }

    /// What SGI's client installation does to a root of its own.
    private func setUp(guestAddress: String, serverAddress: String) throws {
        let root = NetworkFileUser()
        if (try? lookup("swap", in: Self.root, for: root)) == nil {
            _ = try makeDirectory("swap", in: Self.root, NetworkFileChanges(mode: 0o755), for: root)
        }
        // The kernel has mounted these three when init starts; mount(1M)
        // takes them from here. Locks stay on the machine itself.
        try replace("/etc/fstab", with: """
            \(serverAddress):/ / nfs rw,hard,private 0 0
            \(serverAddress):/sbin /sbin nfs rw,hard,private 0 0
            \(serverAddress):/swap /swap nfs rw,hard,private 0 0

            """)
        if let hosts = open("/etc/hosts") {
            let text = String(decoding: hosts.read(at: 0, count: hosts.size), as: UTF8.self)
            try replace("/etc/hosts", with: text.replacingOccurrences(of: "192.0.2.1\t", with: guestAddress + "\t")
                .replacingOccurrences(of: "192.0.2.1 ", with: guestAddress + " "))
        }
    }

    /// Mounts the folder shared with --share at every start, where it is
    /// there. The script and the directory are made once.
    public func mountSharedFolder(serverAddress: String = "10.0.2.2") throws {
        let root = NetworkFileUser()
        guard let scripts = find("/etc/rc2.d"), scripts.isDirectory else { return }
        if (try? lookup("mac", in: Self.root, for: root)) == nil {
            _ = try makeDirectory("mac", in: Self.root, NetworkFileChanges(mode: 0o755), for: root)
        }
        guard (try? lookup("S99mac", in: scripts.number, for: root)) == nil else { return }
        try replace("/etc/rc2.d/S99mac", with: """
            #! /sbin/sh
            # Made by XIRI: mounts the folder of the Mac that --share names.
            if [ "$1" = start ]; then
                /sbin/mount -o private,actimeo=1 \(serverAddress):/mac /mac > /dev/null 2>&1
            fi

            """)
    }

    private func replace(_ path: String, with text: String) throws {
        let components = networkBootPathComponents(path)
        guard let directory = find(components.dropLast().joined(separator: "/")) else { return }
        let file = try create(components.last!, in: directory.number, NetworkFileChanges(mode: 0o644, size: 0), for: NetworkFileUser())
        try write(Array(text.utf8), to: file.number, at: 0, for: NetworkFileUser())
    }

    private func makeSwap() throws {
        let now = NetworkFileTime.now
        let directory = Node(number: Self.swapDirectory, mode: 0o40755, user: 0, group: 0, time: now)
        directory.entries = [:]
        directory.parent = Self.swapDirectory
        directory.add("_swap", Self.swapFile)
        // Sticky: IRIX does not keep pages of it.
        let file = Node(number: Self.swapFile, mode: 0o101600, user: 0, group: 0, time: now)
        file.hasOwnContent = true
        file.size = Self.swapSize
        (nodes[directory.number], nodes[file.number]) = (directory, file)
        let path = contentPath(Self.swapFile)
        Darwin.unlink(path)
        // Takes no room before it is used.
        let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0, ftruncate(descriptor, off_t(Self.swapSize)) == 0 else { throw Failure(description: "could not write \(path)") }
        close(descriptor)
    }

    // MARK: The boot PROM's settings

    /// The non-volatile memory of an Indigo that starts over the network by
    /// itself. Places and checksum as the IP20 PROM (revisions 004 and 005)
    /// has them: a table of its variables is at 0xbfc49150.
    public static func nonvolatileMemory(hasGraphics: Bool, guestAddress: IPv4Address = UserModeNetwork.defaultGuest,
                                         serverAddress: IPv4Address = UserModeNetwork.gateway) -> [UInt8] {
        var memory = [UInt8](repeating: 0, count: 256)
        func put(_ place: Int, _ text: String) { memory.replaceSubrange(place..<place + text.utf8.count, with: text.utf8) }
        memory[1] = 6
        put(0x02, hasGraphics ? "g" : "d")
        put(0x04, "bootp()\(serverAddress):")
        put(0x34, "unix")
        put(0x74, "9600")
        put(0x79, "1")
        put(0x80, "PST8PDT")
        put(0xb8, "Y")
        for index in 0..<4 { memory[0xbb + index] = UInt8(truncatingIfNeeded: guestAddress.value >> (24 - 8 * index)) }
        put(0xee, "80")
        put(0xf2, "y")
        memory.replaceSubrange(0xfa..<0x100, with: [0x08, 0x00, 0x69, 0x12, 0x34, 0x56])
        memory[0] = checksum(ofNonvolatileMemory: memory)
        return memory
    }

    static func checksum(ofNonvolatileMemory memory: [UInt8]) -> UInt8 {
        var sum: UInt8 = 0xa5
        for place in stride(from: 0, to: 256, by: 2) {
            // Its own place is left out.
            sum ^= place == 0 ? memory[1] : memory[place] ^ memory[place + 1]
            sum = sum << 1 | sum >> 7
        }
        return sum
    }

    /// Whether the PROM will tell IRIX that it has no disk.
    public static func startsDiskless(nonvolatileMemory memory: [UInt8]) -> Bool { memory.count == 256 && memory[0x79] == UInt8(ascii: "1") }

    // MARK: The journal

    private func contentPath(_ number: Int) -> String { "\(folder)/files/\(number)" }

    private static func text(_ name: String) -> String {
        name.unicodeScalars.map { $0.value <= 32 || $0 == "%" || $0.value == 127 ? String(format: "%%%02x", $0.value) : String($0) }.joined()
    }
    private static func name(_ text: Substring) -> String { String(text).removingPercentEncoding ?? String(text) }

    /// N: a node's attributes. C: its content is in the folder. T: where a
    /// link leads. L and U: a name in a directory, and one no longer there.
    /// G: a number without a file.
    private func record(_ node: Node) -> String {
        node.isRecorded = true
        func time(_ time: NetworkFileTime) -> String { "\(time.seconds).\(time.microseconds)" }
        var text = "N \(node.number) \(String(node.mode, radix: 8)) \(node.linkCount) \(node.user) \(node.group) \(node.device)"
            + " \(time(node.accessTime)) \(time(node.modificationTime)) \(time(node.changeTime))\n"
        if node.hasOwnContent { text += "C \(node.number)\n" }
        if node.kind == 10 { text += "T \(node.number) \(node.target.map { String(format: "%02x", $0) }.joined())\n" }
        return text
    }

    private func append(_ text: String) throws {
        let bytes = Array(text.utf8)
        guard Darwin.write(journal, bytes, bytes.count) == bytes.count else { throw NetworkFileError.noSpace }
    }

    private func save(_ changed: Node..., then text: String = "") throws {
        try append(changed.filter { $0.number >= Self.firstNewNumber || $0.number < Self.swapDirectory }.map(record).joined() + text)
    }

    private var signature: String { "XIRI diskless 1 " + image.superBlock.prefix(64).map { String(format: "%02x", $0) }.joined() }

    private func readJournal() throws {
        let path = folder + "/journal"
        var lines = [Substring]()
        if let data = FileManager.default.contents(atPath: path), !data.isEmpty {
            // A last line without its end was cut off with the machine.
            lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).dropLast().map { $0 }
            guard lines.first.map(String.init) == signature else {
                throw Failure(description: "the disk image is not in the state \(folder) was made for; "
                    + "use the image as it was, or another folder with --diskless-changes")
            }
        }
        isNew = lines.isEmpty
        for line in lines.dropFirst() {
            let fields = line.split(separator: " ", omittingEmptySubsequences: false)
            guard fields.count >= 2, let number = Int(fields[1]) else { continue }
            switch fields[0] {
            case "N" where fields.count == 10: readNode(number, fields)
            case "C": nodes[number]?.hasOwnContent = true
            case "T" where fields.count == 3:
                let digits = Array(fields[2].utf8)
                nodes[number]?.target = stride(from: 0, to: digits.count - 1, by: 2).compactMap {
                    UInt8(String(decoding: digits[$0...$0 + 1], as: UTF8.self), radix: 16)
                }
            case "L" where fields.count == 4:
                guard let directory = try? directory(number), let child = Int(fields[2]) else { continue }
                let name = Self.name(fields[3])
                directory.removeName(name)
                directory.add(name, child)
                changedDirectories.insert(number)
            case "U" where fields.count == 3:
                guard let directory = try? directory(number) else { continue }
                directory.removeName(Self.name(fields[2]))
                changedDirectories.insert(number)
            case "G": forget(number)
            default: break
            }
        }
        nextNumber = max(nextNumber, (nodes.keys.max() ?? 0) + 1)
        var named = Set<Int>()
        for number in changedDirectories {
            guard let directory = nodes[number] else { changedDirectories.remove(number); continue }
            for (name, entry) in directory.entries! {
                guard let child = node(entry.number) else { directory.removeName(name); continue }
                if child.isDirectory { child.parent = number }
                named.insert(entry.number)
            }
        }
        // Files whose machine was stopped before they had a name.
        for number in nodes.keys where number >= Self.firstNewNumber && !named.contains(number) { nodes[number] = nil; changedDirectories.remove(number) }
        for node in nodes.values where node.hasOwnContent { refreshSize(node) }
        for node in nodes.values where node.kind == 10 { node.size = node.target.count }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder + "/files")) ?? [] {
            if Int(name).flatMap({ nodes[$0] })?.hasOwnContent != true { Darwin.unlink(folder + "/files/" + name) }
        }
        try writeWholeJournal(path)
    }

    private func readNode(_ number: Int, _ fields: [Substring]) {
        func time(_ text: Substring) -> NetworkFileTime {
            let parts = text.split(separator: ".").compactMap { UInt32($0) }
            return NetworkFileTime(seconds: parts.first ?? 0, microseconds: parts.count > 1 ? parts[1] : 0)
        }
        guard let mode = UInt16(fields[2], radix: 8), let linkCount = Int(fields[3]), let user = UInt32(fields[4]),
              let group = UInt32(fields[5]), let device = UInt32(fields[6]) else { return }
        let node = node(number) ?? Node(number: number, mode: mode, user: user, group: group, time: time(fields[9]))
        (node.mode, node.linkCount, node.user, node.group, node.device) = (mode, linkCount, user, group, device)
        (node.accessTime, node.modificationTime, node.changeTime) = (time(fields[7]), time(fields[8]), time(fields[9]))
        // One of the image's gets its names from there first.
        if node.isDirectory, number >= Self.firstNewNumber { node.entries = node.entries ?? [:] }
        node.isRecorded = true
        nodes[number] = node
        removedNumbers.remove(number)
    }

    /// Only what differs from the image.
    private func writeWholeJournal(_ path: String) throws {
        var text = signature + "\n"
        for number in removedNumbers.sorted() where number < Self.swapDirectory { text += "G \(number)\n" }
        for number in nodes.keys.sorted() where nodes[number]!.isRecorded { text += record(nodes[number]!) }
        for number in changedDirectories.sorted() {
            let original = number < Self.swapDirectory ? image.directoryEntries(ofInode: number) ?? [:] : [:]
            let directory = nodes[number]!
            for name in original.keys.sorted() where name != "." && name != ".." && directory.entries![name]?.number != original[name] {
                text += "U \(number) \(Self.text(name))\n"
            }
            for (_, name) in directory.listing where directory.entries![name]!.number != original[name] {
                text += "L \(number) \(directory.entries![name]!.number) \(Self.text(name))\n"
            }
        }
        do { try Data(text.utf8).write(to: URL(fileURLWithPath: path), options: .atomic) } catch {
            throw Failure(description: "could not write \(path): \(error.localizedDescription)")
        }
        journal = Darwin.open(path, O_WRONLY | O_APPEND | O_CLOEXEC)
        guard journal >= 0 else { throw Failure(description: "could not write \(path)") }
    }

    // MARK: Nodes

    func node(_ number: Int) -> Node? {
        if let node = nodes[number] { return node }
        guard number < Self.swapDirectory, !removedNumbers.contains(number),
              let attributes = image.attributes(ofInode: number), attributes.linkCount > 0 else { return nil }
        let node = Node(number: number, mode: attributes.mode, user: attributes.user, group: attributes.group,
                        time: NetworkFileTime(seconds: UInt32(truncatingIfNeeded: attributes.changeTime)))
        (node.linkCount, node.size, node.device) = (attributes.linkCount, attributes.size, attributes.device)
        node.accessTime.seconds = UInt32(truncatingIfNeeded: attributes.accessTime)
        node.modificationTime.seconds = UInt32(truncatingIfNeeded: attributes.modificationTime)
        if node.kind == 10 { node.target = image.linkTarget(ofInode: number) ?? [] }
        nodes[number] = node
        return node
    }

    private func existing(_ number: Int) throws -> Node {
        guard let node = node(number) else { throw NetworkFileError.stale }
        return node
    }

    private func directory(_ number: Int) throws -> Node {
        let node = try existing(number)
        guard node.isDirectory else { throw NetworkFileError.notADirectory }
        if node.entries == nil {
            let names = image.directoryEntries(ofInode: number) ?? [:]
            node.entries = [:]
            node.parent = names[".."] ?? Self.root
            for name in names.keys.sorted() where name != "." && name != ".." { node.add(name, names[name]!) }
        }
        return node
    }

    /// The host's file knows best how long it is.
    private func refreshSize(_ node: Node) {
        var status = stat()
        node.size = stat(contentPath(node.number), &status) == 0 ? Int(status.st_size) : 0
    }

    private func forget(_ number: Int) {
        nodes[number] = nil
        changedDirectories.remove(number)
        removedNumbers.insert(number)
    }

    private func allows(_ node: Node, _ access: UInt16, _ user: NetworkFileUser) -> Bool {
        if user.user == 0 { return true }
        let shift: UInt16 = node.user == user.user ? 6 : user.isIn(node.group) ? 3 : 0
        return (node.mode >> shift) & access == access
    }

    private func writable(_ number: Int, _ name: String, _ user: NetworkFileUser) throws -> Node {
        let directory = try directory(number)
        guard name.unicodeScalars.count <= 255 else { throw NetworkFileError.nameTooLong }
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.unicodeScalars.contains("\0") else { throw NetworkFileError.accessDenied }
        guard number != Self.swapDirectory, allows(directory, 3, user) else { throw NetworkFileError.accessDenied }
        return directory
    }

    // MARK: Reading

    func lookup(_ name: String, in number: Int, for user: NetworkFileUser) throws -> Node {
        let directory = try directory(number)
        guard allows(directory, 1, user) else { throw NetworkFileError.accessDenied }
        if name == "." || name.isEmpty { return directory }
        if name == ".." { return try existing(directory.parent) }
        guard let entry = directory.entries![name] else { throw NetworkFileError.notFound }
        return try existing(entry.number)
    }

    func read(_ number: Int, at offset: Int, count: Int, for user: NetworkFileUser) throws -> [UInt8] {
        let node = try existing(number)
        guard !node.isDirectory else { throw NetworkFileError.isADirectory }
        guard node.kind == 8 else { throw NetworkFileError.failed }
        // To run a program is to read it, and its owner may have closed it since.
        guard node.user == user.user || allows(node, 4, user) || allows(node, 1, user) else { throw NetworkFileError.accessDenied }
        return content(of: node, at: offset, count: count)
    }

    private func content(of node: Node, at offset: Int, count: Int) -> [UInt8] {
        let count = min(count, node.size - offset)
        guard offset >= 0, count > 0 else { return [] }
        guard node.hasOwnContent else {
            if node.original == nil { node.original = image.file(ofInode: node.number) }
            return node.original?.read(at: offset, count: count) ?? []
        }
        let descriptor = Darwin.open(contentPath(node.number), O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return [] }
        defer { close(descriptor) }
        return [UInt8](unsafeUninitializedCapacity: count) { buffer, filled in filled = max(0, pread(descriptor, buffer.baseAddress!, count, off_t(offset))) }
    }

    /// The names after a cookie, with cookies of their own; 0 starts.
    func list(_ number: Int, after cookie: Int, for user: NetworkFileUser) throws -> [(number: Int, name: String, cookie: Int)] {
        let directory = try directory(number)
        guard allows(directory, 4, user) else { throw NetworkFileError.accessDenied }
        var result = [(number: Int, name: String, cookie: Int)]()
        if cookie < 1 { result.append((number, ".", 1)) }
        if cookie < 2 { result.append((directory.parent, "..", 2)) }
        // More than fits in any answer.
        for index in directory.listing.indices.dropFirst(directory.listing.partition { $0 > cookie }).prefix(1024) {
            let (place, name) = directory.listing[index]
            result.append((directory.entries![name]!.number, name, place))
        }
        return result
    }

    // MARK: Changing

    private func touch(_ directory: Node) {
        directory.modificationTime = .now
        directory.changeTime = directory.modificationTime
        changedDirectories.insert(directory.number)
    }

    private func link(_ name: String, _ node: Node, into directory: Node) throws {
        directory.add(name, node.number)
        touch(directory)
        if node.isDirectory { node.parent = directory.number }
        try save(node, directory, then: "L \(directory.number) \(node.number) \(Self.text(name))\n")
    }

    /// The name goes, and the file with its last one.
    private func unlink(_ name: String, _ node: Node, from directory: Node) throws {
        directory.removeName(name)
        touch(directory)
        node.linkCount -= 1
        node.changeTime = .now
        let line = "U \(directory.number) \(Self.text(name))\n"
        guard node.isDirectory || node.linkCount <= 0 else { try save(node, directory, then: line); return }
        forget(node.number)
        try save(directory, then: line + "G \(node.number)\n")
        if node.hasOwnContent { Darwin.unlink(contentPath(node.number)) }
    }

    private func newNode(mode: UInt16, _ changes: NetworkFileChanges, for user: NetworkFileUser) -> Node {
        // Only root gives files away.
        let owner = user.user == 0 ? changes.user ?? 0 : user.user
        let group = changes.group.flatMap { user.user == 0 || user.isIn($0) ? $0 : nil } ?? user.group
        let node = Node(number: nextNumber, mode: mode, user: owner, group: group, time: .now)
        nextNumber += 1
        nodes[node.number] = node
        return node
    }

    /// The content of a file moves to the folder before it changes.
    private func withOwnContent<Result>(_ node: Node, keeping length: Int = .max, _ body: (Int32) throws -> Result) throws -> Result {
        let path = contentPath(node.number), isFirst = !node.hasOwnContent
        let descriptor = Darwin.open(path, O_RDWR | O_CLOEXEC | (isFirst ? O_CREAT | O_TRUNC : 0), 0o600)
        guard descriptor >= 0 else { throw NetworkFileError.failed }
        defer { close(descriptor) }
        if isFirst {
            var offset = 0
            while offset < min(node.size, length) {
                let part = content(of: node, at: offset, count: min(1 << 20, min(node.size, length) - offset))
                guard !part.isEmpty, pwrite(descriptor, part, part.count, off_t(offset)) == part.count else {
                    Darwin.unlink(path)
                    throw NetworkFileError.noSpace
                }
                offset += part.count
            }
            node.hasOwnContent = true
            node.original = nil
            try save(node)
        }
        return try body(descriptor)
    }

    @discardableResult
    func write(_ bytes: [UInt8], to number: Int, at offset: Int, for user: NetworkFileUser) throws -> Node {
        let node = try existing(number)
        guard !node.isDirectory else { throw NetworkFileError.isADirectory }
        guard node.kind == 8, node.user == user.user || allows(node, 2, user) else { throw NetworkFileError.accessDenied }
        guard offset >= 0, offset + bytes.count <= Self.largestFile else { throw NetworkFileError.tooLarge }
        try withOwnContent(node) { descriptor in
            guard pwrite(descriptor, bytes, bytes.count, off_t(offset)) == bytes.count else {
                throw errno == ENOSPC ? NetworkFileError.noSpace : .failed
            }
        }
        node.size = max(node.size, offset + bytes.count)
        let now = NetworkFileTime.now
        // The time is recorded once a second of writing.
        let isLater = now.seconds != node.modificationTime.seconds
        (node.modificationTime, node.changeTime) = (now, now)
        if isLater { try save(node) }
        return node
    }

    @discardableResult
    func change(_ number: Int, _ changes: NetworkFileChanges, for user: NetworkFileUser) throws -> Node {
        let node = try existing(number), isOwner = user.user == 0 || user.user == node.user
        if let mode = changes.mode {
            guard isOwner else { throw NetworkFileError.notPermitted }
            node.mode = node.mode & 0xf000 | mode & 0o7777
        }
        if let owner = changes.user, owner != node.user {
            guard user.user == 0 else { throw NetworkFileError.notPermitted }
            node.user = owner
        }
        if let group = changes.group, group != node.group {
            guard user.user == 0 || isOwner && user.isIn(group) else { throw NetworkFileError.notPermitted }
            node.group = group
        }
        if let size = changes.size, node.kind == 8 {
            guard isOwner || allows(node, 2, user) else { throw NetworkFileError.accessDenied }
            guard size >= 0, size <= Self.largestFile else { throw NetworkFileError.tooLarge }
            try withOwnContent(node, keeping: size) { guard ftruncate($0, off_t(size)) == 0 else { throw NetworkFileError.noSpace } }
            node.size = size
            node.modificationTime = .now
        }
        if changes.accessTime != nil || changes.modificationTime != nil {
            guard isOwner || allows(node, 2, user) else { throw NetworkFileError.accessDenied }
            node.accessTime = changes.accessTime ?? node.accessTime
            node.modificationTime = changes.modificationTime ?? node.modificationTime
        }
        node.changeTime = .now
        try save(node)
        return node
    }

    /// A file, or a device, pipe or socket by the mode's kind. One that is
    /// there already is kept and cut to the size given.
    func create(_ name: String, in number: Int, _ changes: NetworkFileChanges, device: UInt32 = 0, for user: NetworkFileUser) throws -> Node {
        let kind = (changes.mode ?? 0) >> 12
        if let entry = try directory(number).entries![name] {
            let node = try existing(entry.number)
            guard !node.isDirectory else { throw NetworkFileError.isADirectory }
            guard kind == 0 || kind == 8 else { throw NetworkFileError.exists }
            guard let size = changes.size, node.kind == 8 else { return node }
            return try change(node.number, NetworkFileChanges(size: size), for: user)
        }
        let directory = try writable(number, name, user)
        guard [0, 1, 2, 6, 8, 12].contains(kind) else { throw NetworkFileError.accessDenied }
        guard kind != 2 && kind != 6 || user.user == 0 else { throw NetworkFileError.notPermitted }
        let node = newNode(mode: (kind == 0 ? 8 : kind) << 12 | (changes.mode ?? 0o644) & 0o7777, changes, for: user)
        node.device = device
        if node.kind == 8 {
            try withOwnContent(node) { if let size = changes.size, size > 0 { ftruncate($0, off_t(min(size, Self.largestFile))) } }
            refreshSize(node)
        }
        try link(name, node, into: directory)
        return node
    }

    func makeLink(_ name: String, in number: Int, to target: [UInt8], for user: NetworkFileUser) throws -> Node {
        let directory = try writable(number, name, user)
        guard directory.entries![name] == nil else { throw NetworkFileError.exists }
        let node = newNode(mode: 0o120777, NetworkFileChanges(), for: user)
        node.target = target
        node.size = target.count
        try link(name, node, into: directory)
        return node
    }

    func makeDirectory(_ name: String, in number: Int, _ changes: NetworkFileChanges, for user: NetworkFileUser) throws -> Node {
        let directory = try writable(number, name, user)
        guard directory.entries![name] == nil else { throw NetworkFileError.exists }
        let node = newNode(mode: 0o40000 | (changes.mode ?? 0o755) & 0o7777, changes, for: user)
        node.entries = [:]
        directory.linkCount += 1
        try link(name, node, into: directory)
        return node
    }

    func addName(_ name: String, in number: Int, to file: Int, for user: NetworkFileUser) throws {
        let node = try existing(file), directory = try writable(number, name, user)
        guard !node.isDirectory, node.number != Self.swapFile else { throw NetworkFileError.notPermitted }
        guard directory.entries![name] == nil else { throw NetworkFileError.exists }
        node.linkCount += 1
        node.changeTime = .now
        try link(name, node, into: directory)
    }

    /// In a sticky directory everybody removes only what is his or, as in
    /// System V, what he can write. IRIX's ps(1) replaces root's file so.
    private func removable(_ name: String, from directory: Node, _ user: NetworkFileUser) throws -> Node {
        guard let entry = directory.entries![name] else { throw NetworkFileError.notFound }
        let node = try existing(entry.number)
        guard directory.mode & 0o1000 == 0 || [node.user, directory.user].contains(user.user) || allows(node, 2, user) else {
            throw NetworkFileError.accessDenied
        }
        return node
    }

    func remove(_ name: String, from number: Int, for user: NetworkFileUser) throws {
        let directory = try writable(number, name, user), node = try removable(name, from: directory, user)
        guard !node.isDirectory else { throw NetworkFileError.isADirectory }
        try unlink(name, node, from: directory)
    }

    func removeDirectory(_ name: String, from number: Int, for user: NetworkFileUser) throws {
        let directory = try writable(number, name, user), node = try removable(name, from: directory, user)
        guard try self.directory(node.number).entries!.isEmpty else { throw NetworkFileError.notEmpty }
        directory.linkCount -= 1
        try unlink(name, node, from: directory)
    }

    func rename(_ name: String, in number: Int, to newName: String, in newNumber: Int, for user: NetworkFileUser) throws {
        let source = try writable(number, name, user), destination = try writable(newNumber, newName, user)
        let node = try removable(name, from: source, user)
        if let there = destination.entries![newName].flatMap({ self.node($0.number) }) {
            // Two names of one file: nothing to do.
            if there === node { return }
            _ = try removable(newName, from: destination, user)
            guard there.isDirectory == node.isDirectory else { throw there.isDirectory ? NetworkFileError.isADirectory : .notADirectory }
        }
        if node.isDirectory {
            // Not into itself.
            var place = newNumber
            while place != Self.root {
                guard place != node.number else { throw NetworkFileError(status: 22) }
                place = try directory(place).parent
            }
            _ = try directory(node.number)
        }
        if let there = destination.entries![newName].flatMap({ self.node($0.number) }) {
            if there.isDirectory {
                guard try directory(there.number).entries!.isEmpty else { throw NetworkFileError.notEmpty }
                destination.linkCount -= 1
            }
            try unlink(newName, there, from: destination)
        }
        source.removeName(name)
        if node.isDirectory, source !== destination { source.linkCount -= 1; destination.linkCount += 1 }
        touch(source)
        node.changeTime = .now
        // The new name first: cut off between the two, the file has both.
        try link(newName, node, into: destination)
        try save(source, then: "U \(source.number) \(Self.text(name))\n")
    }

    /// On the Mac's disk, in bytes.
    var freeSpace: Int {
        var status = statfs()
        return statfs(folder, &status) == 0 ? Int(clamping: UInt64(status.f_bavail) * UInt64(status.f_bsize)) : 0
    }

    // MARK: As the source of a network boot

    /// Follows links.
    func find(_ path: String) -> Node? {
        var remaining = path.split(separator: "/").map(String.init), here = Self.root, linkCount = 0
        while !remaining.isEmpty {
            guard let next = try? lookup(remaining.removeFirst(), in: here, for: NetworkFileUser()) else { return nil }
            guard next.kind == 10 else { here = next.number; continue }
            linkCount += 1
            guard linkCount <= 16 else { return nil }
            let target = String(decoding: next.target, as: UTF8.self)
            if target.hasPrefix("/") { here = Self.root }
            remaining = target.split(separator: "/").map(String.init) + remaining
        }
        return node(here)
    }

    /// A file as it is when it is read.
    private final class OpenFile: NetworkBootFile {
        let tree: DisklessFileTree, node: Node, size: Int
        init(tree: DisklessFileTree, node: Node) { (self.tree, self.node, size) = (tree, node, node.size) }
        func read(at offset: Int, count: Int) -> [UInt8] { tree.content(of: node, at: offset, count: count) }
    }

    public func entry(at path: String) -> NetworkBootEntry? {
        guard let node = find(path), node.isDirectory || node.kind == 8 else { return nil }
        return NetworkBootEntry(isDirectory: node.isDirectory, size: node.size, permissions: node.mode & 0o777,
                                modificationTime: Int(node.modificationTime.seconds), identifier: node.number)
    }
    public func names(in path: String) -> [String]? { find(path).flatMap { try? directory($0.number).entries!.keys.sorted() } }
    public func open(_ path: String) -> NetworkBootFile? { find(path).flatMap { $0.kind == 8 ? OpenFile(tree: self, node: $0) : nil } }
}

private extension Array where Element == (cookie: Int, name: String) {
    /// The first index whose cookie satisfies a condition that stays true.
    func partition(_ isAfter: (Int) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            if isAfter(self[middle].cookie) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
