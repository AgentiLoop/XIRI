// GuestClipboard.swift — text between the Mac and the guest's X server.
//
// XIRI joins the guest's desktop as one more X client, over the emulated
// network: nothing has to be installed in the guest. IRIX 5.3 lets other
// computers in once somebody has logged in (/var/X11/xdm/Xsession runs
// "xhost +"). Protocol: X Window System Protocol, X Version 11 (X Consortium);
// how selections are passed on: Inter-Client Communication Conventions Manual.
//
// The Mac's text is offered, not sent: it is read when a program of the guest
// asks for it. The connection is made when there is something to do.

import Foundation

public final class GuestClipboard {
    public enum Selection {
        /// What was copied or cut with a program's Edit menu.
        case clipboard
        /// The marked text, else the clipboard.
        case marked
    }
    public enum Failure: LocalizedError, Equatable {
        case noServer, refused(String), nothingThere, noAnswer
        public var errorDescription: String? {
            switch self {
            case .noServer: return "The guest’s X server could not be reached over the network."
            case .refused(let reason): return "The guest’s X server refused the connection: \(reason)"
            case .nothingThere: return "No text is selected in the guest."
            case .noAnswer: return "The program with the selected text did not answer."
            }
        }
    }

    /// Opens a connection to a port of the guest.
    private let connect: (UInt16) -> Int32?
    private let retryInterval: Double
    private let lock = NSLock()
    private var wakePipe: [Int32] = [-1, -1]
    private var hasStopped = false
    private var waitingFetches = [(selection: Selection, completion: (Result<String, Failure>) -> Void)]()
    private var newOffer: (() -> String?)?

    public init?(retryInterval: Double = 10, connect: @escaping (UInt16) -> Int32?) {
        (self.connect, self.retryInterval) = (connect, retryInterval)
        guard pipe(&wakePipe) == 0 else { return nil }
        for descriptor in wakePipe {
            _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        }
        let thread = Thread { [self] in run() }
        thread.name = "XIRI clipboard"
        thread.start()
    }

    /// The object lives on until this is called.
    public func stop() { lock.withLock { hasStopped = true; wake() } }

    /// Makes the Mac's text what the guest pastes next. `text` is called on
    /// another thread, each time a program of the guest wants it.
    public func offer(_ text: @escaping () -> String?) { lock.withLock { newOffer = text; wake() } }

    /// Asks for text of the guest. What the Mac offered itself does not count.
    /// `completion` is called on another thread.
    public func fetch(_ selection: Selection, completion: @escaping (Result<String, Failure>) -> Void) {
        lock.withLock { waitingFetches.append((selection, completion)); wake() }
    }

    private func wake() { var byte: UInt8 = 0; _ = write(wakePipe[1], &byte, 1) }

    // MARK: The thread

    private func run() {
        var client: WindowSystemClient?, offer: (() -> String?)?, isOffered = true, nextAttempt = 0.0
        while true {
            let (isOver, fetches, offered) = lock.withLock {
                defer { waitingFetches.removeAll(); newOffer = nil }
                return (hasStopped, waitingFetches, newOffer)
            }
            if isOver {
                for fetch in fetches { fetch.completion(.failure(.noServer)) }
                break
            }
            if let offered { (offer, isOffered) = (offered, false) }

            let now = Self.now
            if client == nil, !fetches.isEmpty || (!isOffered && now >= nextAttempt) {
                do {
                    guard let descriptor = connect(6000) else { throw Failure.noServer }
                    client = try WindowSystemClient(descriptor: descriptor)
                } catch {
                    let failure = error as? Failure ?? .noServer
                    for fetch in fetches { fetch.completion(.failure(failure)) }
                    nextAttempt = Self.now + retryInterval
                }
            }
            if let connected = client {
                do {
                    if !isOffered, let offer { try connected.own(offer); isOffered = true }
                    for fetch in fetches { fetch.completion(try connected.text(of: fetch.selection)) }
                    try connected.serveWaitingEvents()
                } catch {
                    // The server has gone, at a logout for instance. A new one is told again.
                    for fetch in fetches { fetch.completion(.failure(.noServer)) }
                    client = nil
                    isOffered = offer == nil
                    nextAttempt = Self.now + retryInterval
                }
            }
            var watched = [pollfd(fd: wakePipe[0], events: Int16(POLLIN), revents: 0)]
            if let client { watched.append(pollfd(fd: client.descriptor, events: Int16(POLLIN), revents: 0)) }
            let wait = client == nil && !isOffered ? Int32(max(0, nextAttempt - Self.now) * 1000) + 1 : -1
            _ = poll(&watched, nfds_t(watched.count), wait)
            var bytes = [UInt8](repeating: 0, count: 64)
            while read(wakePipe[0], &bytes, bytes.count) > 0 {}
        }
        client = nil
        lock.withLock { for descriptor in wakePipe { close(descriptor) }; wakePipe = [-1, -1] }
    }

    fileprivate static var now: Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

    /// The characters X programs of the time have: Latin-1, lines ended by a
    /// line feed. Typographic quotation marks and the like become plain ones.
    static func latinOne(_ text: String) -> [UInt8] {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return bytes(of: text.precomposedStringWithCanonicalMapping, below: 256)
    }

    /// A text as the guest would give it back.
    public static func withGuestCharacters(_ text: String) -> String {
        String(String.UnicodeScalarView(latinOne(text).map { UnicodeScalar($0) }))
    }

    /// The same for a keyboard, which has only ASCII.
    public static func typeable(_ text: String) -> [UInt8] {
        bytes(of: withGuestCharacters(text), below: 128)
            .filter { $0 == 9 || $0 == 10 || (32..<127).contains($0) }
    }

    private static func bytes(of text: String, below limit: UInt32) -> [UInt8] {
        var bytes = [UInt8]()
        for character in text {
            let scalars = character.unicodeScalars
            if scalars.allSatisfy({ $0.value < limit }) { bytes += scalars.map { UInt8($0.value) }; continue }
            let plain = String(character).applyingTransform(.init("Any-Latin; Latin-ASCII"), reverse: false) ?? ""
            bytes += plain.utf8.allSatisfy { $0 < 128 } ? Array(plain.utf8) : [UInt8(ascii: "?")]
        }
        return bytes
    }
}

/// One connection to an X server, with an unseen window to hold and to
/// receive selections. Any broken rule of the protocol ends it.
private final class WindowSystemClient {
    private struct Broken: Error {}
    private typealias Failure = GuestClipboard.Failure

    let descriptor: Int32
    private var received = [UInt8](), events = [[UInt8]]()
    private var sequence: UInt16 = 0
    private var root: UInt32 = 0, window: UInt32 = 0, longestRequest = 65535
    private var atoms = [String: UInt32]()
    private var offer: (() -> String?)?, offerTime: UInt32 = 0, ownedSelections = Set<UInt32>()

    /// Predefined atoms.
    private static let primary: UInt32 = 1, atom: UInt32 = 4, cutBuffer: UInt32 = 9, integer: UInt32 = 19, string: UInt32 = 31
    private static let largestText = 16 << 20

    init(descriptor: Int32) throws {
        self.descriptor = descriptor
        do { try open() } catch { close(descriptor); throw error }
    }

    /// Only after a successful init.
    deinit { close(descriptor) }

    private func open() throws {
        // Most significant byte first, version 11, no authorization.
        try send([0x42, 0, 0, 11, 0, 0, 0, 0, 0, 0, 0, 0])
        let deadline = GuestClipboard.now + 10
        let head = try take(8, by: deadline), rest = try take(Int(Self.half(head, 6)) * 4, by: deadline)
        guard head[0] == 1 else {
            throw Failure.refused(String(decoding: rest.prefix(Int(head[1])), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard rest.count >= 32 else { throw Broken() }
        let screen = 32 + (Int(Self.half(rest, 16)) + 3) & ~3 + 8 * Int(rest[21])
        guard rest.count >= screen + 40 else { throw Broken() }
        window = Self.word(rest, 4)
        longestRequest = Int(Self.half(rest, 18))
        root = Self.word(rest, screen)
        for name in ["CLIPBOARD", "TARGETS", "TIMESTAMP", "TEXT", "COMPOUND_TEXT", "INCR", "XIRI_TEXT", "XIRI_TIME"] {
            let bytes = Array(name.utf8)
            let answer = try request(16, 0, Self.bytes(UInt16(bytes.count)) + [0, 0] + bytes)
            atoms[name] = Self.word(answer, 8)
        }
        // One pixel, input only, never shown; it hears of its properties.
        try send(1, 0, Self.bytes(window) + Self.bytes(root) + [0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 2] + Self.none + Self.bytes(UInt32(0x800)) + Self.bytes(UInt32(0x40_0000)))
    }

    // MARK: Bytes

    private static func half(_ bytes: [UInt8], _ offset: Int) -> UInt16 { UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1]) }
    private static func word(_ bytes: [UInt8], _ offset: Int) -> UInt32 { UInt32(half(bytes, offset)) << 16 | UInt32(half(bytes, offset + 2)) }
    private static func bytes(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 255)] }
    private static func bytes(_ value: UInt32) -> [UInt8] { bytes(UInt16(value >> 16)) + bytes(UInt16(value & 0xffff)) }

    private static let none: [UInt8] = [0, 0, 0, 0]

    private func send(_ bytes: [UInt8]) throws {
        var sent = 0
        while sent < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress! + sent, bytes.count - sent, 0) }
            if count > 0 { sent += count } else if errno != EINTR { throw Broken() }
        }
    }

    /// A request without an answer.
    private func send(_ operation: UInt8, _ detail: UInt8, _ body: [UInt8]) throws {
        let padded = body + [UInt8](repeating: 0, count: -body.count & 3)
        sequence &+= 1
        try send([operation, detail] + Self.bytes(UInt16(padded.count / 4 + 1)) + padded)
    }

    /// Whether more has arrived by then.
    private func receive(by deadline: Double) throws -> Bool {
        var watched = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&watched, 1, Int32(max(0, deadline - GuestClipboard.now) * 1000)) > 0 else { return false }
        var buffer = [UInt8](repeating: 0, count: 65536)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        guard count > 0 else { throw Broken() }
        received += buffer[..<count]
        return true
    }

    private func take(_ count: Int, by deadline: Double) throws -> [UInt8] {
        while received.count < count { guard try receive(by: deadline) else { throw Broken() } }
        defer { received.removeFirst(count) }
        return Array(received[..<count])
    }

    /// The next answer, error or event that is there whole.
    private func nextMessage() -> [UInt8]? {
        guard received.count >= 32 else { return nil }
        let length = 32 + (received[0] == 1 ? Int(Self.word(received, 4)) * 4 : 0)
        guard received.count >= length else { return nil }
        defer { received.removeFirst(length) }
        return Array(received[..<length])
    }

    private func request(_ operation: UInt8, _ detail: UInt8, _ body: [UInt8]) throws -> [UInt8] {
        try send(operation, detail, body)
        let deadline = GuestClipboard.now + 10
        while true {
            while let message = nextMessage() {
                if message[0] > 1 { events.append(message); continue }
                // Errors of requests without an answer: a window that has gone.
                guard Self.half(message, 2) == sequence else { continue }
                guard message[0] == 1 else { throw Broken() }
                return message
            }
            guard try receive(by: deadline) else { throw Broken() }
        }
    }

    // MARK: Events

    /// Waits for an event and serves those before it; nil when time is up.
    private func waitForEvent(by deadline: Double, _ isWanted: ([UInt8]) -> Bool) throws -> [UInt8]? {
        while true {
            while !events.isEmpty {
                let event = events.removeFirst()
                if isWanted(event) { return event }
                try serve(event)
            }
            while let message = nextMessage() { if message[0] > 1 { events.append(message) } }
            if events.isEmpty, try !receive(by: deadline) { return nil }
        }
    }

    func serveWaitingEvents() throws { _ = try waitForEvent(by: 0) { _ in false } }

    private func serve(_ event: [UInt8]) throws {
        switch event[0] & 0x7f {
        case 29: ownedSelections.remove(Self.word(event, 12))
        case 30: try answerRequest(event)
        default: break
        }
    }

    // MARK: Properties

    private func changeProperty(_ window: UInt32, _ property: UInt32, type: UInt32, unitSize: Int, _ content: [UInt8]) throws {
        // The first piece replaces what was there, the others are added.
        let longest = (longestRequest * 4 - 24) & ~3
        var start = 0
        repeat {
            let piece = content[start..<min(start + longest, content.count)]
            try send(18, start == 0 ? 0 : 2, Self.bytes(window) + Self.bytes(property) + Self.bytes(type) + [UInt8(unitSize * 8), 0, 0, 0]
                + Self.bytes(UInt32(piece.count / unitSize)) + piece)
            start += longest
        } while start < content.count
    }

    /// Nil if there is none.
    private func readProperty(_ window: UInt32, _ property: UInt32, deletes: Bool) throws -> (type: UInt32, content: [UInt8])? {
        var content = [UInt8]()
        while true {
            let answer = try request(20, deletes ? 1 : 0, Self.bytes(window) + Self.bytes(property) + Self.none
                + Self.bytes(UInt32(content.count / 4)) + Self.bytes(UInt32(16384)))
            let type = Self.word(answer, 8), count = Int(Self.word(answer, 16)) * Int(answer[1]) / 8
            guard type != 0 else { return nil }
            guard count <= answer.count - 32, content.count < Self.largestText else { throw Broken() }
            content += answer[32..<32 + count]
            // It is deleted with its last piece.
            if Self.word(answer, 12) == 0 { return (type, content) }
        }
    }

    /// The server's clock, as the conventions want it for taking a selection.
    private func serverTime() throws -> UInt32 {
        let property = atoms["XIRI_TIME"]!
        try changeProperty(window, property, type: Self.integer, unitSize: 4, [])
        let event = try waitForEvent(by: GuestClipboard.now + 10) { $0[0] & 0x7f == 28 && Self.word($0, 8) == property }
        guard let event else { throw Broken() }
        return Self.word(event, 12)
    }

    // MARK: From the Mac

    func own(_ offer: @escaping () -> String?) throws {
        let time = try serverTime()
        (self.offer, offerTime) = (offer, time)
        for selection in [Self.primary, atoms["CLIPBOARD"]!] {
            try send(22, 0, Self.bytes(window) + Self.bytes(selection) + Self.bytes(time))
            if try owner(of: selection) == window { ownedSelections.insert(selection) }
        }
    }

    private func owner(of selection: UInt32) throws -> UInt32 { Self.word(try request(23, 0, Self.bytes(selection)), 8) }

    private func answerRequest(_ event: [UInt8]) throws {
        let time = Self.word(event, 4), requestor = Self.word(event, 12), selection = Self.word(event, 16), target = Self.word(event, 20)
        // Old programs name no property and mean the target's.
        var property = Self.word(event, 24) == 0 ? target : Self.word(event, 24)
        let texts = [Self.string, atoms["TEXT"]!, atoms["COMPOUND_TEXT"]!]
        if !ownedSelections.contains(selection) {
            property = 0
        } else if target == atoms["TARGETS"] {
            let targets = [target, atoms["TIMESTAMP"]!] + texts
            try changeProperty(requestor, property, type: Self.atom, unitSize: 4, targets.flatMap { Self.bytes($0) })
        } else if target == atoms["TIMESTAMP"] {
            try changeProperty(requestor, property, type: Self.integer, unitSize: 4, Self.bytes(offerTime))
        } else if texts.contains(target), let text = offer?() {
            // Latin-1 is compound text as it stands.
            try changeProperty(requestor, property, type: target == atoms["COMPOUND_TEXT"] ? target : Self.string, unitSize: 1,
                               Array(GuestClipboard.latinOne(text).prefix(Self.largestText)))
        } else {
            property = 0
        }
        try send(25, 0, Self.bytes(requestor) + Self.none + [31, 0, 0, 0] + Self.bytes(time) + Self.bytes(requestor)
            + Self.bytes(selection) + Self.bytes(target) + Self.bytes(property) + [UInt8](repeating: 0, count: 8))
    }

    // MARK: To the Mac

    func text(of selection: GuestClipboard.Selection) throws -> Result<String, GuestClipboard.Failure> {
        // A selection lost to a program of the guest is told by an event.
        try serveWaitingEvents()
        var failure = Failure.nothingThere
        for atom in selection == .marked ? [Self.primary, atoms["CLIPBOARD"]!] : [atoms["CLIPBOARD"]!] {
            let owner = try owner(of: atom)
            guard owner != 0, owner != window else { continue }
            switch try convert(atom) {
            case .success(let text) where !text.isEmpty: return .success(text)
            case .success: break
            case .failure(let reason): failure = reason
            }
        }
        // What the oldest programs do instead, and what is left of one that has ended.
        if selection == .marked, failure == .nothingThere, ownedSelections.isEmpty, let (type, content) = try readProperty(root, Self.cutBuffer, deletes: false),
           type == Self.string, !content.isEmpty {
            return .success(Self.text(content))
        }
        return .failure(failure)
    }

    private static func text(_ bytes: [UInt8]) -> String { String(data: Data(bytes), encoding: .isoLatin1) ?? "" }

    private func convert(_ selection: UInt32) throws -> Result<String, GuestClipboard.Failure> {
        let property = atoms["XIRI_TEXT"]!
        try send(19, 0, Self.bytes(window) + Self.bytes(property))
        try send(24, 0, Self.bytes(window) + Self.bytes(selection) + Self.bytes(Self.string) + Self.bytes(property) + Self.bytes(try serverTime()))
        let notice = try waitForEvent(by: GuestClipboard.now + 3) { $0[0] & 0x7f == 31 && Self.word($0, 12) == selection }
        guard let notice else { return .failure(.noAnswer) }
        guard Self.word(notice, 20) != 0, let (type, content) = try readProperty(window, property, deletes: true) else { return .failure(.nothingThere) }
        guard type == atoms["INCR"] else { return .success(Self.text(content)) }
        // In pieces: each is there when the last has been deleted, an empty one ends it.
        var whole = [UInt8]()
        while whole.count < Self.largestText {
            let notice = try waitForEvent(by: GuestClipboard.now + 5) { $0[0] & 0x7f == 28 && Self.word($0, 8) == property && $0[16] == 0 }
            guard notice != nil else { return .failure(.noAnswer) }
            // The news of the announcement itself may come here.
            guard let (_, piece) = try readProperty(window, property, deletes: true) else { continue }
            if piece.isEmpty { break }
            whole += piece
        }
        return .success(Self.text(whole))
    }
}
