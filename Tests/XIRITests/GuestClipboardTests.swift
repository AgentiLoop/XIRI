import XCTest
@testable import XIRI

/// XIRI's X client against a small X server spoken by hand.
final class GuestClipboardTests: XCTestCase {
    /// Knows windows by number only: 0x100 is a program of the guest.
    private final class Server {
        let descriptor: Int32
        private let lock = NSLock()
        private var atoms = ["PRIMARY": UInt32(1), "ATOM": 4, "CUT_BUFFER0": 9, "INTEGER": 19, "STRING": 31]
        private var owners = [UInt32: UInt32](), properties = [[UInt32]: (type: UInt32, content: [UInt8])]()
        private var pieces = [[UInt8]](), sequence: UInt16 = 0, time: UInt32 = 1000
        private var answered = [[UInt8]]()
        private let answer = DispatchSemaphore(value: 0)
        /// What the program of the guest has, by selection; nil does not answer.
        var texts = [String: [UInt8]?](), pieceSize = Int.max
        let refusal: String?

        init(_ descriptor: Int32, refusal: String? = nil) {
            (self.descriptor, self.refusal) = (descriptor, refusal)
            Thread { [self] in run(); close(descriptor) }.start()
        }

        static func half(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 255), UInt8(value & 255)] }
        static func word(_ value: UInt32) -> [UInt8] { half(Int(value >> 16)) + half(Int(value & 0xffff)) }
        private func word(_ bytes: [UInt8], _ offset: Int) -> UInt32 { bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) } }

        private func read(_ count: Int) -> [UInt8]? {
            var bytes = [UInt8]()
            while bytes.count < count {
                var buffer = [UInt8](repeating: 0, count: count - bytes.count)
                let got = Darwin.read(descriptor, &buffer, buffer.count)
                guard got > 0 else { return nil }
                bytes += buffer[..<got]
            }
            return bytes
        }
        private func send(_ bytes: [UInt8]) {
            var sent = 0
            while sent < bytes.count {
                let count = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress! + sent, bytes.count - sent) }
                guard count > 0 else { return }
                sent += count
            }
        }
        private func reply(_ detail: Int, _ body: [UInt8], _ extra: [UInt8] = []) {
            let padded = extra + [UInt8](repeating: 0, count: -extra.count & 3)
            send([1, UInt8(detail)] + Self.half(Int(sequence)) + Self.word(UInt32(padded.count / 4))
                 + body + [UInt8](repeating: 0, count: 24 - body.count) + padded)
        }
        private func event(_ code: UInt8, _ body: [UInt8]) { send([code, 0] + Self.half(Int(sequence)) + body + [UInt8](repeating: 0, count: 28 - body.count)) }
        private func atom(_ name: String) -> UInt32 {
            if let known = atoms[name] { return known }
            atoms[name] = UInt32(100 + atoms.count)
            return atoms[name]!
        }
        private func changed(_ window: UInt32, _ property: UInt32, deleted: Bool = false) {
            time += 1
            event(28, Self.word(window) + Self.word(property) + Self.word(time) + [deleted ? 1 : 0])
        }

        private func run() {
            guard let greeting = read(12), greeting[0] == 0x42, greeting[3] == 11 else { return }
            if let refusal {
                let text = Array(refusal.utf8), padded = text + [UInt8](repeating: 0, count: -text.count & 3)
                send([0, UInt8(text.count), 0, 11, 0, 0] + Self.half(padded.count / 4) + padded)
                return
            }
            // A vendor of three letters and one picture format, before the screen with root window 0x50.
            var rest = Self.word(1) + Self.word(0x40_0000) + Self.word(0x1f_ffff) + Self.word(0) + Self.half(3) + Self.half(64)
            rest += [1, 1, 1, 1, 32, 32, 8, 255, 0, 0, 0, 0] + Array("SGI".utf8) + [0] + [UInt8](repeating: 8, count: 8)
            rest += Self.word(0x50) + [UInt8](repeating: 0, count: 36)
            // An event may come at any time.
            send([1, 0, 0, 11, 0, 0] + Self.half(rest.count / 4) + rest)
            while let head = read(4), let body = read(Int(head[2]) << 10 + Int(head[3]) * 4 - 4) {
                lock.withLock { sequence &+= 1; serve(head[0], head[1], body) }
            }
        }

        private func serve(_ operation: UInt8, _ detail: UInt8, _ body: [UInt8]) {
            switch operation {
            case 1: XCTAssertEqual(word(body, 0), 0x40_0000); XCTAssertEqual(word(body, 4), 0x50)
            case 16: reply(0, Self.word(atom(String(decoding: body[4..<4 + Int(body[0]) << 8 + Int(body[1])], as: UTF8.self))))
            case 18:
                let key = [word(body, 0), word(body, 4)], count = Int(word(body, 16)) * Int(body[12]) / 8
                XCTAssertLessThanOrEqual(body.count, 256)
                properties[key] = (word(body, 8), (detail == 2 ? properties[key]?.content ?? [] : []) + body[20..<20 + count])
                if key[0] != 0x100 { changed(key[0], key[1]) }
            case 19: if properties.removeValue(forKey: [word(body, 0), word(body, 4)]) != nil { changed(word(body, 0), word(body, 4), deleted: true) }
            case 20:
                let key = [word(body, 0), word(body, 4)], start = Int(word(body, 12)) * 4
                guard let (type, content) = properties[key] else { reply(0, []); return }
                let part = Array(content[start..<min(content.count, start + Int(word(body, 16)) * 4)]), left = content.count - start - part.count
                reply(8, Self.word(type) + Self.word(UInt32(left)) + Self.word(UInt32(part.count)), part)
                guard detail == 1, left == 0 else { return }
                properties[key] = nil
                changed(key[0], key[1], deleted: true)
                guard type == atom("INCR") || key == [0x40_0000, atom("XIRI_TEXT")] && !pieces.isEmpty, !pieces.isEmpty else { return }
                properties[key] = (31, pieces.removeFirst())
                changed(key[0], key[1])
            case 22: owners[word(body, 4)] = word(body, 0); XCTAssertGreaterThan(word(body, 8), 1000)
            case 23: reply(0, Self.word(owners[word(body, 0)] ?? 0))
            case 24:
                let selection = word(body, 4), name = atoms.first { $0.value == selection }!.key
                guard case .some(.some(let text)) = texts[name] else { return }
                let key = [word(body, 0), word(body, 12)]
                if text.count > pieceSize {
                    pieces = stride(from: 0, to: text.count, by: pieceSize).map { Array(text[$0..<min($0 + pieceSize, text.count)]) } + [[]]
                    properties[key] = (atom("INCR"), Self.word(UInt32(text.count)))
                } else { properties[key] = (word(body, 8), text) }
                changed(key[0], key[1])
                event(31, Self.word(word(body, 16)) + Self.word(key[0]) + Self.word(selection) + Self.word(word(body, 8)) + Self.word(key[1]))
            case 25: answered.append(Array(body[8..<40])); answer.signal()
            default: XCTFail("request \(operation)")
            }
        }

        // MARK: The program of the guest

        func select(_ name: String, _ text: [UInt8]?) {
            lock.withLock {
                texts[name] = .some(text)
                if let owner = owners[atom(name)], owner != 0x100 { event(29, Self.word(time) + Self.word(owner) + Self.word(atom(name))) }
                owners[atom(name)] = 0x100
            }
        }
        func setCutBuffer(_ text: String) { lock.withLock { properties[[0x50, 9]] = (31, Array(text.utf8)) } }
        func ownerIsXIRI(_ name: String) -> Bool { lock.withLock { owners[atom(name)] == 0x40_0000 } }

        /// Asks XIRI for a selection; nil if it is refused.
        func paste(_ name: String, as target: String) -> (type: String, content: [UInt8])? {
            lock.withLock {
                event(30, Self.word(time) + Self.word(0x40_0000) + Self.word(0x100) + Self.word(atom(name)) + Self.word(atom(target)) + Self.word(atom("ANSWER")))
            }
            guard answer.wait(timeout: .now() + 5) == .success else { XCTFail("no answer"); return nil }
            return lock.withLock {
                let notice = answered.removeFirst()
                XCTAssertEqual(notice[0], 31)
                guard word(notice, 20) != 0, let property = properties.removeValue(forKey: [0x100, atom("ANSWER")]) else { return nil }
                return (atoms.first { $0.value == property.type }!.key, property.content)
            }
        }
    }

    private var clipboard: GuestClipboard!
    private var servers = [Server]()
    private let serverLock = NSLock()
    private var refusal: String?
    override func tearDown() { clipboard?.stop() }

    private func start() {
        clipboard = GuestClipboard(retryInterval: 0.2) { [self] port in
            XCTAssertEqual(port, 6000)
            var pair: [Int32] = [0, 0]
            socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
            var yes: Int32 = 1
            for end in pair { setsockopt(end, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4) }
            serverLock.withLock { servers.append(Server(pair[1], refusal: refusal)) }
            return pair[0]
        }
    }
    private var server: Server? { serverLock.withLock { servers.last } }

    private func fetch(_ selection: GuestClipboard.Selection) -> Result<String, GuestClipboard.Failure>? {
        let isDone = expectation(description: "fetched")
        var result: Result<String, GuestClipboard.Failure>?
        clipboard.fetch(selection) { result = $0; isDone.fulfill() }
        wait(for: [isDone], timeout: 12)
        return result
    }
    private func waitUntil(_ condition: () -> Bool) {
        let end = Date().addingTimeInterval(5)
        while !condition(), Date() < end { usleep(2000) }
        XCTAssertTrue(condition())
    }

    func testRefusalIsExplained() {
        refusal = "Client is not authorized\n"
        start()
        XCTAssertEqual(fetch(.marked), .failure(.refused("Client is not authorized")))
    }

    func testMarkedTextThenClipboardThenCutBuffer() {
        start()
        XCTAssertEqual(fetch(.marked), .failure(.nothingThere))
        server!.setCutBuffer("cut")
        XCTAssertEqual(fetch(.marked), .success("cut"))
        XCTAssertEqual(fetch(.clipboard), .failure(.nothingThere))
        server!.select("CLIPBOARD", Array("copied".utf8))
        XCTAssertEqual(fetch(.marked), .success("copied"))
        server!.select("PRIMARY", [0x63, 0x61, 0x66, 0xe9])
        XCTAssertEqual(fetch(.marked), .success("café"))
        XCTAssertEqual(fetch(.clipboard), .success("copied"))
        XCTAssertEqual(servers.count, 1, "one connection serves all")
    }

    func testLongTextWholeAndInPieces() {
        start()
        _ = fetch(.marked)
        let text = (0..<200_000).map { UInt8(32 + $0 * 7 % 90) }
        server!.select("PRIMARY", text)
        XCTAssertEqual(fetch(.marked), .success(String(decoding: text, as: UTF8.self)))
        server!.pieceSize = 30_000
        XCTAssertEqual(fetch(.marked), .success(String(decoding: text, as: UTF8.self)))
    }

    func testAProgramThatDoesNotAnswerEndsTheWait() {
        start()
        _ = fetch(.marked)
        server!.select("PRIMARY", nil)
        XCTAssertEqual(fetch(.marked), .failure(.noAnswer))
    }

    func testOfferIsReadOnlyWhenPasted() {
        start()
        var reads = 0
        clipboard.offer { reads += 1; return "né “x”\r\n" + String(repeating: "long ", count: 200) }
        waitUntil { server?.ownerIsXIRI("PRIMARY") == true && server?.ownerIsXIRI("CLIPBOARD") == true }
        XCTAssertEqual(reads, 0)
        let expected = [0x6e, 0xe9, 0x20, 0x22, 0x78, 0x22, 0x0a] + Array(String(repeating: "long ", count: 200).utf8)
        for (target, type) in [("STRING", "STRING"), ("TEXT", "STRING"), ("COMPOUND_TEXT", "COMPOUND_TEXT")] {
            let answer = server!.paste("CLIPBOARD", as: target)
            XCTAssertEqual(answer?.type, type)
            XCTAssertEqual(answer?.content, expected)
        }
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(server!.paste("PRIMARY", as: "TARGETS")?.content.count, 5 * 4)
        XCTAssertEqual(server!.paste("PRIMARY", as: "TIMESTAMP")?.type, "INTEGER")
        XCTAssertNil(server!.paste("PRIMARY", as: "PIXMAP"))
        XCTAssertEqual(fetch(.marked), .failure(.nothingThere), "its own text is no news")
        // A program of the guest takes one of them.
        server!.select("PRIMARY", Array("theirs".utf8))
        XCTAssertEqual(fetch(.marked), .success("theirs"))
        XCTAssertNil(server!.paste("PRIMARY", as: "STRING"))
        XCTAssertNotNil(server!.paste("CLIPBOARD", as: "STRING"))
    }

    func testOfferIsMadeAgainToANewServer() {
        refusal = "not yet"
        start()
        clipboard.offer { "again" }
        waitUntil { serverLock.withLock { servers.count } >= 2 }
        refusal = nil
        waitUntil { server?.ownerIsXIRI("CLIPBOARD") == true }
        let first = server!
        shutdown(first.descriptor, SHUT_RDWR) // A logout.
        waitUntil { server !== first && server?.ownerIsXIRI("CLIPBOARD") == true }
        XCTAssertEqual(server!.paste("CLIPBOARD", as: "STRING")?.content, Array("again".utf8))
    }

    func testCharactersTheKeyboardHas() {
        XCTAssertEqual(String(decoding: GuestClipboard.typeable("a “b” — café…\r\nc\td\u{7}\r"), as: UTF8.self), "a \"b\" - cafe...\nc\td\n")
        XCTAssertEqual(String(decoding: GuestClipboard.typeable("Łódź 😀"), as: UTF8.self).prefix(5), "Lodz ")
        XCTAssertEqual(GuestClipboard.latinOne("e\u{301}\r\nß’"), [0xe9, 10, 0xdf, 0x27])
    }
}
