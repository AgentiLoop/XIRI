// NetworkFileTree.swift
// What the network file server serves: the root of a machine without a disk
// (DisklessFileTree) or a folder of the Mac (SharedFolderTree).

struct NetworkFileError: Error, Equatable {
    /// The status NFS version 2 (RFC 1094) has for it.
    let status: UInt32
    static let notPermitted = NetworkFileError(status: 1), notFound = NetworkFileError(status: 2), failed = NetworkFileError(status: 5)
    static let accessDenied = NetworkFileError(status: 13), exists = NetworkFileError(status: 17), notADirectory = NetworkFileError(status: 20)
    static let isADirectory = NetworkFileError(status: 21), tooLarge = NetworkFileError(status: 27), noSpace = NetworkFileError(status: 28)
    static let readOnly = NetworkFileError(status: 30)
    static let nameTooLong = NetworkFileError(status: 63), notEmpty = NetworkFileError(status: 66), stale = NetworkFileError(status: 70)
}

protocol NetworkFileNode {
    /// What handles name it by, and what its users see as its inode number.
    var number: Int { get }
    var fileNumber: UInt32 { get }
    var fileSystem: UInt32 { get }
    /// With the kind of file in the top four bits, as IRIX has it.
    var mode: UInt16 { get }
    var linkCount: Int { get }
    var user: UInt32 { get }
    var group: UInt32 { get }
    var device: UInt32 { get }
    var size: Int { get }
    var accessTime: NetworkFileTime { get }
    var modificationTime: NetworkFileTime { get }
    var changeTime: NetworkFileTime { get }
    /// Where a link leads.
    var target: [UInt8] { get }
}

extension NetworkFileNode {
    var kind: UInt16 { mode >> 12 }
    var isDirectory: Bool { kind == 4 }
}

protocol NetworkFileTree: AnyObject {
    associatedtype Node: NetworkFileNode
    /// Sixteen bytes that begin the handles of its files.
    static var handleMark: [UInt8] { get }
    static func name(ofBytes bytes: [UInt8]) -> String
    static func bytes(ofName name: String) -> [UInt8]

    func node(_ number: Int) -> Node?
    func lookup(_ name: String, in number: Int, for user: NetworkFileUser) throws -> Node
    func read(_ number: Int, at offset: Int, count: Int, for user: NetworkFileUser) throws -> [UInt8]
    func list(_ number: Int, after cookie: Int, for user: NetworkFileUser) throws -> [(number: Int, name: String, cookie: Int)]
    var freeSpace: Int { get }

    func write(_ bytes: [UInt8], to number: Int, at offset: Int, for user: NetworkFileUser) throws -> Node
    func change(_ number: Int, _ changes: NetworkFileChanges, for user: NetworkFileUser) throws -> Node
    func create(_ name: String, in number: Int, _ changes: NetworkFileChanges, device: UInt32, for user: NetworkFileUser) throws -> Node
    func makeLink(_ name: String, in number: Int, to target: [UInt8], for user: NetworkFileUser) throws -> Node
    func makeDirectory(_ name: String, in number: Int, _ changes: NetworkFileChanges, for user: NetworkFileUser) throws -> Node
    func addName(_ name: String, in number: Int, to file: Int, for user: NetworkFileUser) throws
    func remove(_ name: String, from number: Int, for user: NetworkFileUser) throws
    func removeDirectory(_ name: String, from number: Int, for user: NetworkFileUser) throws
    func rename(_ name: String, in number: Int, to newName: String, in newNumber: Int, for user: NetworkFileUser) throws
}

extension NetworkFileTree {
    static func name(ofBytes bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }
    static func bytes(ofName name: String) -> [UInt8] { Array(name.utf8) }
}
