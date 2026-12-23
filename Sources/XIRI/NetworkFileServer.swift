// NetworkFileServer.swift
// Sun remote procedure calls over UDP: the port mapper, mount, and the network
// file system, version 2; and for an Indigo without a disk bootparams, its
// name and where its root, /sbin and paging space are. The files are those of
// such a machine (DisklessFileTree), a folder of the Mac (SharedFolderTree),
// which the guest mounts as /mac, or both.
// Written from RFC 1057 and 1094 and from what IRIX 5.3's kernel (nfs_rmount)
// and mount(1M) send. Every answer is one datagram.

import Foundation

/// Reads the big-endian words and padded strings of XDR (RFC 1014).
struct ExternalDataReader {
    struct Truncated: Error {}
    private let bytes: [UInt8]
    private var offset = 0
    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func fixed(_ count: Int) throws -> [UInt8] {
        let padded = (count + 3) & ~3
        guard count >= 0, count <= bytes.count, offset + padded <= bytes.count else { throw Truncated() }
        defer { offset += padded }
        return Array(bytes[offset..<offset + count])
    }
    mutating func word() throws -> UInt32 { try fixed(4).reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func opaque() throws -> [UInt8] { try fixed(Int(word())) }
    mutating func string() throws -> String { String(decoding: try opaque(), as: UTF8.self) }
}

struct ExternalDataWriter {
    private(set) var bytes = [UInt8]()
    mutating func word(_ value: UInt32) { for shift: UInt32 in [24, 16, 8, 0] { bytes.append(UInt8(truncatingIfNeeded: value >> shift)) } }
    mutating func word(_ value: Int) { word(UInt32(truncatingIfNeeded: value)) }
    mutating func fixed(_ value: [UInt8]) { bytes += value + [UInt8](repeating: 0, count: -value.count & 3) }
    mutating func opaque(_ value: [UInt8]) { word(value.count); fixed(value) }
    mutating func append(_ other: ExternalDataWriter) { bytes += other.bytes }
}

public final class NetworkFileServer {
    private let tree: DisklessFileTree?
    private let share: SharedFolderTree?
    private let address: IPv4Address
    private let report: (String) -> Void

    private enum Program { static let portMapper: UInt32 = 100000, files: UInt32 = 100003, mount: UInt32 = 100005, bootParameters: UInt32 = 100026 }
    /// The port of each program and its only version; NFS has a fixed one.
    private static let ports: [UInt32: (port: UInt16, version: UInt32)] = [
        Program.portMapper: (111, 2), Program.files: (2049, 2), Program.mount: (1011, 1), Program.bootParameters: (1012, 1)
    ]
    static let largestTransfer = 8192

    /// `report` tells of mounts, for the person at the Mac.
    /// Nil when the shared folder cannot be opened.
    public init?(tree: DisklessFileTree? = nil, sharedFolder: String? = nil, sharesReadOnly: Bool = false,
                 address: IPv4Address = UserModeNetwork.gateway, report: @escaping (String) -> Void = { _ in }) {
        share = sharedFolder.flatMap { SharedFolderTree(path: $0, isReadOnly: sharesReadOnly) }
        (self.tree, self.address, self.report) = (tree, address, report)
        guard sharedFolder == nil || share != nil else { return nil }
    }

    /// Without a machine to start nobody asks for its parameters.
    private func port(of program: UInt32) -> (port: UInt16, version: UInt32)? {
        program == Program.bootParameters && tree == nil ? nil : Self.ports[program]
    }

    func serves(port: UInt16) -> Bool { Self.ports.values.contains { $0.port == port } }

    // MARK: Remote procedure calls

    private enum Refusal: Error { case unknownProcedure }
    /// Answers to calls that must not be carried out twice, by port and
    /// transaction: the guest repeats a call whose answer was slow.
    private var recentAnswers = [UInt64: [UInt8]](), recentCalls = [UInt64]()

    /// The answer to a datagram; nil for what is not a call.
    func answer(_ datagram: [UInt8], from guestPort: UInt16, to port: UInt16) -> [UInt8]? {
        var reader = ExternalDataReader(datagram)
        guard let transaction = try? reader.word(), (try? reader.word()) == 0, let version = try? reader.word(),
              let program = try? reader.word(), let programVersion = try? reader.word(), let procedure = try? reader.word(),
              let flavor = try? reader.word(), let credentials = try? reader.opaque(), (try? reader.word()) != nil,
              (try? reader.opaque()) != nil else { return nil }
        var reply = ExternalDataWriter()
        reply.word(transaction); reply.word(1)
        guard version == 2 else {
            // Denied: only version 2 of the protocol.
            for value: UInt32 in [1, 0, 2, 2] { reply.word(value) }
            return reply.bytes
        }
        for value: UInt32 in [0, 0, 0] { reply.word(value) }
        guard let known = self.port(of: program), known.port == port else { reply.word(UInt32(1)); return reply.bytes }
        guard known.version == programVersion else {
            for value in [2, known.version, known.version] { reply.word(value) }
            return reply.bytes
        }
        let key = UInt64(guestPort) << 32 | UInt64(transaction)
        // Procedures that change names.
        let changesNames = program == Program.files && (9...15).contains(procedure)
        if changesNames, let answer = recentAnswers[key] { return answer }
        do {
            var result = ExternalDataWriter()
            switch program {
            case Program.portMapper: try mapPort(procedure, &reader, &result)
            case Program.bootParameters: try answerBootParameters(procedure, &reader, &result)
            case Program.mount: try mount(procedure, &reader, &result)
            default: try serveFiles(procedure, &reader, &result, for: Self.user(flavor: flavor, credentials))
            }
            reply.word(UInt32(0))
            reply.append(result)
        } catch Refusal.unknownProcedure { reply.word(UInt32(3)) } catch { reply.word(UInt32(4)) }
        if changesNames {
            recentAnswers[key] = reply.bytes
            recentCalls.append(key)
            if recentCalls.count > 128 { recentAnswers[recentCalls.removeFirst()] = nil }
        }
        return reply.bytes
    }

    /// AUTH_UNIX names a user; anything else is nobody.
    private static func user(flavor: UInt32, _ credentials: [UInt8]) -> NetworkFileUser {
        var reader = ExternalDataReader(credentials)
        guard flavor == 1, (try? reader.word()) != nil, (try? reader.opaque()) != nil, let user = try? reader.word(),
              let group = try? reader.word(), let count = try? reader.word(), count <= 32 else {
            return NetworkFileUser(user: 0xfffe, group: 0xfffe)
        }
        return NetworkFileUser(user: user, group: group, groups: (0..<count).compactMap { _ in try? reader.word() })
    }

    private func mapPort(_ procedure: UInt32, _ call: inout ExternalDataReader, _ result: inout ExternalDataWriter) throws {
        switch procedure {
        case 0: break
        case 1, 2: result.word(UInt32(0)) // Nobody else registers here.
        case 3:
            let program = try call.word(), _ = try call.word(), transport = try call.word()
            result.word(transport == 17 ? UInt32(port(of: program)?.port ?? 0) : 0)
        case 4:
            for (program, known) in Self.ports.sorted(by: { $0.key < $1.key }) where port(of: program) != nil {
                for value in [1, program, known.version, 17, UInt32(known.port)] { result.word(value) }
            }
            result.word(UInt32(0))
        default: throw Refusal.unknownProcedure
        }
    }

    // MARK: Boot parameters

    private var guestName: String {
        let name = tree?.open("/etc/sys_id").map { String(decoding: $0.read(at: 0, count: 64), as: UTF8.self) } ?? ""
        return name.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "IRIS"
    }

    private func writeAddress(_ result: inout ExternalDataWriter) {
        // An Internet address; each byte is a number of its own.
        result.word(UInt32(1))
        for shift: UInt32 in [24, 16, 8, 0] { result.word((address.value >> shift) & 255) }
    }

    private func answerBootParameters(_ procedure: UInt32, _ call: inout ExternalDataReader, _ result: inout ExternalDataWriter) throws {
        switch procedure {
        case 0: break
        case 1:
            // Who am I: a name, a domain and a router.
            result.opaque(Array(guestName.utf8))
            result.opaque([])
            writeAddress(&result)
        case 2:
            _ = try call.string()
            let key = try call.string()
            let path = ["root": "/", "sbin": "/sbin", "swap": Self.swapPath][key] ?? ""
            result.opaque(Array("xiri".utf8))
            writeAddress(&result)
            result.opaque(Array(path.utf8))
        default: throw Refusal.unknownProcedure
        }
    }

    // MARK: Mounting

    /// Shadows the empty directory the guest mounts it on.
    private static let swapPath = "/swap"

    private static let sharePath = "/mac"

    private func directoryHandle(_ path: String) -> [UInt8]? {
        if let share, path == Self.sharePath || path.hasPrefix(Self.sharePath + "/") {
            guard let node = share.find(String(path.dropFirst(Self.sharePath.count))), node.isDirectory else { return nil }
            return Self.handle(node.number, of: SharedFolderTree.self)
        }
        guard let node = path == Self.swapPath ? tree?.node(DisklessFileTree.swapDirectory) : tree?.find(path), node.isDirectory else { return nil }
        return Self.handle(node.number, of: DisklessFileTree.self)
    }

    private func mount(_ procedure: UInt32, _ call: inout ExternalDataReader, _ result: inout ExternalDataWriter) throws {
        switch procedure {
        case 0, 3, 4: break
        case 1:
            let path = try call.string()
            guard let handle = directoryHandle(path) else {
                report("the guest asked to mount \(path), which is not there")
                result.word(UInt32(2))
                return
            }
            report("the guest mounts \(path)")
            result.word(UInt32(0))
            result.fixed(handle)
        case 2: result.word(UInt32(0)) // Nobody is remembered.
        case 5:
            for path in (tree == nil ? [] : ["/", Self.swapPath]) + (share == nil ? [] : [Self.sharePath]) {
                result.word(UInt32(1))
                result.opaque(Array(path.utf8))
                result.word(UInt32(0))
            }
            result.word(UInt32(0))
        default: throw Refusal.unknownProcedure
        }
    }

    // MARK: Files

    static func handle<Tree: NetworkFileTree>(_ number: Int, of tree: Tree.Type) -> [UInt8] {
        var writer = ExternalDataWriter()
        writer.fixed(Tree.handleMark)
        writer.word(number)
        return writer.bytes + [UInt8](repeating: 0, count: 32 - writer.bytes.count)
    }

    /// Zero, no file's number, for a handle that is not this tree's.
    private static func number<Tree: NetworkFileTree>(_ handle: [UInt8], of tree: Tree.Type) -> Int {
        handle.starts(with: Tree.handleMark) ? handle[16..<20].reduce(0) { $0 << 8 | Int($1) } : 0
    }

    private static func time(_ call: inout ExternalDataReader) throws -> NetworkFileTime? {
        let seconds = try call.word(), microseconds = try call.word()
        return seconds == .max ? nil : NetworkFileTime(seconds: seconds, microseconds: microseconds == .max ? 0 : microseconds)
    }

    private static func changes(_ call: inout ExternalDataReader) throws -> NetworkFileChanges {
        func value(_ word: UInt32) -> UInt32? { word == .max ? nil : word }
        var changes = NetworkFileChanges()
        changes.mode = value(try call.word()).map { UInt16(truncatingIfNeeded: $0) }
        // Some systems send half of "unchanged".
        if changes.mode == 0xffff { changes.mode = nil }
        changes.user = value(try call.word())
        changes.group = value(try call.word())
        changes.size = value(try call.word()).map { Int($0) }
        changes.accessTime = try time(&call)
        changes.modificationTime = try time(&call)
        return changes
    }

    private func writeAttributes(_ node: some NetworkFileNode, _ result: inout ExternalDataWriter) {
        // A pipe is a character device without a number.
        let isPipe = node.kind == 1
        let type: UInt32 = [1: 4, 2: 4, 4: 2, 6: 3, 8: 1, 10: 5, 12: 6][node.kind] ?? 0
        result.word(type)
        result.word(UInt32(isPipe ? 0o20000 | node.mode & 0o7777 : node.mode))
        result.word(node.linkCount)
        result.word(node.user)
        result.word(node.group)
        result.word(node.isDirectory ? max(512, node.size) : node.size)
        result.word(Self.largestTransfer)
        result.word(isPipe ? .max : node.device)
        result.word((node.size + 511) / 512)
        result.word(node.fileSystem)
        result.word(node.fileNumber)
        for time in [node.accessTime, node.modificationTime, node.changeTime] {
            result.word(time.seconds)
            result.word(time.microseconds)
        }
    }

    private func serveFiles(_ procedure: UInt32, _ call: inout ExternalDataReader, _ result: inout ExternalDataWriter,
                            for user: NetworkFileUser) throws {
        guard procedure != 0, procedure != 7 else { return }
        var answer = ExternalDataWriter()
        do {
            guard (1...17).contains(procedure), procedure != 3 else { throw Refusal.unknownProcedure }
            let handle = try call.fixed(32)
            if let share, handle.starts(with: SharedFolderTree.handleMark) {
                try carryOut(procedure, on: handle, in: share, &call, &answer, for: user)
            } else if let tree {
                try carryOut(procedure, on: handle, in: tree, &call, &answer, for: user)
            } else { throw NetworkFileError.stale }
            result.word(UInt32(0))
            result.append(answer)
        } catch let error as NetworkFileError { result.word(error.status) }
    }

    private func carryOut<Tree: NetworkFileTree>(_ procedure: UInt32, on handle: [UInt8], in tree: Tree, _ call: inout ExternalDataReader,
                                                 _ answer: inout ExternalDataWriter, for user: NetworkFileUser) throws {
        let number = Self.number(handle, of: Tree.self)
        func writeFile(_ node: Tree.Node) {
            answer.fixed(Self.handle(node.number, of: Tree.self))
            writeAttributes(node, &answer)
        }
        func readName() throws -> String { Tree.name(ofBytes: try call.opaque()) }
        func readNumber() throws -> Int { Self.number(try call.fixed(32), of: Tree.self) }
        switch procedure {
        case 1:
            guard let node = tree.node(number) else { throw NetworkFileError.stale }
            writeAttributes(node, &answer)
        case 2: writeAttributes(try tree.change(number, try Self.changes(&call), for: user), &answer)
        case 4: writeFile(try tree.lookup(try readName(), in: number, for: user))
        case 5:
            guard let node = tree.node(number) else { throw NetworkFileError.stale }
            guard node.kind == 10 else { throw NetworkFileError.failed }
            answer.opaque(node.target)
        case 6:
            let offset = Int(try call.word()), count = Int(try call.word())
            let bytes = try tree.read(number, at: offset, count: min(count, Self.largestTransfer), for: user)
            guard let node = tree.node(number) else { throw NetworkFileError.stale }
            writeAttributes(node, &answer)
            answer.opaque(bytes)
        case 8:
            _ = try call.word()
            let offset = Int(try call.word())
            _ = try call.word()
            writeAttributes(try tree.write(try call.opaque(), to: number, at: offset, for: user), &answer)
        case 9:
            let name = try readName()
            var changes = try Self.changes(&call), device: UInt32 = 0
            // Devices came later: their number arrives as the size.
            if let kind = changes.mode.map({ $0 >> 12 }), kind == 2 || kind == 6 {
                device = UInt32(truncatingIfNeeded: changes.size ?? Int(UInt32.max))
                if kind == 2, device == .max { changes.mode = 0o10000 | changes.mode! & 0o7777; device = 0 }
                changes.size = nil
            }
            writeFile(try tree.create(name, in: number, changes, device: device, for: user))
        case 10: try tree.remove(try readName(), from: number, for: user)
        case 11:
            let name = try readName(), other = try readNumber()
            try tree.rename(name, in: number, to: try readName(), in: other, for: user)
        case 12:
            let directory = try readNumber()
            try tree.addName(try readName(), in: directory, to: number, for: user)
        case 13:
            let name = try readName()
            _ = try tree.makeLink(name, in: number, to: try call.opaque(), for: user)
        case 14:
            let name = try readName()
            writeFile(try tree.makeDirectory(name, in: number, try Self.changes(&call), for: user))
        case 15: try tree.removeDirectory(try readName(), from: number, for: user)
        case 16:
            let cookie = Int(try call.word()), limit = min(Int(try call.word()), Self.largestTransfer)
            let entries = try tree.list(number, after: cookie, for: user)
            var isWhole = entries.count < 1024
            for entry in entries {
                let name = Tree.bytes(ofName: entry.name)
                // With the status and the two words at the end.
                guard answer.bytes.count + 16 + (name.count + 3) & ~3 + 12 <= limit else { isWhole = false; break }
                answer.word(UInt32(1))
                answer.word(entry.number)
                answer.opaque(name)
                answer.word(entry.cookie)
            }
            answer.word(UInt32(0))
            answer.word(UInt32(isWhole ? 1 : 0))
        default:
            // Two gigabytes at most, which every program can count.
            let blocks = tree.freeSpace / 4096
            for value in [Self.largestTransfer, 4096, 1 << 19, min(blocks, 1 << 18), min(blocks, 1 << 18)] { answer.word(value) }
        }
    }
}

// MARK: Saved states

extension NetworkFileServer {
    func transferState(_ state: MachineState) {
        state("recentAnswers", &recentAnswers)
        state("recentCalls", &recentCalls)
        // A folder shared only since then starts anew.
        guard let share, !state.isLoading || state.contains(group: "share") else { return }
        state.group("share") { share.transferState(state) }
    }
}
