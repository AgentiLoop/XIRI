import XCTest
@testable import XIRI

/// A folder of the Mac as the guest's /mac.
final class SharedFolderTests: XCTestCase {
    private var outside = "", folder = ""
    private let guest = NetworkFileUser(user: 998, group: 998)
    private var tree: SharedFolderTree!

    override func setUpWithError() throws {
        outside = NSTemporaryDirectory() + "xiri-share-\(UUID().uuidString)"
        folder = outside + "/folder"
        try FileManager.default.createDirectory(atPath: folder + "/sub", withIntermediateDirectories: true)
        try "secret".write(toFile: outside + "/secret", atomically: false, encoding: .utf8)
        try "hello".write(toFile: folder + "/file", atomically: false, encoding: .utf8)
        tree = try XCTUnwrap(SharedFolderTree(path: folder))
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: outside) }

    private func lookup(_ path: String) throws -> SharedFolderTree.Node {
        var node = try XCTUnwrap(tree.node(SharedFolderTree.root))
        for name in path.split(separator: "/") { node = try tree.lookup(String(name), in: node.number, for: guest) }
        return node
    }
    private func text(_ number: Int) throws -> String { String(decoding: try tree.read(number, at: 0, count: 8192, for: guest), as: UTF8.self) }
    private func hostText(_ name: String) -> String? { try? String(contentsOfFile: folder + "/" + name, encoding: .utf8) }
    private func refused(_ error: NetworkFileError, _ body: @autoclosure () throws -> Any, line: UInt = #line) {
        XCTAssertThrowsError(try body(), line: line) { XCTAssertEqual($0 as? NetworkFileError, error, line: line) }
    }
    private func permissions(_ name: String) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: folder + "/" + name)[.posixPermissions] as? Int)
    }

    func testFilesAreReadAndWrittenInPlace() throws {
        let file = try lookup("file")
        XCTAssertEqual(try text(file.number), "hello")
        XCTAssertEqual(file.mode, 0o100666, "every user of the guest has the rights of the person at the Mac")
        XCTAssertEqual(try tree.write(Array("J".utf8), to: file.number, at: 0, for: guest).size, 5)
        XCTAssertEqual(hostText("file"), "Jello")
        let new = try tree.create("new", in: 2, NetworkFileChanges(mode: 0o100666, size: 0), device: 0, for: guest)
        try tree.write([65, 66], to: new.number, at: 1, for: guest)
        XCTAssertEqual(hostText("new"), "\0AB")
        XCTAssertEqual(try permissions("new"), 0o644, "others on the Mac may not write")
        try tree.change(new.number, NetworkFileChanges(size: 2, modificationTime: NetworkFileTime(seconds: 631_152_000)), for: guest)
        XCTAssertEqual(hostText("new"), "\0A")
        XCTAssertEqual(try lookup("new").modificationTime.seconds, 631_152_000)
        // tar closes a file to writing before it writes.
        try tree.change(new.number, NetworkFileChanges(mode: 0o444), for: guest)
        try tree.write([67], to: new.number, at: 2, for: guest)
        XCTAssertEqual(hostText("new"), "\0AC")
        XCTAssertEqual(try permissions("new"), 0o444)
    }

    func testNothingOutsideCanBeReached() throws {
        let sub = try lookup("sub"), inner = try tree.create("secret", in: sub.number, NetworkFileChanges(), device: 0, for: guest)
        XCTAssertEqual(try tree.lookup("..", in: 2, for: guest).number, 2)
        for name in ["../secret", "sub/secret", "/etc/passwd"] { refused(.notFound, try tree.lookup(name, in: 2, for: guest)) }
        for name in ["../x", "..", ".", "", "a/b", "a\0b"] { refused(.accessDenied, try tree.create(name, in: 2, NetworkFileChanges(), device: 0, for: guest)) }
        // A link out is only a link.
        let link = try tree.makeLink("out", in: 2, to: Array("..".utf8), for: guest)
        XCTAssertEqual(link.target, Array("..".utf8))
        XCTAssertThrowsError(try tree.lookup("secret", in: link.number, for: guest))
        XCTAssertThrowsError(try tree.list(link.number, after: 0, for: guest))
        XCTAssertThrowsError(try tree.create("x", in: link.number, NetworkFileChanges(), device: 0, for: guest))
        let file = try tree.makeLink("escape", in: 2, to: Array("../secret".utf8), for: guest)
        XCTAssertThrowsError(try tree.read(file.number, at: 0, count: 9, for: guest))
        XCTAssertThrowsError(try tree.write([1], to: file.number, at: 0, for: guest))
        // Nor when a directory gives way to a link behind a number in use.
        try FileManager.default.moveItem(atPath: folder + "/sub", toPath: folder + "/moved")
        try FileManager.default.createSymbolicLink(atPath: folder + "/sub", withDestinationPath: "..")
        XCTAssertThrowsError(try tree.read(inner.number, at: 0, count: 9, for: guest))
        XCTAssertThrowsError(try tree.write([1], to: inner.number, at: 0, for: guest))
        XCTAssertThrowsError(try tree.remove("secret", from: sub.number, for: guest))
        XCTAssertEqual(try String(contentsOfFile: outside + "/secret", encoding: .utf8), "secret")
        XCTAssertNil(tree.find("/../secret")); XCTAssertNil(tree.find("/out/secret"))
    }

    func testNumbersFollowRenamesAndReplacedFiles() throws {
        let directory = try tree.makeDirectory("a", in: 2, NetworkFileChanges(mode: 0o755), for: guest)
        let file = try tree.create("f", in: directory.number, NetworkFileChanges(), device: 0, for: guest)
        try tree.write(Array("one".utf8), to: file.number, at: 0, for: guest)
        try tree.rename("a", in: 2, to: "b", in: lookup("sub").number, for: guest)
        XCTAssertEqual(try text(file.number), "one")
        XCTAssertEqual(try lookup("sub/b/f").number, file.number)
        XCTAssertEqual(hostText("sub/b/f"), "one")
        // As editors on the Mac save: a new file under the old name.
        try "second".write(toFile: folder + "/sub/b/f", atomically: true, encoding: .utf8)
        XCTAssertEqual(try text(file.number), "second")
        // Over another file, which is gone then.
        let old = try lookup("file")
        try tree.rename("f", in: directory.number, to: "file", in: 2, for: guest)
        refused(.stale, try tree.read(old.number, at: 0, count: 1, for: guest))
        XCTAssertEqual(try text(file.number), "second")
        try tree.remove("file", from: 2, for: guest)
        XCTAssertNil(tree.node(file.number))
        refused(.stale, try tree.read(file.number, at: 0, count: 1, for: guest))
    }

    func testCapitalsAreToldApart() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: folder + "/FILE"), "a volume that tells them apart itself")
        refused(.notFound, try tree.lookup("FILE", in: 2, for: guest))
        refused(.exists, try tree.create("File", in: 2, NetworkFileChanges(size: 0), device: 0, for: guest))
        refused(.notFound, try tree.remove("fiLe", from: 2, for: guest))
        _ = try tree.create("other", in: 2, NetworkFileChanges(), device: 0, for: guest)
        refused(.exists, try tree.rename("other", in: 2, to: "FILE", in: 2, for: guest))
        XCTAssertEqual(hostText("file"), "hello")
        XCTAssertNoThrow(try tree.rename("file", in: 2, to: "File", in: 2, for: guest))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(), ["File", "other", "sub"])
    }

    func testNamesInTheCharactersOfIRIX() throws {
        XCTAssertEqual(SharedFolderTree.bytes(ofName: "cafe\u{301}"), [0x63, 0x61, 0x66, 0xe9])
        XCTAssertEqual(SharedFolderTree.name(ofBytes: [0x63, 0x61, 0x66, 0xe9]), "café")
        for name in ["日本", "Ã©", "plain", "Ünï", "a€"] { XCTAssertEqual(SharedFolderTree.name(ofBytes: SharedFolderTree.bytes(ofName: name)), name) }
        try "x".write(toFile: folder + "/cafe\u{301}", atomically: false, encoding: .utf8)
        XCTAssertEqual(try lookup(SharedFolderTree.name(ofBytes: [0x63, 0x61, 0x66, 0xe9])).size, 1)
    }

    func testListingsInStepsMissNothing() throws {
        for index in 0..<50 { _ = try tree.create("n\(index)", in: 2, NetworkFileChanges(), device: 0, for: guest) }
        var names = [String](), cookie = 0
        while case let entries = try tree.list(2, after: cookie, for: guest), !entries.isEmpty {
            for entry in entries.prefix(7) {
                names.append(entry.name); cookie = entry.cookie
                if entry.name.hasPrefix("n") { try tree.remove(entry.name, from: 2, for: guest) }
            }
        }
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertEqual(names.count, 54)
        XCTAssertEqual(try tree.list(2, after: 0, for: guest).map { $0.name }, [".", "..", "file", "sub"])
        XCTAssertEqual(try tree.list(2, after: 0, for: guest)[2].number, Int(try lookup("file").fileNumber))
    }

    func testOnlyFilesAndNothingInAReadOnlyShare() throws {
        for mode in [0o20666, 0o60600, 0o10600] as [UInt16] { refused(.notPermitted, try tree.create("d", in: 2, NetworkFileChanges(mode: mode), device: 1, for: guest)) }
        // Reading a pipe must not wait for its other end.
        XCTAssertEqual(mkfifo(folder + "/pipe", 0o600), 0)
        XCTAssertThrowsError(try tree.read(lookup("pipe").number, at: 0, count: 1, for: guest))
        tree = SharedFolderTree(path: folder, isReadOnly: true)
        let file = try lookup("file")
        XCTAssertEqual(file.mode, 0o100444)
        XCTAssertEqual(try text(file.number), "hello")
        refused(.readOnly, try tree.write([1], to: file.number, at: 0, for: guest))
        refused(.readOnly, try tree.change(file.number, NetworkFileChanges(mode: 0o777), for: guest))
        refused(.readOnly, try tree.create("x", in: 2, NetworkFileChanges(), device: 0, for: guest))
        refused(.readOnly, try tree.remove("file", from: 2, for: guest))
        refused(.readOnly, try tree.rename("file", in: 2, to: "x", in: 2, for: guest))
        refused(.readOnly, try tree.makeDirectory("x", in: 2, NetworkFileChanges(), for: guest))
        refused(.readOnly, try tree.removeDirectory("sub", from: 2, for: guest))
        refused(.readOnly, try tree.makeLink("x", in: 2, to: [65], for: guest))
        refused(.readOnly, try tree.addName("x", in: 2, to: file.number, for: guest))
        XCTAssertNil(SharedFolderTree(path: folder + "/file")); XCTAssertNil(SharedFolderTree(path: folder + "/none"))
    }

    /// mount(1M), then a look inside, without a machine to start.
    func testTheServerOffersItAsMac() throws {
        let server = try XCTUnwrap(NetworkFileServer(sharedFolder: folder))
        func call(_ program: UInt32, _ version: UInt32, _ procedure: UInt32, _ port: UInt16, _ write: (inout ExternalDataWriter) -> Void) throws -> ExternalDataReader {
            var request = ExternalDataWriter()
            for value in [9, 0, 2, program, version, procedure, 0, 0, 0, 0] { request.word(value) }
            write(&request)
            var reply = ExternalDataReader(try XCTUnwrap(server.answer(request.bytes, from: 700, to: port)))
            XCTAssertEqual(try (0..<6).map { _ in try reply.word() }, [9, 1, 0, 0, 0, 0])
            return reply
        }
        var reply = try call(100000, 2, 3, 111) { for value: UInt32 in [100026, 1, 17, 0] { $0.word(value) } }
        XCTAssertEqual(try reply.word(), 0, "no boot parameters")
        for (path, status) in [("/", 2), ("/macs", 2), ("/mac/file", 2), ("/mac/sub", 0), ("/mac", 0)] as [(String, UInt32)] {
            reply = try call(100005, 1, 1, 1011) { $0.opaque(Array(path.utf8)) }
            XCTAssertEqual(try reply.word(), status, path)
        }
        let root = try reply.fixed(32)
        reply = try call(100003, 2, 4, 2049) { $0.fixed(root); $0.opaque(Array("file".utf8)) }
        XCTAssertEqual(try reply.word(), 0)
        let file = try reply.fixed(32)
        reply = try call(100003, 2, 6, 2049) { $0.fixed(file); for value: UInt32 in [1, 100, 0] { $0.word(value) } }
        _ = try (0..<18).map { _ in try reply.word() }
        XCTAssertEqual(try reply.string(), "ello")
        // A handle of a diskless machine's file means nothing here.
        reply = try call(100003, 2, 1, 2049) { $0.fixed(NetworkFileServer.handle(2, of: DisklessFileTree.self)) }
        XCTAssertEqual(try reply.word(), 70)
        XCTAssertNil(NetworkFileServer(sharedFolder: folder + "/none"))
    }
}
