import XCTest
@testable import XIRI

/// A machine without a disk: the tree over a read-only image, and the calls
/// IRIX's kernel makes for it.
final class DisklessTests: XCTestCase {
    private var folder = "", image = "", changes = ""
    private let root = NetworkFileUser(), guest = NetworkFileUser(user: 998, group: 998)

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "xiri-diskless-\(UUID().uuidString)"
        (image, changes) = (folder + "/irix.img", folder + "/changes")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try writeImage()
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: folder) }

    /// An installed system of a few files: a file system without a volume header.
    private func writeImage() throws {
        var bytes = [UInt8](repeating: 0, count: 200 * 512)
        func put(_ offset: Int, _ value: Int, _ count: Int) {
            for index in 0..<count { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * (count - 1 - index))) }
        }
        for (offset, value, count) in [(0, 200, 4), (4, 4, 4), (8, 190, 4), (12, 6, 2), (18, 1, 2), (28, 0x0007_2959, 4)] { put(512 + offset, value, count) }
        var nextBlock = 20
        func inode(_ index: Int, _ mode: Int, _ content: [UInt8], links: Int = 1) {
            let place = 4 * 512 + index * 128
            put(place, mode, 2); put(place + 2, links, 2); put(place + 8, content.count, 4); put(place + 16, 784_000_000, 4)
            put(place + 28, 1, 2); put(place + 32, nextBlock, 4); put(place + 36, ((content.count + 511) / 512) << 24, 4)
            bytes.replaceSubrange(nextBlock * 512..<nextBlock * 512 + content.count, with: content)
            nextBlock += (content.count + 511) / 512
        }
        func directory(_ index: Int, parent: Int, mode: Int = 0o40755, _ names: [(String, Int)]) {
            var block = [UInt8](repeating: 0, count: 512), offset = 100
            block[0] = 0xbe; block[1] = 0xef; block[3] = UInt8(names.count + 2)
            for (slot, (name, number)) in ([(".", index), ("..", parent)] + names).enumerated() {
                block[4 + slot] = UInt8(offset / 2)
                block[offset + 3] = UInt8(number); block[offset + 4] = UInt8(name.utf8.count)
                block.replaceSubrange(offset + 5..<offset + 5 + name.utf8.count, with: Array(name.utf8))
                offset += (6 + name.utf8.count) & ~1
            }
            inode(index, mode, block, links: 2)
        }
        directory(2, parent: 2, [("unix", 3), ("sbin", 4), ("usr", 5), ("etc", 6), ("tmp", 7), ("dev", 8)])
        inode(3, 0o100755, (0..<20000).map { UInt8(truncatingIfNeeded: $0 / 7) }, links: 1)
        directory(4, parent: 2, [("init", 9)])
        directory(5, parent: 2, [("sbin", 10)])
        directory(6, parent: 2, [("hosts", 11), ("sys_id", 12)])
        directory(7, parent: 2, mode: 0o41777, [])
        directory(8, parent: 2, [("null", 13), ("root", 14)])
        inode(9, 0o100755, [1, 2, 3])
        directory(10, parent: 5, [])
        inode(11, 0o100644, Array("127.0.0.1\tlocalhost\n192.0.2.1\tIRIS\n".utf8))
        inode(12, 0o100644, Array("IRIS\n".utf8))
        for (index, mode, old, new) in [(13, 0o20666, 0x0102, 0), (14, 0o60600, 0xffff, 0x0200_0010)] {
            let place = 4 * 512 + index * 128
            put(place, mode, 2); put(place + 2, 1, 2); put(place + 32, old, 2); put(place + 36, new, 4)
        }
        try Data(bytes).write(to: URL(fileURLWithPath: image))
    }

    private func open() throws -> DisklessFileTree { try DisklessFileTree(imagePath: image, changesFolder: changes) }
    private func text(_ tree: DisklessFileTree, _ path: String) -> String? {
        tree.open(path).map { String(decoding: $0.read(at: 0, count: $0.size), as: UTF8.self) }
    }

    // MARK: The tree

    func testTheImageShowsThroughAndIsPreparedOnce() throws {
        let original = try Data(contentsOf: URL(fileURLWithPath: image))
        var tree: DisklessFileTree! = try open()
        XCTAssertTrue(tree.isNew)
        XCTAssertEqual(tree.names(in: "/"), ["dev", "etc", "sbin", "swap", "tmp", "unix", "usr"])
        XCTAssertEqual(tree.open("/unix")?.read(at: 19990, count: 100).count, 10)
        XCTAssertEqual(tree.find("/dev/null")?.device, 0x0102)
        XCTAssertEqual(tree.find("/dev/root")?.device, 0x0200_0010)
        XCTAssertEqual(text(tree, "/etc/hosts"), "127.0.0.1\tlocalhost\n10.0.2.15\tIRIS\n")
        XCTAssertTrue(try XCTUnwrap(text(tree, "/etc/fstab")).hasPrefix("10.0.2.2:/ / nfs rw,hard,private 0 0\n"))
        // What the user changes stays changed.
        try tree.write(Array("10.0.2.99".utf8), to: tree.find("/etc/hosts")!.number, at: 0, for: root)
        tree = nil
        tree = try open()
        XCTAssertFalse(tree.isNew)
        XCTAssertTrue(try XCTUnwrap(text(tree, "/etc/hosts")).hasPrefix("10.0.2.99"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: image)), original, "the image is only read")
    }

    func testChangesOutliveARestartAndUnchangedNamesStay() throws {
        var tree: DisklessFileTree! = try open()
        let etc = tree.find("/etc")!.number, unix = tree.find("/unix")!.number
        let new = try tree.create("new file %", in: etc, NetworkFileChanges(mode: 0o640), for: root)
        try tree.write([7, 8, 9], to: new.number, at: 5000, for: root)
        try tree.write([255], to: unix, at: 10000, for: root)
        try tree.addName("vmunix", in: 2, to: unix, for: root)
        try tree.remove("sys_id", from: etc, for: root)
        _ = try tree.makeLink("link", in: 2, to: Array("etc/new file %".utf8), for: root)
        let directory = try tree.makeDirectory("a", in: 2, NetworkFileChanges(mode: 0o700), for: root)
        try tree.rename("hosts", in: etc, to: "moved", in: directory.number, for: root)
        try tree.rename("a", in: 2, to: "b", in: tree.find("/usr")!.number, for: root)
        _ = try tree.create("pipe", in: 2, NetworkFileChanges(mode: 0o10600), for: root)
        // Twice: the journal is written anew at each start.
        for _ in 0..<2 {
            tree = nil
            tree = try open()
            XCTAssertEqual(tree.names(in: "/"), ["dev", "etc", "link", "pipe", "sbin", "swap", "tmp", "unix", "usr", "vmunix"])
            XCTAssertEqual(tree.names(in: "/etc"), ["fstab", "new file %"])
            XCTAssertEqual(tree.names(in: "/dev"), ["null", "root"])
            XCTAssertEqual(tree.open("/link")?.read(at: 4999, count: 10), [0, 7, 8, 9])
            XCTAssertEqual(tree.find("/etc/new file %")?.mode, 0o100640)
            let kernel = try XCTUnwrap(tree.find("/vmunix"))
            XCTAssertEqual([kernel.linkCount, kernel.size, kernel.number], [2, 20000, unix])
            XCTAssertEqual(tree.open("/unix")?.read(at: 9999, count: 3), [UInt8(truncatingIfNeeded: 9999 / 7), 255, UInt8(truncatingIfNeeded: 10001 / 7)])
            XCTAssertNotNil(text(tree, "/usr/b/moved"))
            XCTAssertEqual(try tree.lookup("..", in: tree.find("/usr/b")!.number, for: root).number, tree.find("/usr")!.number)
            XCTAssertEqual(tree.find("/pipe")?.kind, 1)
        }
    }

    func testAMachineStoppedInTheMiddleOfALineStartsAgain() throws {
        var tree: DisklessFileTree! = try open()
        _ = try tree.create("one", in: 2, NetworkFileChanges(), for: root)
        tree = nil
        let journal = try FileHandle(forWritingTo: URL(fileURLWithPath: changes + "/journal"))
        try journal.seekToEnd()
        try journal.write(contentsOf: Data("L 2 16777300 tw".utf8))
        try journal.close()
        tree = try open()
        XCTAssertNotNil(tree.find("/one"))
        XCTAssertEqual(tree.names(in: "/")?.contains("tw"), false)
    }

    func testAFolderServesOneMachineAndOneStateOfTheImage() throws {
        var tree: DisklessFileTree? = try open()
        XCTAssertThrowsError(try open()) { XCTAssertTrue("\($0)".contains("in use"), "\($0)") }
        let other = try DisklessFileTree(imagePath: image, changesFolder: folder + "/other")
        _ = try tree!.create("mine", in: 2, NetworkFileChanges(), for: root)
        XCTAssertNil(other.find("/mine"))
        tree = nil
        // IRIX ran from the image itself in between.
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: image))
        try handle.seek(toOffset: 512 + 24)
        try handle.write(contentsOf: Data([1, 2, 3, 4]))
        try handle.close()
        XCTAssertThrowsError(try open()) { XCTAssertTrue("\($0)".contains("not in the state"), "\($0)") }
        XCTAssertThrowsError(try DisklessFileTree(imagePath: folder + "/none", changesFolder: changes))
    }

    func testUsersKeepToTheirRights() throws {
        let tree = try open(), tmp = tree.find("/tmp")!.number, etc = tree.find("/etc")!.number
        func refused(_ error: NetworkFileError, _ body: @autoclosure () throws -> Any, line: UInt = #line) {
            XCTAssertThrowsError(try body(), line: line) { XCTAssertEqual($0 as? NetworkFileError, error, line: line) }
        }
        refused(.accessDenied, try tree.create("x", in: etc, NetworkFileChanges(), for: guest))
        refused(.accessDenied, try tree.write([1], to: tree.find("/unix")!.number, at: 0, for: guest))
        refused(.notPermitted, try tree.change(tree.find("/unix")!.number, NetworkFileChanges(mode: 0o777), for: guest))
        refused(.notPermitted, try tree.create("d", in: tmp, NetworkFileChanges(mode: 0o20666), for: guest))
        let mine = try tree.create("mine", in: tmp, NetworkFileChanges(mode: 0o600, user: 0), for: guest)
        XCTAssertEqual(mine.user, 998, "nobody makes files of others")
        refused(.notPermitted, try tree.change(mine.number, NetworkFileChanges(user: 0), for: guest))
        // A sticky directory: another's file, but not one that he can write.
        _ = try tree.create("roots", in: tmp, NetworkFileChanges(mode: 0o644), for: root)
        _ = try tree.create("open", in: tmp, NetworkFileChanges(mode: 0o666), for: root)
        refused(.accessDenied, try tree.remove("roots", from: tmp, for: guest))
        XCTAssertNoThrow(try tree.rename("mine", in: tmp, to: "open", in: tmp, for: guest))
        XCTAssertEqual(tree.names(in: "/tmp"), ["open", "roots"])
    }

    func testDirectoriesRefuseWhatWouldBreakThem() throws {
        let tree = try open()
        let a = try tree.makeDirectory("a", in: 2, NetworkFileChanges(), for: root)
        let b = try tree.makeDirectory("b", in: a.number, NetworkFileChanges(), for: root)
        XCTAssertEqual(a.linkCount, 3)
        XCTAssertThrowsError(try tree.rename("a", in: 2, to: "c", in: b.number, for: root), "into itself")
        XCTAssertThrowsError(try tree.removeDirectory("a", from: 2, for: root)) { XCTAssertEqual($0 as? NetworkFileError, .notEmpty) }
        XCTAssertThrowsError(try tree.remove("a", from: 2, for: root))
        XCTAssertThrowsError(try tree.create("..", in: 2, NetworkFileChanges(), for: root))
        XCTAssertThrowsError(try tree.create("x/y", in: 2, NetworkFileChanges(), for: root))
        try tree.removeDirectory("b", from: a.number, for: root)
        XCTAssertEqual(a.linkCount, 2)
        XCTAssertNil(tree.node(b.number))
    }

    // MARK: Calls

    private var transaction: UInt32 = 100
    private func call(_ server: NetworkFileServer, _ program: UInt32, _ version: UInt32, _ procedure: UInt32, port: UInt16,
                      transaction given: UInt32? = nil, _ write: (inout ExternalDataWriter) -> Void = { _ in }) throws -> ExternalDataReader {
        var request = ExternalDataWriter()
        transaction += 1
        for value in [given ?? transaction, 0, 2, program, version, procedure, 1] { request.word(value) }
        var user = ExternalDataWriter()
        user.word(UInt32(0)); user.opaque(Array("IRIS".utf8)); for value: UInt32 in [0, 0, 1, 0] { user.word(value) }
        request.opaque(user.bytes); request.word(UInt32(0)); request.word(UInt32(0))
        write(&request)
        var reply = ExternalDataReader(try XCTUnwrap(server.answer(request.bytes, from: 1023, to: port)))
        XCTAssertEqual(try reply.word(), given ?? transaction)
        // Accepted, without a verifier, and carried out.
        XCTAssertEqual(try (0..<5).map { _ in try reply.word() }, [1, 0, 0, 0, 0])
        return reply
    }

    /// The calls of nfs_rmount in IRIX 5.3's kernel, in their order.
    func testTheKernelFindsItsRootAndPagingSpace() throws {
        let tree = try open(), server = NetworkFileServer(tree: tree)!
        func port(_ program: UInt32, _ transport: UInt32 = 17) throws -> UInt32 {
            var reply = try call(server, 100000, 2, 3, port: 111) { for value in [program, 1, transport, 0] { $0.word(value) } }
            return try reply.word()
        }
        let parameters = UInt16(try port(100026)), mount = UInt16(try port(100005))
        XCTAssertEqual(try port(100003), 2049); XCTAssertEqual(try port(100021), 0); XCTAssertEqual(try port(100005, 6), 0)
        var reply = try call(server, 100026, 1, 1, port: parameters) { for value: UInt32 in [1, 10, 0, 2, 15] { $0.word(value) } }
        XCTAssertEqual(try reply.string(), "IRIS")
        for (key, path) in [("root", "/"), ("swap", "/swap"), ("sbin", "/sbin"), ("dump", "")] {
            reply = try call(server, 100026, 1, 2, port: parameters) { $0.opaque(Array("IRIS".utf8)); $0.opaque(Array(key.utf8)) }
            _ = try reply.string()
            XCTAssertEqual(try (0..<5).map { _ in try reply.word() }, [1, 10, 0, 2, 2])
            XCTAssertEqual(try reply.string(), path)
        }
        reply = try call(server, 100005, 1, 1, port: mount) { $0.opaque(Array("/swap".utf8)) }
        XCTAssertEqual(try reply.word(), 0)
        let swap = try reply.fixed(32)
        reply = try call(server, 100003, 2, 4, port: 2049) { $0.fixed(swap); $0.opaque(Array("_swap".utf8)) }
        XCTAssertEqual(try reply.word(), 0)
        let file = try reply.fixed(32)
        XCTAssertEqual(try (0..<6).map { _ in try reply.word() }, [1, 0o101600, 1, 0, 0, UInt32(DisklessFileTree.swapSize)])
        // A page out and in again.
        let page = (0..<4096).map { UInt8(truncatingIfNeeded: $0 / 3) }
        reply = try call(server, 100003, 2, 8, port: 2049) { $0.fixed(file); for value in [0, 1 << 20, 4096] { $0.word(value) }; $0.opaque(page) }
        XCTAssertEqual(try reply.word(), 0)
        reply = try call(server, 100003, 2, 6, port: 2049) { $0.fixed(file); for value in [1 << 20, 4096, 0] { $0.word(value) } }
        XCTAssertEqual(try reply.word(), 0)
        _ = try (0..<17).map { _ in try reply.word() }
        XCTAssertEqual(try reply.opaque(), page)
        reply = try call(server, 100005, 1, 1, port: mount) { $0.opaque(Array("/nowhere".utf8)) }
        XCTAssertEqual(try reply.word(), 2)
    }

    func testDevicesArriveAsTheSizeAndListingsInSteps() throws {
        let tree = try open(), server = NetworkFileServer(tree: tree)!, top = NetworkFileServer.handle(2, of: DisklessFileTree.self)
        func create(_ name: String, _ mode: UInt32, _ size: UInt32) throws -> [UInt32] {
            var reply = try call(server, 100003, 2, 9, port: 2049) {
                $0.fixed(top); $0.opaque(Array(name.utf8))
                for value in [mode, .max, .max, size, .max, .max, .max, .max] { $0.word(value) }
            }
            XCTAssertEqual(try reply.word(), 0)
            _ = try reply.fixed(32)
            return try (0..<8).map { _ in try reply.word() }
        }
        XCTAssertEqual(try create("tty", 0o20622, 0x0305)[7], 0x0305)
        let pipe = try create("pipe", 0o20600, .max)
        XCTAssertEqual([pipe[0], pipe[1], pipe[7]], [4, 0o20600, .max])
        XCTAssertEqual(tree.find("/pipe")?.kind, 1)

        for index in 0..<300 { _ = try tree.create("file\(index)", in: tree.find("/tmp")!.number, NetworkFileChanges(), for: root) }
        var names = [String](), cookie: UInt32 = 0, isWhole = false, steps = 0
        while !isWhole {
            var reply = try call(server, 100003, 2, 16, port: 2049) { $0.fixed(NetworkFileServer.handle(7, of: DisklessFileTree.self)); $0.word(cookie); $0.word(UInt32(1024)) }
            XCTAssertEqual(try reply.word(), 0)
            while try reply.word() == 1 {
                _ = try reply.word()
                names.append(try reply.string())
                cookie = try reply.word()
            }
            isWhole = try reply.word() == 1
            steps += 1
            // rm(1) takes away what it has seen while it goes on reading.
            for name in names.suffix(5) where name.hasPrefix("file") { try? tree.remove(name, from: 7, for: root) }
        }
        XCTAssertGreaterThan(steps, 5)
        XCTAssertEqual(names, [".", ".."] + (0..<300).map { "file\($0)" })
    }

    func testARepeatedCallIsNotCarriedOutTwice() throws {
        let tree = try open(), server = NetworkFileServer(tree: tree)!
        _ = try tree.create("x", in: 2, NetworkFileChanges(), for: root)
        for _ in 0..<2 {
            var reply = try call(server, 100003, 2, 10, port: 2049, transaction: 7) { $0.fixed(NetworkFileServer.handle(2, of: DisklessFileTree.self)); $0.opaque([120]) }
            XCTAssertEqual(try reply.word(), 0)
        }
        var reply = try call(server, 100003, 2, 10, port: 2049) { $0.fixed(NetworkFileServer.handle(2, of: DisklessFileTree.self)); $0.opaque([120]) }
        XCTAssertEqual(try reply.word(), 2)
        // Handles and calls that make no sense.
        reply = try call(server, 100003, 2, 1, port: 2049) { $0.fixed([UInt8](repeating: 9, count: 32)) }
        XCTAssertEqual(try reply.word(), 70)
        XCTAssertNil(server.answer([1, 2, 3], from: 1, to: 2049))
        for length in 0..<60 { _ = server.answer([UInt8](repeating: 0, count: 7) + [2] + [UInt8](repeating: 255, count: length), from: 1, to: 2049) }
    }

    // MARK: The PROM's settings

    func testSettingsHaveTheChecksumThePROMExpects() {
        let memory = DisklessFileTree.nonvolatileMemory(hasGraphics: false)
        XCTAssertEqual(memory.count, 256)
        XCTAssertTrue(DisklessFileTree.startsDiskless(nonvolatileMemory: memory))
        XCTAssertEqual(String(decoding: memory[4..<20], as: UTF8.self), "bootp()10.0.2.2:")
        // As PROM revision 005 left them after setenv.
        var written = [UInt8](repeating: 0, count: 256)
        for (place, bytes) in [(0, [0, 6, 0x64]), (0x74, Array("9600".utf8)), (0x79, [0x31]), (0xbb, [10, 0, 2, 15])] as [(Int, [UInt8])] {
            written.replaceSubrange(place..<place + bytes.count, with: bytes)
        }
        let sum = DisklessFileTree.checksum(ofNonvolatileMemory: written)
        written[0] = 0x55
        XCTAssertEqual(DisklessFileTree.checksum(ofNonvolatileMemory: written), sum, "its own place does not count")
        written[0x79] = 0
        XCTAssertNotEqual(DisklessFileTree.checksum(ofNonvolatileMemory: written), sum)
    }
}
