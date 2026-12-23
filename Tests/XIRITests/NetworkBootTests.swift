import XCTest
@testable import XIRI

/// Network booting: where files come from, BOOTP and TFTP as the Indigo's boot
/// PROM uses them, and the remote shell IRIX's inst installs through.
final class NetworkBootTests: XCTestCase {
    private var folder = ""

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "xiri-boot-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder + "/dist", withIntermediateDirectories: true)
        try Data((0..<1500).map { UInt8(truncatingIfNeeded: $0 * 7) }).write(to: URL(fileURLWithPath: folder + "/dist/sa"))
        try Data("abc\ndef\n".utf8).write(to: URL(fileURLWithPath: folder + "/dist/note"))
        try Data(repeating: 9, count: 1024).write(to: URL(fileURLWithPath: folder + "/unix"))
        try Data("secret".utf8).write(to: URL(fileURLWithPath: folder + "-outside"))
        try FileManager.default.createSymbolicLink(atPath: folder + "/leak", withDestinationPath: folder + "-outside")
        try FileManager.default.createSymbolicLink(atPath: folder + "/kernel", withDestinationPath: "unix")
    }
    override func tearDown() { for path in [folder, folder + "-outside"] { try? FileManager.default.removeItem(atPath: path) } }

    private var source: NetworkBootSource { openNetworkBootSource(path: folder)! }

    // MARK: Files

    func testFolderOffersItsFilesAndNothingOutside() {
        let source = source
        XCTAssertEqual(source.names(in: "/"), ["dist", "kernel", "leak", "unix"])
        XCTAssertEqual(source.entry(at: "dist/sa")?.size, 1500)
        XCTAssertEqual(source.entry(at: "/dist")?.isDirectory, true)
        XCTAssertEqual(source.open("/kernel")?.size, 1024, "a link inside is followed")
        XCTAssertEqual(source.open("/dist/../../unix")?.size, 1024, "above the root is the root")
        for path in ["/leak", "/../" + (folder as NSString).lastPathComponent + "-outside", "/nothing", "/dist"] {
            XCTAssertNil(source.open(path), path)
        }
        XCTAssertEqual(source.open("/dist/sa")?.read(at: 1498, count: 100), [1498, 1499].map { UInt8(truncatingIfNeeded: $0 * 7) })
        XCTAssertEqual(source.open("/dist/sa")?.read(at: 5000, count: 1), [])
        XCTAssertNil(openNetworkBootSource(path: folder + "/unix"), "a file without a file system")
        XCTAssertNil(openNetworkBootSource(path: folder + "/missing"))
    }

    /// An EFS image made by hand: a volume header, one cylinder group, files
    /// with a direct and an indirect list of extents, and links.
    private func makeImage() throws -> String {
        var image = [UInt8](repeating: 0, count: 200 * 512)
        func put(_ offset: Int, _ value: Int, _ count: Int) { for index in 0..<count { image[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * (count - 1 - index))) } }
        let start = 10
        put(0, 0x0be5_a941, 4); put(312 + 7 * 12, 190, 4); put(316 + 7 * 12, start, 4); put(320 + 7 * 12, 5, 4)
        let superBlock = (start + 1) * 512
        for (offset, value, count) in [(0, 190, 4), (4, 4, 4), (8, 180, 4), (12, 4, 2), (18, 1, 2), (28, 0x0007_2959, 4)] { put(superBlock + offset, value, count) }
        func inode(_ index: Int, mode: Int, size: Int, extents: [(block: Int, length: Int, place: Int)], count: Int? = nil) {
            let place = (start + 4) * 512 + index * 128
            put(place, mode, 2); put(place + 8, size, 4); put(place + 16, 784_000_000, 4); put(place + 28, count ?? extents.count, 2)
            for (slot, extent) in extents.enumerated() {
                put(place + 32 + slot * 8, extent.block, 4); put(place + 36 + slot * 8, extent.length << 24 | extent.place, 4)
            }
        }
        func directory(block: Int, _ names: [(String, Int)]) {
            let place = (start + block) * 512
            put(place, 0xbeef, 2); image[place + 3] = UInt8(names.count)
            var offset = 100
            for (slot, (name, index)) in names.enumerated() {
                image[place + 4 + slot] = UInt8(offset / 2)
                put(place + offset, index, 4); image[place + offset + 4] = UInt8(name.utf8.count)
                image.replaceSubrange(place + offset + 5..<place + offset + 5 + name.utf8.count, with: Array(name.utf8))
                offset += (6 + name.utf8.count) & ~1
            }
        }
        inode(2, mode: 0o40755, size: 512, extents: [(20, 1, 0)])
        directory(block: 20, [(".", 2), ("..", 2), ("dist", 3), ("link", 5), ("top", 7)])
        inode(3, mode: 0o40755, size: 512, extents: [(21, 1, 0)])
        directory(block: 21, [(".", 3), ("..", 2), ("sa", 4), ("many", 6)])
        inode(4, mode: 0o100644, size: 700, extents: [(30, 2, 0)])
        for index in 0..<700 { image[(start + 30) * 512 + index] = UInt8(truncatingIfNeeded: index) }
        // A short link lies in the inode itself.
        inode(5, mode: 0o120777, size: 7, extents: [], count: 0)
        image.replaceSubrange((start + 4) * 512 + 5 * 128 + 32..<(start + 4) * 512 + 5 * 128 + 39, with: Array("dist/sa".utf8))
        // Fourteen extents of a block each, named in block 40.
        inode(6, mode: 0o100600, size: 14 * 512, extents: [(40, 1, 1)], count: 14)
        for index in 0..<14 {
            put((start + 40) * 512 + index * 8, 60 - index, 4); put((start + 40) * 512 + index * 8 + 4, 1 << 24 | index, 4)
            image[(start + 60 - index) * 512] = UInt8(index + 1)
        }
        inode(7, mode: 0o120777, size: 5, extents: [], count: 0)
        image.replaceSubrange((start + 4) * 512 + 7 * 128 + 32..<(start + 4) * 512 + 7 * 128 + 37, with: Array("/dist".utf8))
        let path = folder + "/cd.img"
        try Data(image).write(to: URL(fileURLWithPath: path))
        return path
    }

    func testImageOffersTheFilesOfItsFileSystem() throws {
        let source = try XCTUnwrap(openNetworkBootSource(path: makeImage()))
        XCTAssertEqual(source.names(in: "/"), ["dist", "link", "top"])
        XCTAssertEqual(source.names(in: "/top"), ["many", "sa"])
        XCTAssertNil(source.names(in: "/dist/sa"))
        XCTAssertEqual(source.entry(at: "/dist/sa"), NetworkBootEntry(isDirectory: false, size: 700, permissions: 0o644, modificationTime: 784_000_000, identifier: 4))
        XCTAssertEqual(source.open("/link")?.read(at: 600, count: 1000), (600..<700).map { UInt8(truncatingIfNeeded: $0) })
        let many = try XCTUnwrap(source.open("/top/../dist/./many"))
        XCTAssertEqual((0..<14).map { many.read(at: $0 * 512, count: 1) }, (1...14).map { [UInt8($0)] })
        XCTAssertEqual(many.read(at: 0, count: 1 << 20).count, 14 * 512)
        XCTAssertNil(source.open("/dist")); XCTAssertNil(source.open("/dist/sa/x"))
    }

    // MARK: BOOTP and TFTP

    private func server() -> NetworkBootServer {
        NetworkBootServer(source: source, address: UserModeNetwork.gateway, nameServer: UserModeNetwork.nameServer, defaultGuest: UserModeNetwork.defaultGuest)
    }
    private func bootRequest(claiming address: [UInt8] = [0, 0, 0, 0], server: String = "", file: String) -> [UInt8] {
        var request = [UInt8](repeating: 0, count: 300)
        request.replaceSubrange(0..<8, with: [1, 1, 6, 0, 0xde, 0xad, 0xbe, 0xef])
        request.replaceSubrange(12..<16, with: address)
        request.replaceSubrange(28..<34, with: [8, 0, 0x69, 1, 2, 3])
        request.replaceSubrange(44..<44 + server.utf8.count, with: Array(server.utf8))
        request.replaceSubrange(108..<108 + file.utf8.count, with: Array(file.utf8))
        return request
    }

    func testBootReplyGivesAnAddressToAGuestWithoutOne() throws {
        for unset in [[0, 0, 0, 0], [192, 0, 2, 1]] as [[UInt8]] {
            let (reply, guest, hardware) = try XCTUnwrap(server().answer(toBootRequest: bootRequest(claiming: unset, file: "/dist/sa")))
            XCTAssertEqual(reply.count, 300, "the PROM takes nothing shorter")
            XCTAssertEqual(Array(reply[0..<8]), [2, 1, 6, 0, 0xde, 0xad, 0xbe, 0xef])
            XCTAssertEqual(Array(reply[16..<24]), [10, 0, 2, 15, 10, 0, 2, 2])
            XCTAssertEqual(String(decoding: reply[44...].prefix { $0 != 0 }, as: UTF8.self), "10.0.2.2")
            XCTAssertEqual(String(decoding: reply[108...].prefix { $0 != 0 }, as: UTF8.self), "/dist/sa")
            XCTAssertEqual(guest, UserModeNetwork.defaultGuest); XCTAssertEqual(hardware, [8, 0, 0x69, 1, 2, 3])
        }
        let (reply, guest, _) = try XCTUnwrap(server().answer(toBootRequest: bootRequest(claiming: [10, 0, 2, 77], server: "mac", file: "unix")))
        XCTAssertEqual(Array(reply[16..<20]), [0, 0, 0, 0], "a guest with an address keeps it")
        XCTAssertEqual(guest, IPv4Address(10, 0, 2, 77))
        XCTAssertEqual(String(decoding: reply[44...].prefix { $0 != 0 }, as: UTF8.self), "mac")
        XCTAssertNil(server().answer(toBootRequest: reply)); XCTAssertNil(server().answer(toBootRequest: [1, 1, 6]))
    }

    private func request(_ operation: UInt8, _ name: String, _ mode: String = "octet") -> [UInt8] { [0, operation] + Array(name.utf8) + [0] + Array(mode.utf8) + [0] }

    func testTransferBlockByBlockWithRepeats() throws {
        var server = server()
        let whole = (0..<1500).map { UInt8(truncatingIfNeeded: $0 * 7) }
        var answer = try XCTUnwrap(server.receive(request(1, "/dist/sa"), from: 900, to: 69, now: 0))
        let port = answer.port
        XCTAssertEqual(answer.content, [0, 3, 0, 1] + whole[0..<512])
        XCTAssertEqual(server.receive(request(1, "/dist/sa"), from: 900, to: 69, now: 0)?.port, port, "asked again")
        answer = try XCTUnwrap(server.receive([0, 4, 0, 1], from: 900, to: port, now: 0))
        XCTAssertEqual(answer.content, [0, 3, 0, 2] + whole[512..<1024])
        XCTAssertNil(server.receive([0, 4, 0, 1], from: 900, to: port, now: 0), "an old acknowledgement")
        XCTAssertTrue(server.repeatUnacknowledged(now: 0.5).isEmpty)
        XCTAssertEqual(server.repeatUnacknowledged(now: 1.5).map(\.datagram.content), [[0, 3, 0, 2] + whole[512..<1024]])
        answer = try XCTUnwrap(server.receive([0, 4, 0, 2], from: 900, to: port, now: 2))
        XCTAssertEqual(answer.content, [0, 3, 0, 3] + whole[1024...])
        XCTAssertNil(server.receive([0, 4, 0, 3], from: 900, to: port, now: 2))
        XCTAssertFalse(server.isWaiting)
    }

    func testAFileOfWholeBlocksEndsWithAnEmptyOne() throws {
        var server = server()
        let port = try XCTUnwrap(server.receive(request(1, "unix"), from: 900, to: 69, now: 0)).port
        XCTAssertEqual(server.receive([0, 4, 0, 1], from: 900, to: port, now: 0)?.content.count, 516)
        XCTAssertEqual(server.receive([0, 4, 0, 2], from: 900, to: port, now: 0)?.content, [0, 3, 0, 3])
        XCTAssertNil(server.receive([0, 4, 0, 3], from: 900, to: port, now: 0)); XCTAssertFalse(server.isWaiting)
    }

    func testRefusalsTextModeAndGivingUp() {
        var server = server()
        XCTAssertEqual(server.receive(request(1, "/leak"), from: 900, to: 69, now: 0)?.content.prefix(4), [0, 5, 0, 1])
        XCTAssertEqual(server.receive(request(2, "/new"), from: 900, to: 69, now: 0)?.content.prefix(4), [0, 5, 0, 2], "read-only")
        XCTAssertEqual(server.receive([0, 4, 0, 1], from: 900, to: 3500, now: 0)?.content.prefix(4), [0, 5, 0, 5])
        XCTAssertEqual(server.receive(request(1, "dist/note", "netascii"), from: 901, to: 69, now: 0)?.content, [0, 3, 0, 1] + Array("abc\r\ndef\r\n".utf8))
        for second in 1...9 { XCTAssertEqual(server.repeatUnacknowledged(now: Double(second)).count, 1) }
        XCTAssertTrue(server.repeatUnacknowledged(now: 10).isEmpty); XCTAssertFalse(server.isWaiting)
    }

    // MARK: Remote shell

    private func run(_ line: String, stopAfter limit: Int = .max) -> (output: String, errors: String) {
        var output = [UInt8](), errors = [UInt8]()
        RemoteInstallShell(source: source).run(line: line, output: { output += $0; return output.count < limit }, errors: { errors += $0; return true },
                                               markOutput: { output += $0; return true }, markErrors: { errors += $0; return true })
        return (String(decoding: output, as: UTF8.self), String(decoding: errors, as: UTF8.self))
    }
    private func marked(_ command: String) -> String {
        command + " ; ( status=$? ; trap '' 2 ; echo 'Inst4IsDone' ; echo 'Inst4IsDone'$status 1>&2 )"
    }

    func testShellCommandsAsInstSendsThem() {
        XCTAssertEqual(run("trap : 2").output, "")
        let probe = run(marked("echo abc|dd iseek=0"))
        XCTAssertEqual(probe.output, "abc\nInst4IsDone\n"); XCTAssertEqual(probe.errors, "0+1 records in\n0+1 records out\nInst4IsDone0\n")
        let long = run(marked("ls -inld /dist/sa")).output.split(separator: "\n")
        let fields = long[0].split(separator: " ")
        XCTAssertEqual(fields[1].count, 10); XCTAssertTrue(fields[1].hasPrefix("-r"))
        XCTAssertEqual(fields[2...5].map(String.init), ["1", "0", "0", "1500"]); XCTAssertEqual(fields.last, "/dist/sa")
        XCTAssertEqual(run(marked("/bin/ls -a /dist")).output, ".\n..\nnote\nsa\nInst4IsDone\n")
        let missing = run(marked("ls -inld /no"))
        XCTAssertEqual(missing.output, "Inst4IsDone\n"); XCTAssertTrue(missing.errors.hasSuffix("Inst4IsDone2\n"))
        XCTAssertEqual(run("dd if='/dist/note' bs=2 iseek=1 count=2").output, "c\nde")
        XCTAssertEqual(run("dd if=/dist/note bs=512 iseek=9").output, "")
        XCTAssertEqual(run("cat /dist/note").output, "abc\ndef\n")
    }

    func testShellRunsNothingElse() {
        for command in ["rm -rf /", "sh -c 'echo x'", "echo x > /tmp/y ; id", "/usr/5bin/ls -inld /", "cat /leak"] {
            let result = run(marked(command))
            XCTAssertFalse(result.output.contains("secret"), command)
            if !command.hasPrefix("echo") { XCTAssertFalse(result.errors.hasSuffix("IsDone0\n"), command) }
        }
        XCTAssertEqual(run("echo x > /tmp/y ; id").output, "x > /tmp/y ; id\n", "only the one command, and no redirection")
    }

    func testAnInterruptEndsTheCommandButNotItsMark() {
        let result = run(marked("dd if=/dist/sa bs=100"), stopAfter: 1)
        XCTAssertTrue(result.output.hasSuffix("Inst4IsDone\n")); XCTAssertTrue(result.errors.hasSuffix("Inst4IsDone130\n"))
    }
}
