// UserModeNetwork.swift
// A network for the guest made of ordinary sockets, so it needs no special
// rights on the Mac. This end answers ARP for every address but the guest's
// own and is the router: TCP connections end here and are carried on by the
// host's; UDP and pings go out from host sockets.
//
//   10.0.2.2   the Mac itself (its loopback address)
//   10.0.2.3   name service, passed on to the Mac's name server
//   10.0.2.15  the address meant for the guest; any other works as well,
//              except for connections to the guest before it has sent anything
//
// A guest that runs a routing daemon, as IRIX does unless told otherwise,
// learns its default route from the RIP announcements sent here.
//
// With files to offer, the router is a boot server as well: BOOTP and TFTP
// (NetworkBootServer.swift) and the remote shell IRIX installs software
// through (RemoteInstallShell.swift).
//
// Written from the protocol specifications (RFC 768, 791, 792, 793, 826, 959,
// 1058, 1071). Everything but the frame queue belongs to the network's own thread.

import Foundation

public struct IPv4Address: Hashable, CustomStringConvertible {
    public let value: UInt32
    public init(_ value: UInt32) { self.value = value }
    public init(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) {
        value = UInt32(a) << 24 | UInt32(b) << 16 | UInt32(c) << 8 | UInt32(d)
    }
    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard parts.count == 4, !parts.contains(nil) else { return nil }
        self.init(parts[0]!, parts[1]!, parts[2]!, parts[3]!)
    }
    public var description: String { "\(value >> 24).\(value >> 16 & 255).\(value >> 8 & 255).\(value & 255)" }
}

public final class UserModeNetwork: EthernetLink {
    public static let gateway = IPv4Address(10, 0, 2, 2), nameServer = IPv4Address(10, 0, 2, 3)
    public static let defaultGuest = IPv4Address(10, 0, 2, 15)
    /// What every new IRIS is called until somebody sets up its network. IRIX
    /// does not talk to others then.
    private static let factoryAddress = IPv4Address(192, 0, 2, 1)
    static let hardwareAddress: [UInt8] = [0x52, 0x55, 10, 0, 2, 2]
    private static let loopback = IPv4Address(127, 0, 0, 1)
    static let largestSegment = 1460
    private static let largestPacket = 1500

    /// A port of the Mac that leads to one of the guest.
    public struct Forward {
        public let hostPort: UInt16, guestPort: UInt16
        public init(hostPort: UInt16, guestPort: UInt16) { self.hostPort = hostPort; self.guestPort = guestPort }
    }

    // MARK: Frames, shared with the emulation thread

    private let lock = NSLock()
    private var framesFromGuest = [[UInt8]](), framesToGuest = [[UInt8]]()
    private var hasStopped = false
    /// TCP repeats what is dropped here.
    private static let largestQueue = 512
    private var wakePipe: [Int32] = [-1, -1]

    public func sendFrame(_ frame: [UInt8]) {
        lock.lock(); defer { lock.unlock() }
        guard framesFromGuest.count < Self.largestQueue else { return }
        framesFromGuest.append(frame)
        if framesFromGuest.count == 1 { wake() }
    }

    public func receiveFrame() -> [UInt8]? {
        lock.lock(); defer { lock.unlock() }
        return framesToGuest.isEmpty ? nil : framesToGuest.removeFirst()
    }

    private func wake() { var byte: UInt8 = 0; _ = write(wakePipe[1], &byte, 1) }

    private func queueForGuest(_ frame: [UInt8]) {
        lock.lock(); defer { lock.unlock() }
        if framesToGuest.count < Self.largestQueue { framesToGuest.append(frame) }
    }

    // MARK: Start and end

    private var guestHardwareAddress = [UInt8](repeating: 0xff, count: 6)
    private var guestAddress = defaultGuest
    private var listeners = [(descriptor: Int32, guestPort: UInt16)]()
    private let hostNameServer: IPv4Address?
    private var bootServer: NetworkBootServer?
    private let fileServer: NetworkFileServer?
    /// Work for the network's thread, from others.
    private var requests = [() -> Void]()
    private var nextPort: UInt16 = 49152
    private var nextIdentification: UInt16 = 1

    /// Nil when a forwarded port is taken; `errno` says why.
    public init?(forwards: [Forward] = [], nameServer: IPv4Address? = nil, bootSource: NetworkBootSource? = nil,
                 fileServer: NetworkFileServer? = nil,
                 bootReport: @escaping (String) -> Void = { _ in }) {
        hostNameServer = nameServer ?? Self.systemNameServer()
        self.fileServer = fileServer
        bootServer = bootSource.map {
            NetworkBootServer(source: $0, address: Self.gateway, nameServer: Self.nameServer, defaultGuest: Self.defaultGuest, report: bootReport)
        }
        guard pipe(&wakePipe) == 0 else { return nil }
        for descriptor in wakePipe { Self.makeNonblocking(descriptor) }
        for forward in forwards {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            var yes: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            // Only programs on this Mac can use it.
            let isBound = Self.withSocketAddress(Self.loopback, forward.hostPort) { bind(descriptor, $0, $1) } == 0
            guard isBound, listen(descriptor, 8) == 0 else {
                let reason = errno
                close(descriptor)
                for listener in listeners { close(listener.descriptor) }
                for end in wakePipe { close(end) }
                errno = reason
                return nil
            }
            Self.makeNonblocking(descriptor)
            listeners.append((descriptor, forward.guestPort))
        }
        let thread = Thread { [self] in run() }
        thread.name = "XIRI network"
        thread.start()
    }

    /// Closes every connection. The network lives on until this is called.
    public func stop() {
        lock.lock(); defer { lock.unlock() }
        guard !hasStopped else { return }
        hasStopped = true
        wake()
    }

    private static func systemNameServer() -> IPv4Address? {
        guard let text = try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let words = line.split(whereSeparator: \.isWhitespace)
            if words.count >= 2, words[0] == "nameserver", let address = IPv4Address(String(words[1])) { return address }
        }
        return nil
    }

    // MARK: Host sockets

    private static func makeNonblocking(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    }

    private static func withSocketAddress<Result>(_ address: IPv4Address, _ port: UInt16,
                                                  _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result {
        var storage = sockaddr_in()
        storage.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        storage.sin_family = sa_family_t(AF_INET)
        storage.sin_port = port.bigEndian
        storage.sin_addr.s_addr = address.value.bigEndian
        return withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    private static func receive(from descriptor: Int32) -> (bytes: [UInt8], address: IPv4Address, port: UInt16)? {
        var buffer = [UInt8](repeating: 0, count: 65536), source = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &source) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length) }
        }
        guard count >= 0 else { return nil }
        return (Array(buffer[0..<count]), IPv4Address(UInt32(bigEndian: source.sin_addr.s_addr)), UInt16(bigEndian: source.sin_port))
    }

    /// Where the guest's packets for an address really go.
    private func hostAddress(for address: IPv4Address) -> IPv4Address { address == Self.gateway ? Self.loopback : address }

    // MARK: The thread

    private static var now: Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

    private func run() {
        while true {
            lock.lock()
            let frames = framesFromGuest, isOver = hasStopped, newRequests = requests
            framesFromGuest.removeAll()
            requests.removeAll()
            lock.unlock()
            // Requests are answered even at the end: a thread waits for them.
            if !isOver { for frame in frames { receiveFromGuest(frame) } }
            for request in newRequests { request() }
            if isOver { break }
            serveTimers()

            var descriptors = [pollfd(fd: wakePipe[0], events: Int16(POLLIN), revents: 0)]
            var actions: [(Int16) -> Void] = [{ [self] _ in
                var bytes = [UInt8](repeating: 0, count: 64)
                while read(wakePipe[0], &bytes, bytes.count) > 0 {}
            }]
            func watch(_ descriptor: Int32, _ events: Int32, _ action: @escaping (Int16) -> Void) {
                descriptors.append(pollfd(fd: descriptor, events: Int16(events), revents: 0))
                actions.append(action)
            }
            for listener in listeners { watch(listener.descriptor, POLLIN) { [self] _ in acceptConnection(listener) } }
            for (key, connection) in connections {
                let events = connection.awaitedEvents
                if events != 0 { watch(connection.descriptor, events) { [self] _ in serveHost(connection, key) } }
            }
            for (key, flow) in flows { watch(flow.descriptor, POLLIN) { [self] _ in receiveDatagram(flow, key) } }
            for echo in echoes.values { watch(echo.descriptor, POLLIN) { [self] _ in receiveEcho(echo) } }
            let waitsForGuest = connections.values.contains { $0.repeatTime != nil }
            guard poll(&descriptors, nfds_t(descriptors.count), waitsForGuest ? 50 : 1000) > 0 else { continue }
            for index in descriptors.indices where descriptors[index].revents != 0 { actions[index](descriptors[index].revents) }
        }
        for connection in connections.values { close(connection.descriptor) }
        for flow in flows.values { close(flow.descriptor) }
        for echo in echoes.values { close(echo.descriptor) }
        for listener in listeners { close(listener.descriptor) }
        lock.lock()
        for descriptor in wakePipe { close(descriptor) }
        wakePipe = [-1, -1]
        lock.unlock()
    }

    private func serveTimers() {
        let now = Self.now
        if let time = announcementTime, now >= time { announceDefaultRoute(); announcementTime = now + 30 }
        for connection in connections.values {
            if let time = connection.repeatTime, now >= time { repeatUnacknowledged(connection) }
        }
        for (guestPort, datagram) in bootServer?.repeatUnacknowledged(now: now) ?? [] {
            sendDatagram(from: Self.gateway, datagram.port, to: guestPort, datagram.content)
        }
        for (key, flow) in flows where now - flow.lastUse > 120 { close(flow.descriptor); flows[key] = nil }
        for (key, echo) in echoes where now - echo.lastUse > 30 { close(echo.descriptor); echoes[key] = nil }
        for (key, partial) in partialPackets where now - partial.start > 30 { partialPackets[key] = nil }
    }

    // MARK: Ethernet and ARP

    private func receiveFromGuest(_ frame: [UInt8]) {
        guard frame.count >= 14 else { return }
        let source = Array(frame[6..<12])
        switch Self.half(frame, 12) {
        case 0x0800: receivePacket(Array(frame[14...]), from: source, isGroup: frame[0] & 1 != 0)
        case 0x0806: receiveAddressRequest(Array(frame[14...]), from: source)
        default: break
        }
    }

    private func sendFrame(type: UInt16, _ payload: [UInt8]) {
        queueForGuest(guestHardwareAddress + Self.hardwareAddress + Self.bytes(type) + payload)
    }

    private func receiveAddressRequest(_ request: [UInt8], from source: [UInt8]) {
        guard request.count >= 28, request.starts(with: [0, 1, 8, 0, 6, 4, 0, 1]) else { return }
        let sender = IPv4Address(Self.word(request, 14)), target = IPv4Address(Self.word(request, 24))
        // Asking for its own address, the guest looks for a double.
        guard sender.value != 0, target != sender || sender != Self.factoryAddress else { return }
        guestHardwareAddress = source
        guestAddress = sender
        guard target != sender else { return }
        sendFrame(type: 0x0806, [0, 1, 8, 0, 6, 4, 0, 2] + Self.hardwareAddress + Self.bytes(target.value)
            + Array(request[8..<14]) + Self.bytes(sender.value))
    }

    // MARK: IP

    private struct Packet { let source: IPv4Address, destination: IPv4Address, transport: UInt8, payload: [UInt8] }
    private struct PartialPacket { var start: Double, bytes = [UInt8](), received = 0, total: Int? = nil }
    private struct PartialKey: Hashable { let source: IPv4Address, destination: IPv4Address, identification: UInt16, transport: UInt8 }
    private var partialPackets = [PartialKey: PartialPacket]()

    private func receivePacket(_ bytes: [UInt8], from hardwareSource: [UInt8], isGroup: Bool) {
        guard bytes.count >= 20, bytes[0] >> 4 == 4 else { return }
        let headerLength = Int(bytes[0] & 15) * 4, length = Int(Self.half(bytes, 2))
        guard headerLength >= 20, length >= headerLength, length <= bytes.count, Self.checksum(bytes[0..<headerLength]) == 0 else { return }
        let source = IPv4Address(Self.word(bytes, 12)), destination = IPv4Address(Self.word(bytes, 16))
        // Later fragments have data where the ports would be.
        let hasPorts = Self.half(bytes, 6) & 0x1fff == 0 && length >= headerLength + 8
        // Broadcasts and multicasts end here, a routing daemon's after a look.
        if isGroup, bytes[9] == 17, hasPorts, Self.half(bytes, headerLength + 2) == 520, source.value != 0 {
            guestHardwareAddress = hardwareSource
            guestAddress = source
            announcementTime = Self.now
        }
        if bootServer != nil, bytes[9] == 17, isGroup || destination == Self.gateway, hasPorts,
           Self.half(bytes, headerLength + 2) == 67 {
            receiveBootRequest(Array(bytes[(headerLength + 8)..<length]))
            return
        }
        guard !isGroup, destination.value >> 28 < 14, source.value != 0 else { return }
        guestHardwareAddress = hardwareSource
        guestAddress = source
        var payload = Array(bytes[headerLength..<length])
        let fragment = Self.half(bytes, 6), offset = Int(fragment & 0x1fff) * 8, hasMore = fragment & 0x2000 != 0
        if hasMore || offset > 0 {
            let key = PartialKey(source: source, destination: destination, identification: Self.half(bytes, 4), transport: bytes[9])
            var partial = partialPackets[key] ?? PartialPacket(start: Self.now)
            let end = offset + payload.count
            guard end <= 65535, partialPackets.count < 64 else { return }
            if partial.bytes.count < end { partial.bytes += [UInt8](repeating: 0, count: end - partial.bytes.count) }
            partial.bytes.replaceSubrange(offset..<end, with: payload)
            partial.received += payload.count
            if !hasMore { partial.total = end }
            guard let total = partial.total, partial.received >= total else { partialPackets[key] = partial; return }
            partialPackets[key] = nil
            payload = partial.bytes
        }
        let packet = Packet(source: source, destination: destination, transport: bytes[9], payload: payload)
        switch packet.transport {
        case 1: receiveControlMessage(packet)
        case 6: receiveSegment(packet)
        case 17: receiveUserDatagram(packet)
        default: break
        }
    }

    private func sendPacket(from source: IPv4Address, transport: UInt8, _ payload: [UInt8]) {
        let identification = nextIdentification
        nextIdentification &+= 1
        var offset = 0
        repeat {
            let count = min(payload.count - offset, (Self.largestPacket - 20) & ~7)
            let isLast = offset + count == payload.count
            var header: [UInt8] = [0x45, 0] + Self.bytes(UInt16(20 + count)) + Self.bytes(identification)
            header += Self.bytes(UInt16(offset / 8) | (isLast ? 0 : 0x2000)) + [64, transport, 0, 0]
            header += Self.bytes(source.value) + Self.bytes(guestAddress.value)
            header.replaceSubrange(10..<12, with: Self.bytes(Self.checksum(header[...])))
            sendFrame(type: 0x0800, header + payload[offset..<offset + count])
            offset += count
        } while offset < payload.count
    }

    /// The checksum of UDP and TCP covers the addresses too.
    private func transportChecksum(from source: IPv4Address, to destination: IPv4Address, _ transport: UInt8, _ payload: [UInt8]) -> UInt16 {
        let header = Self.bytes(source.value) + Self.bytes(destination.value) + [0, transport] + Self.bytes(UInt16(payload.count))
        return Self.checksum((header + payload)[...])
    }

    static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        var sum: UInt32 = 0, index = bytes.startIndex
        while index + 1 < bytes.endIndex { sum += UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1]); index += 2 }
        if index < bytes.endIndex { sum += UInt32(bytes[index]) << 8 }
        while sum >> 16 != 0 { sum = sum & 0xffff + sum >> 16 }
        return ~UInt16(sum)
    }

    private static func half(_ bytes: [UInt8], _ offset: Int) -> UInt16 { UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1]) }
    private static func word(_ bytes: [UInt8], _ offset: Int) -> UInt32 { UInt32(half(bytes, offset)) << 16 | UInt32(half(bytes, offset + 2)) }
    private static func bytes(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 255)] }
    private static func bytes(_ value: UInt32) -> [UInt8] { bytes(UInt16(value >> 16)) + bytes(UInt16(value & 0xffff)) }

    // MARK: ICMP

    private final class Echo {
        let descriptor: Int32, identifier: [UInt8], address: IPv4Address
        var lastUse = 0.0
        init(descriptor: Int32, identifier: [UInt8], address: IPv4Address) {
            (self.descriptor, self.identifier, self.address) = (descriptor, identifier, address)
        }
    }
    private struct EchoKey: Hashable { let identifier: [UInt8], address: IPv4Address }
    private var echoes = [EchoKey: Echo]()

    private func receiveControlMessage(_ packet: Packet) {
        guard packet.payload.count >= 8, packet.payload[0] == 8, Self.checksum(packet.payload[...]) == 0 else { return }
        if packet.destination == Self.gateway || packet.destination == Self.nameServer {
            sendEchoReply(from: packet.destination, Array(packet.payload[4...]))
            return
        }
        let key = EchoKey(identifier: Array(packet.payload[4..<6]), address: packet.destination)
        if echoes[key] == nil {
            guard echoes.count < 64 else { return }
            let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
            guard descriptor >= 0 else { return }
            Self.makeNonblocking(descriptor)
            echoes[key] = Echo(descriptor: descriptor, identifier: key.identifier, address: packet.destination)
        }
        let echo = echoes[key]!
        echo.lastUse = Self.now
        _ = Self.withSocketAddress(packet.destination, 0) { sendto(echo.descriptor, packet.payload, packet.payload.count, 0, $0, $1) }
    }

    private func sendEchoReply(from source: IPv4Address, _ content: [UInt8]) {
        var message: [UInt8] = [0, 0, 0, 0] + content
        message.replaceSubrange(2..<4, with: Self.bytes(Self.checksum(message[...])))
        sendPacket(from: source, transport: 1, message)
    }

    private func receiveEcho(_ echo: Echo) {
        while let (bytes, address, _) = Self.receive(from: echo.descriptor) {
            // macOS hands over the IP header too.
            let start = bytes.first.map { $0 >> 4 == 4 ? Int($0 & 15) * 4 : 0 } ?? 0
            guard address == echo.address, bytes.count >= start + 8, bytes[start] == 0,
                  Array(bytes[start + 4..<start + 6]) == echo.identifier else { continue }
            sendEchoReply(from: address, Array(bytes[(start + 4)...]))
        }
    }

    // MARK: Routing announcements

    /// Set once the guest's routing daemon has been heard.
    private var announcementTime: Double?

    private func announceDefaultRoute() {
        // RIP 1: a response with the one route 0.0.0.0, one hop away.
        let message: [UInt8] = [2, 1, 0, 0, 0, 2] + [UInt8](repeating: 0, count: 14) + Self.bytes(UInt32(1))
        sendDatagram(from: Self.gateway, 520, to: 520, message)
    }

    // MARK: Booting

    private func receiveBootRequest(_ request: [UInt8]) {
        guard let (reply, guest, hardwareAddress) = bootServer?.answer(toBootRequest: request) else { return }
        guestHardwareAddress = hardwareAddress
        // The PROM takes packets only for the address it has so far.
        let claimed = IPv4Address(Self.word(request, 12))
        guestAddress = claimed.value == 0 ? guest : claimed
        sendDatagram(from: Self.gateway, 67, to: 68, reply)
        guestAddress = guest
    }

    /// A connection to the remote shell: a pair of sockets, one end treated
    /// like a host's connection, the other served by the shell's thread.
    private func openRemoteShell() -> Int32? {
        guard let source = bootServer?.source, let (near, far) = Self.socketPair() else { return nil }
        RemoteInstallShellSession(source: source, descriptor: far) { [weak self] port in self?.openShellErrorConnection(guestPort: port) }.start()
        return near
    }

    private static func socketPair() -> (near: Int32, far: Int32)? {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return nil }
        makeNonblocking(pair[0])
        _ = fcntl(pair[1], F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        for descriptor in pair { setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) }
        return (pair[0], pair[1])
    }

    /// From a shell's thread. The guest accepts it only from a port below 1024.
    private func openShellErrorConnection(guestPort: UInt16) -> Int32? {
        guard let (near, far) = Self.socketPair() else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard !hasStopped else { close(near); close(far); return nil }
        requests.append { [self] in
            for port in (513...1023 as ClosedRange<UInt16>).reversed() {
                let key = ConnectionKey(guestPort: guestPort, address: Self.gateway, port: port)
                guard connections[key] == nil else { continue }
                openToGuest(Connection(key: key, descriptor: near, opensToGuest: true))
                return
            }
            close(near)
        }
        wake()
        return far
    }

    /// A connection from the router to a port of the guest, for a part of
    /// XIRI. It ends if the guest refuses it or does not answer in time; nil
    /// before the guest has been heard. From any thread.
    public func connectToGuest(port: UInt16) -> Int32? {
        guard let (near, far) = Self.socketPair() else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard !hasStopped else { close(near); close(far); return nil }
        requests.append { [self] in
            // An answer that came late would make the factory address stay.
            guard guestHardwareAddress != [UInt8](repeating: 0xff, count: 6), guestAddress != Self.factoryAddress else { close(near); return }
            openToGuest(Connection(key: unusedKey(guestPort: port, address: Self.gateway), descriptor: near, opensToGuest: true))
        }
        wake()
        return far
    }

    // MARK: UDP

    private final class Flow {
        let descriptor: Int32
        var lastUse = 0.0
        /// The addresses the guest used for those the host uses.
        var guestNames = [IPv4Address: IPv4Address]()
        init(descriptor: Int32) { self.descriptor = descriptor }
    }
    private var flows = [UInt16: Flow]()

    private func receiveUserDatagram(_ packet: Packet) {
        let payload = packet.payload
        guard payload.count >= 8 else { return }
        let port = Self.half(payload, 0), destinationPort = Self.half(payload, 2), length = Int(Self.half(payload, 4))
        guard length >= 8, length <= payload.count else { return }
        if packet.destination == Self.gateway, bootServer?.serves(port: destinationPort) == true {
            if let answer = bootServer!.receive(Array(payload[8..<length]), from: port, to: destinationPort, now: Self.now) {
                sendDatagram(from: Self.gateway, answer.port, to: port, answer.content)
            }
            return
        }
        if packet.destination == Self.gateway, let fileServer, fileServer.serves(port: destinationPort) {
            if let answer = fileServer.answer(Array(payload[8..<length]), from: port, to: destinationPort) {
                sendDatagram(from: Self.gateway, destinationPort, to: port, answer)
            }
            return
        }
        if flows[port] == nil {
            guard flows.count < 256 else { return }
            let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
            guard descriptor >= 0 else { return }
            Self.makeNonblocking(descriptor)
            flows[port] = Flow(descriptor: descriptor)
        }
        let flow = flows[port]!
        flow.lastUse = Self.now
        var target = hostAddress(for: packet.destination)
        if packet.destination == Self.nameServer {
            guard destinationPort == 53, let hostNameServer else { return }
            target = hostNameServer
        }
        flow.guestNames[target] = packet.destination
        let content = Array(payload[8..<length])
        _ = Self.withSocketAddress(target, destinationPort) { sendto(flow.descriptor, content, content.count, 0, $0, $1) }
    }

    private func receiveDatagram(_ flow: Flow, _ guestPort: UInt16) {
        while let (content, address, port) = Self.receive(from: flow.descriptor) {
            flow.lastUse = Self.now
            guard let source = flow.guestNames[address], content.count <= 65507 else { continue }
            sendDatagram(from: source, port, to: guestPort, content)
        }
    }

    private func sendDatagram(from source: IPv4Address, _ port: UInt16, to guestPort: UInt16, _ content: [UInt8]) {
        var datagram = Self.bytes(port) + Self.bytes(guestPort) + Self.bytes(UInt16(8 + content.count)) + [0, 0] + content
        let sum = transportChecksum(from: source, to: guestAddress, 17, datagram)
        datagram.replaceSubrange(6..<8, with: Self.bytes(sum == 0 ? 0xffff : sum))
        sendPacket(from: source, transport: 17, datagram)
    }

    // MARK: TCP

    private struct ConnectionKey: Hashable { let guestPort: UInt16, address: IPv4Address, port: UInt16 }

    private enum Flag { static let fin: UInt8 = 1, syn: UInt8 = 2, reset: UInt8 = 4, push: UInt8 = 8, acknowledge: UInt8 = 16 }

    private final class Connection {
        enum State { case connectingHost, openingGuest, established }
        let key: ConnectionKey, descriptor: Int32
        /// The host's side asked for it, so this end opens it to the guest.
        let opensToGuest: Bool
        var state = State.connectingHost

        /// Sequence numbers of this end: oldest unacknowledged, next, and
        /// the highest ever sent.
        var oldest: UInt32, next: UInt32, highest: UInt32
        /// What the guest sends next.
        var expected: UInt32 = 0
        var guestWindow = 0, segmentSize = 536
        /// To the guest, from `oldest` on.
        var outgoing = [UInt8]()
        var hostHasEnded = false, endHasBeenSent = false, endIsAcknowledged = false
        /// From the guest to the host.
        var incoming = [UInt8]()
        var guestHasEnded = false, hostWasTold = false
        var announcedWindow = 0
        var repeatTime: Double?, repeatDelay = 0.5, repeatedAcknowledgements = 0
        /// How much may be under way: everything at first, one segment after
        /// a loss, growing with what arrives.
        var congestionWindow = capacity
        /// While set, a loss is being made good: up to here everything had
        /// been sent when it was noticed.
        var recoveryEnd: UInt32?
        var controlTranslator: FileTransferTranslator?

        static let capacity = 65535

        init(key: ConnectionKey, descriptor: Int32, opensToGuest: Bool) {
            (self.key, self.descriptor, self.opensToGuest) = (key, descriptor, opensToGuest)
            oldest = UInt32.random(in: 0...UInt32.max); next = oldest; highest = oldest
            if key.port == 21 { controlTranslator = FileTransferTranslator() }
        }

        var awaitedEvents: Int32 {
            if state == .connectingHost { return POLLOUT }
            return (!hostHasEnded && outgoing.count < Self.capacity ? POLLIN : 0) | (incoming.isEmpty ? 0 : POLLOUT)
        }
        var window: Int { max(0, Self.capacity - incoming.count) }
        var isOver: Bool { endIsAcknowledged && guestHasEnded && hostWasTold }
    }
    private var connections = [ConnectionKey: Connection]()

    private func sendSegment(_ connection: Connection, _ flags: UInt8, at sequence: UInt32, options: [UInt8] = [], _ content: ArraySlice<UInt8> = []) {
        connection.announcedWindow = connection.window
        sendSegment(key: connection.key, flags, sequence: sequence, acknowledgement: flags & Flag.acknowledge != 0 ? connection.expected : 0,
                    window: UInt16(connection.window), options: options, content)
    }

    private func sendSegment(key: ConnectionKey, _ flags: UInt8, sequence: UInt32, acknowledgement: UInt32, window: UInt16 = 0,
                             options: [UInt8] = [], _ content: ArraySlice<UInt8> = []) {
        var segment = Self.bytes(key.port) + Self.bytes(key.guestPort) + Self.bytes(sequence) + Self.bytes(acknowledgement)
        segment += [UInt8((20 + options.count) / 4) << 4, flags] + Self.bytes(window) + [0, 0, 0, 0] + options + content
        segment.replaceSubrange(16..<18, with: Self.bytes(transportChecksum(from: key.address, to: guestAddress, 6, segment)))
        sendPacket(from: key.address, transport: 6, segment)
    }

    private func remove(_ connection: Connection, resetsGuest: Bool) {
        if resetsGuest { sendSegment(connection, Flag.reset | Flag.acknowledge, at: connection.next) }
        close(connection.descriptor)
        connections[connection.key] = nil
    }

    private func openHostConnection(to address: IPv4Address, port: UInt16) -> Int32? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        guard Self.prepareStream(descriptor) else { close(descriptor); return nil }
        let result = Self.withSocketAddress(address, port) { connect(descriptor, $0, $1) }
        guard result == 0 || errno == EINPROGRESS else { close(descriptor); return nil }
        return descriptor
    }

    /// False for a connection that was reset already. Writing to it would end
    /// the program: macOS no longer takes the option that prevents that.
    private static func prepareStream(_ descriptor: Int32) -> Bool {
        makeNonblocking(descriptor)
        var yes: Int32 = 1
        setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
        return setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    private func acceptConnection(_ listener: (descriptor: Int32, guestPort: UInt16)) {
        while case let descriptor = accept(listener.descriptor, nil, nil), descriptor >= 0 {
            guard Self.prepareStream(descriptor) else { close(descriptor); continue }
            openToGuest(Connection(key: unusedKey(guestPort: listener.guestPort, address: Self.gateway), descriptor: descriptor, opensToGuest: true))
        }
    }

    private func unusedKey(guestPort: UInt16, address: IPv4Address) -> ConnectionKey {
        while true {
            nextPort = nextPort == .max ? 49152 : nextPort + 1
            let key = ConnectionKey(guestPort: guestPort, address: address, port: nextPort)
            if connections[key] == nil { return key }
        }
    }

    private static let segmentSizeOption: [UInt8] = [2, 4] + bytes(UInt16(largestSegment))

    /// Sends the SYN, alone or with the acknowledgement of the guest's.
    private func openToGuest(_ connection: Connection) {
        connections[connection.key] = connection
        connection.state = .openingGuest
        sendSegment(connection, connection.opensToGuest ? Flag.syn : Flag.syn | Flag.acknowledge, at: connection.oldest, options: Self.segmentSizeOption)
        connection.next = connection.oldest &+ 1
        connection.highest = connection.next
        startRepeatTimer(connection)
    }

    private func startRepeatTimer(_ connection: Connection) { connection.repeatTime = Self.now + connection.repeatDelay }

    private func repeatUnacknowledged(_ connection: Connection) {
        connection.repeatDelay = min(connection.repeatDelay * 2, 8)
        startRepeatTimer(connection)
        if connection.state == .openingGuest {
            // Half a minute without an answer: nobody is there.
            if connection.repeatDelay >= 8 { remove(connection, resetsGuest: false) } else { openToGuest(connection) }
            return
        }
        connection.next = connection.oldest
        connection.endHasBeenSent = false
        connection.congestionWindow = connection.segmentSize
        connection.recoveryEnd = nil
        // A closed window is probed with one byte.
        sendOutgoing(connection, probesWindow: true)
    }

    /// Sends what the guest's window lets through; says whether it did.
    @discardableResult private func sendOutgoing(_ connection: Connection, probesWindow: Bool = false) -> Bool {
        guard connection.state == .established else { return false }
        var hasSent = false
        while true {
            let sent = Int(connection.next &- connection.oldest)
            guard !connection.endHasBeenSent, sent < connection.outgoing.count else { break }
            var room = min(connection.guestWindow, connection.congestionWindow) - sent
            if room <= 0, probesWindow, !hasSent { room = 1 }
            let count = min(connection.segmentSize, connection.outgoing.count - sent, room)
            guard count > 0 else { break }
            let isLast = sent + count == connection.outgoing.count
            sendSegment(connection, Flag.acknowledge | (isLast ? Flag.push : 0), at: connection.next, connection.outgoing[sent..<sent + count])
            connection.next &+= UInt32(count)
            hasSent = true
        }
        if connection.hostHasEnded, !connection.endHasBeenSent, Int(connection.next &- connection.oldest) == connection.outgoing.count {
            sendSegment(connection, Flag.acknowledge | Flag.fin, at: connection.next)
            connection.next &+= 1
            connection.endHasBeenSent = true
            hasSent = true
        }
        if Int32(bitPattern: connection.next &- connection.highest) > 0 { connection.highest = connection.next }
        if connection.repeatTime == nil, connection.next != connection.oldest || !connection.outgoing.isEmpty { startRepeatTimer(connection) }
        return hasSent
    }

    private func receiveSegment(_ packet: Packet) {
        let segment = packet.payload
        guard segment.count >= 20, transportChecksum(from: packet.source, to: packet.destination, 6, segment) == 0 else { return }
        let key = ConnectionKey(guestPort: Self.half(segment, 0), address: packet.destination, port: Self.half(segment, 2))
        let sequence = Self.word(segment, 4), acknowledgement = Self.word(segment, 8)
        let headerLength = Int(segment[12] >> 4) * 4, flags = segment[13]
        guard headerLength >= 20, headerLength <= segment.count else { return }
        var content = segment[headerLength...]

        if flags & Flag.reset != 0 {
            if let connection = connections[key] { remove(connection, resetsGuest: false) }
            return
        }
        if flags & Flag.syn != 0, flags & Flag.acknowledge == 0 {
            if let existing = connections[key] {
                // The same one again: its answer is under way.
                if existing.expected == sequence &+ 1 { return }
                remove(existing, resetsGuest: false)
            }
            openConnection(key, sequence: sequence, window: Int(Self.half(segment, 14)), options: segment[20..<headerLength])
            return
        }
        guard let connection = connections[key], connection.state != .connectingHost else {
            let length = UInt32(content.count) + (flags & Flag.fin != 0 ? 1 : 0)
            sendSegment(key: key, Flag.reset | Flag.acknowledge, sequence: flags & Flag.acknowledge != 0 ? acknowledgement : 0,
                        acknowledgement: sequence &+ length)
            return
        }
        guard flags & Flag.acknowledge != 0 else { return }
        if connection.state == .openingGuest {
            guard acknowledgement == connection.next else { return }
            if connection.opensToGuest {
                guard flags & Flag.syn != 0 else { return }
                connection.expected = sequence &+ 1
                connection.segmentSize = Self.segmentSize(segment[20..<headerLength])
            }
            connection.oldest = acknowledgement
            connection.state = .established
            connection.repeatTime = nil
            connection.repeatDelay = 0.5
            if connection.opensToGuest { sendSegment(connection, Flag.acknowledge, at: connection.next) }
        }
        acceptAcknowledgement(connection, acknowledgement, window: Int(Self.half(segment, 14)), isBare: content.isEmpty && flags & Flag.fin == 0)

        // Only what comes next is taken; the guest repeats the rest.
        var hasNews = !content.isEmpty || flags & (Flag.fin | Flag.syn) != 0
        let already = Int(Int32(bitPattern: connection.expected &- (flags & Flag.syn != 0 ? sequence &+ 1 : sequence)))
        if already >= 0, already <= content.count, !connection.guestHasEnded {
            content = content.dropFirst(already)
            if content.count <= connection.window {
                connection.expected &+= UInt32(content.count)
                if connection.controlTranslator != nil {
                    connection.incoming += connection.controlTranslator!.translateCommands(content)
                } else {
                    connection.incoming += content
                }
                if flags & Flag.fin != 0 {
                    connection.expected &+= 1
                    connection.guestHasEnded = true
                }
            }
        }
        if !connection.incoming.isEmpty || connection.guestHasEnded { writeToHost(connection) }
        guard connections[key] === connection else { return }
        if sendOutgoing(connection) { hasNews = false }
        if hasNews { sendSegment(connection, Flag.acknowledge, at: connection.next) }
        if connection.isOver { remove(connection, resetsGuest: false) }
    }

    private func acceptAcknowledgement(_ connection: Connection, _ acknowledgement: UInt32, window: Int, isBare: Bool) {
        let count = Int(Int32(bitPattern: acknowledgement &- connection.oldest))
        guard count >= 0, count <= Int(connection.highest &- connection.oldest) else { return }
        let windowChanged = window != connection.guestWindow
        connection.guestWindow = window
        if count == 0 {
            // The same acknowledgement for the third time: a segment is lost.
            guard isBare, !windowChanged, connection.next != connection.oldest else { return }
            connection.repeatedAcknowledgements += 1
            if connection.repeatedAcknowledgements == 3, connection.recoveryEnd == nil {
                connection.recoveryEnd = connection.highest
                resendOldest(connection)
            }
            return
        }
        connection.repeatedAcknowledgements = 0
        connection.repeatDelay = 0.5
        connection.congestionWindow = min(Connection.capacity, connection.congestionWindow + count)
        if count > connection.outgoing.count { connection.endIsAcknowledged = true; connection.endHasBeenSent = true }
        connection.outgoing.removeFirst(min(count, connection.outgoing.count))
        connection.oldest = acknowledgement
        if Int32(bitPattern: acknowledgement &- connection.next) > 0 { connection.next = acknowledgement }
        connection.repeatTime = nil
        if connection.next != connection.oldest { startRepeatTimer(connection) }
        if let end = connection.recoveryEnd {
            // Short of the end there is another gap.
            if Int32(bitPattern: acknowledgement &- end) >= 0 { connection.recoveryEnd = nil } else { resendOldest(connection) }
        }
    }

    private func resendOldest(_ connection: Connection) {
        let count = min(connection.segmentSize, connection.outgoing.count, Int(connection.next &- connection.oldest))
        if count > 0 {
            sendSegment(connection, Flag.acknowledge, at: connection.oldest, connection.outgoing[0..<count])
        } else if connection.endHasBeenSent {
            sendSegment(connection, Flag.acknowledge | Flag.fin, at: connection.oldest)
        }
    }

    private static func segmentSize(_ options: ArraySlice<UInt8>) -> Int {
        var index = options.startIndex
        while index < options.endIndex, options[index] != 0 {
            if options[index] == 1 { index += 1; continue }
            guard index + 1 < options.endIndex, options[index + 1] >= 2 else { break }
            if options[index] == 2, index + 3 < options.endIndex {
                return max(64, min(largestSegment, Int(options[index + 2]) << 8 | Int(options[index + 3])))
            }
            index += Int(options[index + 1])
        }
        return 536
    }

    private func openConnection(_ key: ConnectionKey, sequence: UInt32, window: Int, options: ArraySlice<UInt8>) {
        var target = hostAddress(for: key.address)
        if key.address == Self.nameServer, key.port == 53, let hostNameServer { target = hostNameServer }
        let isShell = bootServer != nil && key.address == Self.gateway && key.port == 514
        guard connections.count < 512, let descriptor = isShell ? openRemoteShell() : openHostConnection(to: target, port: key.port) else {
            sendSegment(key: key, Flag.reset | Flag.acknowledge, sequence: 0, acknowledgement: sequence &+ 1)
            return
        }
        let connection = Connection(key: key, descriptor: descriptor, opensToGuest: false)
        connection.expected = sequence &+ 1
        connection.guestWindow = window
        connection.segmentSize = Self.segmentSize(options)
        connections[key] = connection
    }

    // MARK: TCP, the host's side

    private func serveHost(_ connection: Connection, _ key: ConnectionKey) {
        guard connections[key] === connection else { return }
        if connection.state == .connectingHost {
            var reason: Int32 = 0, length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(connection.descriptor, SOL_SOCKET, SO_ERROR, &reason, &length)
            // Refused by the host is refused by the network.
            if reason != 0 { remove(connection, resetsGuest: !connection.opensToGuest) } else { openToGuest(connection) }
            return
        }
        if !connection.incoming.isEmpty { writeToHost(connection) }
        guard connections[key] === connection else { return }
        if !connection.hostHasEnded, connection.outgoing.count < Connection.capacity {
            var buffer = [UInt8](repeating: 0, count: 32768)
            let count = recv(connection.descriptor, &buffer, buffer.count, 0)
            if count > 0 {
                if connection.controlTranslator != nil {
                    connection.outgoing += connection.controlTranslator!.translateReplies(buffer[0..<count])
                    openTransfers(connection)
                } else {
                    connection.outgoing += buffer[0..<count]
                }
            } else if count == 0 {
                connection.outgoing += connection.controlTranslator?.remainder ?? []
                connection.hostHasEnded = true
            } else if errno != EAGAIN, errno != EINTR {
                remove(connection, resetsGuest: true)
                return
            }
        }
        sendOutgoing(connection)
        if connection.isOver { remove(connection, resetsGuest: false) }
    }

    private func writeToHost(_ connection: Connection) {
        while !connection.incoming.isEmpty {
            let count = send(connection.descriptor, connection.incoming, connection.incoming.count, 0)
            if count > 0 { connection.incoming.removeFirst(count); continue }
            if errno == EAGAIN || errno == EINTR { break }
            remove(connection, resetsGuest: true)
            return
        }
        if connection.incoming.isEmpty, connection.guestHasEnded, !connection.hostWasTold {
            shutdown(connection.descriptor, SHUT_WR)
            connection.hostWasTold = true
        }
        // Tell a guest that stopped at a full window that there is room.
        if connection.state == .established, !connection.guestHasEnded, connection.announcedWindow < connection.segmentSize,
           connection.window >= 2 * connection.segmentSize {
            sendSegment(connection, Flag.acknowledge, at: connection.next)
        }
    }

    // MARK: FTP

    private func openTransfers(_ control: Connection) {
        guard let transfer = control.controlTranslator?.takeTransfer() else { return }
        // Where the server's side of the control connection really is.
        guard let descriptor = openHostConnection(to: hostAddress(for: control.key.address), port: transfer.serverPort) else { return }
        var key = ConnectionKey(guestPort: transfer.guestPort, address: control.key.address, port: 20)
        if connections[key] != nil { key = unusedKey(guestPort: transfer.guestPort, address: control.key.address) }
        connections[key] = Connection(key: key, descriptor: descriptor, opensToGuest: true)
    }
}

/// Old FTP clients have the server connect back to them, which no server
/// beyond a router can. On the control connection their PORT command is
/// turned into PASV and the server's answer into the one they expect; the
/// network then joins the two data connections.
struct FileTransferTranslator {
    private var commandLine = [UInt8](), replyLine = [UInt8]()
    private var requestedPorts = [UInt16]()
    private var transfer: (guestPort: UInt16, serverPort: UInt16)?

    /// The start of a reply still without its end.
    var remainder: [UInt8] { replyLine }

    mutating func takeTransfer() -> (guestPort: UInt16, serverPort: UInt16)? {
        defer { transfer = nil }
        return transfer
    }

    private static func lines(_ bytes: ArraySlice<UInt8>, _ line: inout [UInt8], _ translate: (String) -> String?) -> [UInt8] {
        var result = [UInt8]()
        for byte in bytes {
            line.append(byte)
            // No line of the protocol is longer.
            guard byte == 10 || line.count >= 4096 else { continue }
            result += translate(String(decoding: line, as: UTF8.self)).map { Array($0.utf8) } ?? line
            line.removeAll()
        }
        return result
    }

    private static func numbers(_ text: Substring) -> [UInt8]? {
        let fields = text.split(separator: ",", omittingEmptySubsequences: false).map { UInt8($0.filter { $0 != " " }) }
        return fields.count == 6 && !fields.contains(nil) ? fields.map { $0! } : nil
    }

    mutating func translateCommands(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var ports = requestedPorts
        let result = Self.lines(bytes, &commandLine) { line in
            guard line.uppercased().hasPrefix("PORT "),
                  let numbers = Self.numbers(line.dropFirst(5).prefix { $0 != "\r\n" && $0 != "\r" && $0 != "\n" }) else { return nil }
            ports.append(UInt16(numbers[4]) << 8 | UInt16(numbers[5]))
            return "PASV\r\n"
        }
        requestedPorts = ports
        return result
    }

    mutating func translateReplies(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var ports = requestedPorts, newTransfer = transfer
        let result = Self.lines(bytes, &replyLine) { line in
            guard let guestPort = ports.first else { return nil }
            if line.hasPrefix("227 "), let open = line.firstIndex(of: "("), let end = line[open...].firstIndex(of: ")"),
               let numbers = Self.numbers(line[line.index(after: open)..<end]) {
                ports.removeFirst()
                newTransfer = (guestPort, UInt16(numbers[4]) << 8 | UInt16(numbers[5]))
                return "200 PORT command successful.\r\n"
            }
            // A refusal goes through as it is.
            if line.hasPrefix("4") || line.hasPrefix("5") { ports.removeFirst() }
            return nil
        }
        requestedPorts = ports
        transfer = newTransfer
        return result
    }
}

// MARK: Saved states

extension UserModeNetwork {
    /// The far ends of connections cannot be saved. The guest is told that
    /// they are over, as if the other computer had started again.
    public func transferState(_ state: MachineState) {
        let isDone = DispatchSemaphore(value: 0)
        lock.lock()
        guard !hasStopped else { lock.unlock(); return }
        requests.append { [self] in
            transferStateOnNetworkThread(state)
            isDone.signal()
        }
        wake()
        lock.unlock()
        isDone.wait()
    }

    private func transferStateOnNetworkThread(_ state: MachineState) {
        lock.lock()
        state("framesFromGuest", &framesFromGuest)
        state("framesToGuest", &framesToGuest)
        lock.unlock()
        state("guestHardwareAddress", &guestHardwareAddress)
        var address = guestAddress.value, announces = announcementTime != nil
        state("guestAddress", &address)
        state("announcementTime", &announces)
        state("nextIdentification", &nextIdentification)
        var open = connections.values.filter { $0.state != .connectingHost }.map {
            [$0.key.guestPort.asWord, $0.key.address.value, $0.key.port.asWord, $0.next, $0.expected]
        }
        state("connections", &open)
        if let fileServer, !state.isLoading || state.contains(group: "fileServer") {
            state.group("fileServer") { fileServer.transferState(state) }
        }
        guard state.isLoading else { return }
        for connection in connections.values { close(connection.descriptor) }
        for flow in flows.values { close(flow.descriptor) }
        for echo in echoes.values { close(echo.descriptor) }
        connections.removeAll(); flows.removeAll(); echoes.removeAll(); partialPackets.removeAll()
        guestAddress = IPv4Address(address)
        announcementTime = announces ? Self.now + 30 : nil
        for values in open where values.count == 5 {
            let key = ConnectionKey(guestPort: UInt16(truncatingIfNeeded: values[0]), address: IPv4Address(values[1]),
                                    port: UInt16(truncatingIfNeeded: values[2]))
            sendSegment(key: key, Flag.reset | Flag.acknowledge, sequence: values[3], acknowledgement: values[4])
        }
    }
}

private extension UInt16 { var asWord: UInt32 { UInt32(self) } }
