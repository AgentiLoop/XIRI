import XCTest
@testable import XIRI

/// A guest's side of the wire, spoken by hand, against real sockets on the
/// Mac's loopback address.
final class UserModeNetworkTests: XCTestCase {
    private var network: UserModeNetwork!
    private let guest: [UInt8] = [10, 0, 2, 15], gateway: [UInt8] = [10, 0, 2, 2]
    private let guestHardware: [UInt8] = [8, 0, 0x69, 1, 2, 3]
    private var hardwareForSending = [UInt8](repeating: 0xff, count: 6)
    private var descriptors = [Int32]()

    override func setUpWithError() throws { network = try XCTUnwrap(UserModeNetwork(nameServer: IPv4Address(127, 0, 0, 1))) }
    override func tearDown() {
        network.stop()
        for descriptor in descriptors { close(descriptor) }
    }

    // MARK: Packets

    private func half(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 255), UInt8(value & 255)] }
    private func word(_ value: UInt32) -> [UInt8] { half(Int(value >> 16)) + half(Int(value & 0xffff)) }
    private func number(_ bytes: [UInt8], _ offset: Int, _ count: Int) -> Int { bytes[offset..<offset + count].reduce(0) { $0 << 8 | Int($1) } }

    private func sendPacket(_ transport: UInt8, to destination: [UInt8], _ payload: [UInt8], flagsAndOffset: Int = 0, identification: Int = 7) {
        var header: [UInt8] = [0x45, 0] + half(20 + payload.count) + half(identification) + half(flagsAndOffset) + [64, transport, 0, 0] + guest + destination
        header.replaceSubrange(10..<12, with: half(Int(UserModeNetwork.checksum(header[...]))))
        network.sendFrame(hardwareForSending + guestHardware + [8, 0] + header + payload)
    }

    /// The next packet of a kind, with every checksum checked.
    private func nextPacket(_ transport: UInt8, within seconds: Double = 5) -> (source: [UInt8], payload: [UInt8])? {
        let end = Date().addingTimeInterval(seconds)
        var parts = [UInt8]()
        while Date() < end {
            guard let frame = network.receiveFrame() else { usleep(500); continue }
            guard frame[12] == 8, frame[13] == 0, frame[23] == transport else { continue }
            XCTAssertEqual(Array(frame[0..<6]), guestHardware)
            let packet = Array(frame[14...])
            XCTAssertLessThanOrEqual(packet.count, 1500)
            XCTAssertEqual(UserModeNetwork.checksum(packet[0..<20]), 0)
            XCTAssertEqual(number(packet, 2, 2), packet.count)
            XCTAssertEqual(number(packet, 6, 2) & 0x1fff, parts.count / 8)
            parts += packet[20...]
            if number(packet, 6, 2) & 0x2000 != 0 { continue }
            let source = Array(packet[12..<16])
            if transport != 1 {
                let pseudo = source + Array(packet[16..<20]) + [0, transport] + half(parts.count) + parts
                XCTAssertEqual(UserModeNetwork.checksum(pseudo[...]), 0)
            }
            return (source, parts)
        }
        return nil
    }

    private func arrive() {
        // Asking for the gateway's hardware address makes the guest known.
        network.sendFrame([UInt8](repeating: 0xff, count: 6) + guestHardware + [8, 6, 0, 1, 8, 0, 6, 4, 0, 1] + guestHardware + guest
            + [0, 0, 0, 0, 0, 0] + gateway)
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            guard let frame = network.receiveFrame() else { usleep(500); continue }
            XCTAssertEqual(Array(frame[12..<22]), [8, 6, 0, 1, 8, 0, 6, 4, 0, 2])
            XCTAssertEqual(Array(frame[28..<32]), gateway)
            hardwareForSending = Array(frame[22..<28])
            return
        }
        XCTFail("no answer to ARP")
    }

    // MARK: Host sockets

    private func hostSocket(_ type: Int32, port: UInt16 = 0) -> (descriptor: Int32, port: UInt16) {
        let descriptor = socket(AF_INET, type, 0)
        descriptors.append(descriptor)
        var limit = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        address.sin_port = port.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                if port != 0 { XCTAssertEqual(connect(descriptor, $0, length), 0); return }
                XCTAssertEqual(Darwin.bind(descriptor, $0, length), 0)
                getsockname(descriptor, $0, &length)
            }
        }
        if type == SOCK_STREAM, port == 0 { XCTAssertEqual(listen(descriptor, 8), 0) }
        return (descriptor, UInt16(bigEndian: address.sin_port))
    }

    // MARK: ARP, ICMP, UDP, RIP

    func testAddressRequestsAndPingsAreAnswered() {
        arrive()
        // A search for its own address must stay without an answer.
        network.sendFrame([UInt8](repeating: 0xff, count: 6) + guestHardware + [8, 6, 0, 1, 8, 0, 6, 4, 0, 1] + guestHardware + guest
            + [0, 0, 0, 0, 0, 0] + guest)
        var echo: [UInt8] = [8, 0, 0, 0, 0x12, 0x34, 0, 1] + (0..<4000).map { UInt8(truncatingIfNeeded: $0) }
        echo.replaceSubrange(2..<4, with: half(Int(UserModeNetwork.checksum(echo[...]))))
        // In fragments, the last first.
        sendPacket(1, to: gateway, Array(echo[2960...]), flagsAndOffset: 370)
        sendPacket(1, to: gateway, Array(echo[..<1480]), flagsAndOffset: 0x2000)
        sendPacket(1, to: gateway, Array(echo[1480..<2960]), flagsAndOffset: 0x2000 | 185)
        let reply = nextPacket(1)
        XCTAssertEqual(reply?.source, gateway)
        XCTAssertEqual(reply?.payload.first, 0)
        XCTAssertEqual(reply.map { Array($0.payload[4...]) }, Array(echo[4...]))
        XCTAssertEqual(reply.map { UserModeNetwork.checksum($0.payload[...]) }, 0)
    }

    func testDatagramsReachTheHostAndComeBack() {
        arrive()
        let host = hostSocket(SOCK_DGRAM)
        let content = (0..<3000).map { UInt8(truncatingIfNeeded: $0 * 7) }
        let datagram = half(1234) + half(Int(host.port)) + half(8 + content.count) + [0, 0] + content
        sendPacket(17, to: gateway, Array(datagram[..<1480]), flagsAndOffset: 0x2000, identification: 8)
        sendPacket(17, to: gateway, Array(datagram[1480..<2960]), flagsAndOffset: 0x2000 | 185, identification: 8)
        sendPacket(17, to: gateway, Array(datagram[2960...]), flagsAndOffset: 370, identification: 8)
        var buffer = [UInt8](repeating: 0, count: 65536), source = sockaddr(), length = socklen_t(MemoryLayout<sockaddr>.size)
        let count = recvfrom(host.descriptor, &buffer, buffer.count, 0, &source, &length)
        XCTAssertEqual(count, 3000)
        XCTAssertEqual(Array(buffer[0..<max(count, 0)]), content)
        sendto(host.descriptor, Array(content.reversed()), content.count, 0, &source, length)
        let reply = nextPacket(17)
        XCTAssertEqual(reply?.source, gateway, "not 127.0.0.1")
        XCTAssertEqual(reply.map { Array($0.payload[0..<6]) }, half(Int(host.port)) + half(1234) + half(3008))
        XCTAssertEqual(reply.map { Array($0.payload[8...]) }, content.reversed())
    }

    func testRoutingDaemonIsToldTheDefaultRoute() {
        // Before anything else has been said, as routed does at its start.
        let request = half(520) + half(520) + half(32) + [0, 0, 1, 1] + [UInt8](repeating: 0, count: 21) + [16]
        sendPacket(17, to: [10, 0, 2, 255], request)
        let reply = nextPacket(17)
        XCTAssertEqual(reply?.source, gateway)
        XCTAssertEqual(reply.map { Array($0.payload[0..<4] + $0.payload[8...]) },
                       half(520) + half(520) + [2, 1, 0, 0, 0, 2] + [UInt8](repeating: 0, count: 17) + [1])
    }

    // MARK: TCP

    private struct Segment { let source: [UInt8], sourcePort: Int, port: Int, sequence: UInt32, acknowledgement: UInt32, flags: UInt8, window: Int, content: [UInt8] }

    private func nextSegment(within seconds: Double = 5) -> Segment? {
        nextPacket(6, within: seconds).map { source, bytes in
            Segment(source: source, sourcePort: number(bytes, 0, 2), port: number(bytes, 2, 2), sequence: UInt32(number(bytes, 4, 4)),
                    acknowledgement: UInt32(number(bytes, 8, 4)), flags: bytes[13], window: number(bytes, 14, 2),
                    content: Array(bytes[(Int(bytes[12] >> 4) * 4)...]))
        }
    }
    private func sendSegment(from port: Int, to destination: [UInt8], _ destinationPort: Int, _ sequence: UInt32, _ acknowledgement: UInt32,
                             _ flags: UInt8, window: Int = 60000, _ content: [UInt8] = []) {
        var segment = half(port) + half(destinationPort) + word(sequence) + word(acknowledgement) + [flags & 2 != 0 ? 0x60 : 0x50, flags]
        segment += half(window) + [0, 0, 0, 0] + (flags & 2 != 0 ? [2, 4] + half(1460) : []) + content
        let pseudo = guest + destination + [0, 6] + half(segment.count) + segment
        segment.replaceSubrange(16..<18, with: half(Int(UserModeNetwork.checksum(pseudo[...]))))
        sendPacket(6, to: destination, segment)
    }

    private func connectToHost(_ port: UInt16) -> UInt32 {
        sendSegment(from: 1500, to: gateway, Int(port), 1000, 0, 2)
        let answer = nextSegment()
        XCTAssertEqual(answer?.flags, 0x12)
        XCTAssertEqual(answer?.acknowledgement, 1001)
        let next = (answer?.sequence ?? 0) &+ 1
        sendSegment(from: 1500, to: gateway, Int(port), 1001, next, 0x10)
        return next
    }

    func testRefusedConnectionsAreReset() {
        arrive()
        let host = hostSocket(SOCK_STREAM)
        close(host.descriptor)
        sendSegment(from: 1500, to: gateway, Int(host.port), 1000, 0, 2)
        let answer = nextSegment()
        XCTAssertEqual(answer?.flags, 0x14)
        XCTAssertEqual(answer?.acknowledgement, 1001)
    }

    /// Every seventh segment from the network is dropped, and the window
    /// closes now and then; the file must arrive whole all the same.
    func testDownloadSurvivesLossAndClosedWindows() {
        arrive()
        let host = hostSocket(SOCK_STREAM)
        var next = connectToHost(host.port)
        let peer = accept(host.descriptor, nil, nil)
        descriptors.append(peer)
        let content = (0..<150_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) }
        DispatchQueue.global().async {
            var position = 0
            while position < content.count {
                let count = content[position...].withUnsafeBytes { send(peer, $0.baseAddress, $0.count, 0) }
                if count <= 0 { break }
                position += count
            }
            shutdown(peer, SHUT_WR)
        }
        var received = [UInt8](), hasEnded = false, segmentCount = 0
        while !hasEnded, let segment = nextSegment() {
            segmentCount += 1
            if segmentCount % 7 == 0 { continue }
            let isWindowClosed = segmentCount % 50 == 0
            if segment.sequence == next {
                received += segment.content
                next &+= UInt32(segment.content.count)
                if segment.flags & 1 != 0 { next &+= 1; hasEnded = true }
            }
            sendSegment(from: 1500, to: gateway, Int(host.port), 1001, next, 0x10, window: isWindowClosed ? 0 : 20000)
        }
        XCTAssertTrue(hasEnded)
        XCTAssertEqual(received.count, content.count)
        XCTAssertTrue(received == content)
        // The other direction is still open.
        sendSegment(from: 1500, to: gateway, Int(host.port), 1001, next, 0x19, Array("bye".utf8))
        var buffer = [UInt8](repeating: 0, count: 16)
        XCTAssertEqual(recv(peer, &buffer, 16, 0), 3)
        XCTAssertEqual(recv(peer, &buffer, 16, 0), 0, "the guest's end arrives too")
        XCTAssertEqual(nextSegment()?.acknowledgement, 1005)
    }

    func testUploadTakesOnlyWhatComesNext() {
        arrive()
        let host = hostSocket(SOCK_STREAM)
        let next = connectToHost(host.port), peer = accept(host.descriptor, nil, nil)
        descriptors.append(peer)
        sendSegment(from: 1500, to: gateway, Int(host.port), 1006, next, 0x18, Array("world".utf8))
        XCTAssertEqual(nextSegment()?.acknowledgement, 1001, "a gap is not acknowledged")
        sendSegment(from: 1500, to: gateway, Int(host.port), 1001, next, 0x18, Array("hello".utf8))
        XCTAssertEqual(nextSegment()?.acknowledgement, 1006)
        // Repeated with more after it.
        sendSegment(from: 1500, to: gateway, Int(host.port), 1003, next, 0x18, Array("lloworld".utf8))
        XCTAssertEqual(nextSegment()?.acknowledgement, 1011)
        var text = [UInt8]()
        while text.count < 10 {
            var buffer = [UInt8](repeating: 0, count: 64)
            let count = recv(peer, &buffer, 64, 0)
            guard count > 0 else { break }
            text += buffer[0..<count]
        }
        XCTAssertEqual(String(decoding: text, as: UTF8.self), "helloworld")
    }

    func testForwardedPortOpensAConnectionToTheGuest() throws {
        let probe = hostSocket(SOCK_STREAM)
        close(probe.descriptor)
        network.stop()
        network = try XCTUnwrap(UserModeNetwork(forwards: [.init(hostPort: probe.port, guestPort: 23)]))
        XCTAssertNil(UserModeNetwork(forwards: [.init(hostPort: probe.port, guestPort: 23)]), "the port is taken")
        arrive()
        let client = hostSocket(SOCK_STREAM, port: probe.port)
        let opening = try XCTUnwrap(nextSegment())
        XCTAssertEqual(opening.flags, 2)
        XCTAssertEqual(opening.port, 23)
        XCTAssertEqual(opening.source, gateway)
        sendSegment(from: 23, to: gateway, opening.sourcePort, 5000, opening.sequence &+ 1, 0x12)
        XCTAssertEqual(nextSegment()?.acknowledgement, 5001)
        sendSegment(from: 23, to: gateway, opening.sourcePort, 5001, opening.sequence &+ 1, 0x18, Array("login: ".utf8))
        var buffer = [UInt8](repeating: 0, count: 64)
        XCTAssertEqual(recv(client.descriptor, &buffer, 64, 0), 7)
        XCTAssertEqual(String(decoding: buffer[0..<7], as: UTF8.self), "login: ")
    }

    /// Writing to a connection that was reset before it was accepted raises
    /// SIGPIPE, which would end this program.
    func testAPartOfXIRICanConnectToTheGuest() throws {
        let early = try XCTUnwrap(network.connectToGuest(port: 6000))
        descriptors.append(early)
        var byte: UInt8 = 0
        XCTAssertEqual(read(early, &byte, 1), 0, "nobody has been heard yet")
        // One with the factory address is left alone.
        let factory: [UInt8] = [192, 0, 2, 1], question: [UInt8] = [8, 6, 0, 1, 8, 0, 6, 4, 0, 1]
        network.sendFrame([UInt8](repeating: 0xff, count: 6) + guestHardware + question + guestHardware + factory + [0, 0, 0, 0, 0, 0] + factory)
        let unwanted = try XCTUnwrap(network.connectToGuest(port: 6000))
        descriptors.append(unwanted)
        XCTAssertEqual(read(unwanted, &byte, 1), 0)
        XCTAssertNil(nextPacket(6, within: 0.3))
        // A guest that only looks for a double of its address is known, too.
        network.sendFrame([UInt8](repeating: 0xff, count: 6) + guestHardware + [8, 6, 0, 1, 8, 0, 6, 4, 0, 1] + guestHardware + guest
            + [0, 0, 0, 0, 0, 0] + guest)
        let descriptor = try XCTUnwrap(network.connectToGuest(port: 6000))
        descriptors.append(descriptor)
        let opening = try XCTUnwrap(nextPacket(6))
        XCTAssertEqual(opening.source, gateway)
        XCTAssertEqual(number(opening.payload, 2, 2), 6000)
        XCTAssertEqual(opening.payload[13], 2)
    }

    func testAForwardedConnectionResetAtOnceDoesNoHarm() throws {
        let probe = hostSocket(SOCK_STREAM)
        close(probe.descriptor)
        descriptors.removeLast()
        network.stop()
        network = try XCTUnwrap(UserModeNetwork(forwards: [.init(hostPort: probe.port, guestPort: 23)]))
        arrive()
        for _ in 0..<40 {
            let client = hostSocket(SOCK_STREAM, port: probe.port)
            var reset = linger(l_onoff: 1, l_linger: 0)
            setsockopt(client.descriptor, SOL_SOCKET, SO_LINGER, &reset, socklen_t(MemoryLayout<linger>.size))
            close(client.descriptor)
            descriptors.removeLast()
            while let opening = nextSegment(within: 0.02) {
                guard opening.flags == 2 else { continue }
                sendSegment(from: 23, to: gateway, opening.sourcePort, 5000, opening.sequence &+ 1, 0x12)
                for part in 0..<3 as Range<UInt32> { sendSegment(from: 23, to: gateway, opening.sourcePort, 5001 + part * 6, opening.sequence &+ 1, 0x18, Array("login:".utf8)) }
            }
        }
        let client = hostSocket(SOCK_STREAM, port: probe.port)
        _ = client
        XCTAssertEqual(try XCTUnwrap(nextSegment()).flags, 2, "still at work")
    }

    // MARK: Booting

    private func startBootNetwork(fileSize: Int) throws -> [UInt8] {
        let folder = NSTemporaryDirectory() + "xiri-netboot-\(UUID().uuidString)", bytes = (0..<fileSize).map { UInt8(truncatingIfNeeded: $0 * 31 >> 3) }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: folder) }
        try Data(bytes).write(to: URL(fileURLWithPath: folder + "/sa"))
        network.stop()
        network = try XCTUnwrap(UserModeNetwork(bootSource: openNetworkBootSource(path: folder)))
        return bytes
    }

    func testAMachineWithoutAnAddressBootsAFile() throws {
        let bytes = try startBootNetwork(fileSize: 1300)
        var request = [UInt8](repeating: 0, count: 300)
        request.replaceSubrange(0..<8, with: [1, 1, 6, 0, 1, 2, 3, 4])
        request.replaceSubrange(28..<34, with: guestHardware)
        request.replaceSubrange(108..<111, with: Array("/sa".utf8))
        // From 0.0.0.0 to everyone, without a checksum.
        let datagram = half(68) + half(67) + half(308) + [0, 0] + request
        var header: [UInt8] = [0x45, 0] + half(20 + datagram.count) + [0, 1, 0, 0, 64, 17, 0, 0, 0, 0, 0, 0, 255, 255, 255, 255]
        header.replaceSubrange(10..<12, with: half(Int(UserModeNetwork.checksum(header[...]))))
        network.sendFrame([UInt8](repeating: 0xff, count: 6) + guestHardware + [8, 0] + header + datagram)
        let reply = try XCTUnwrap(nextPacket(17))
        XCTAssertEqual(reply.source, gateway); XCTAssertEqual(number(reply.payload, 0, 4), 67 << 16 | 68)
        XCTAssertEqual(Array(reply.payload[24..<28]), guest)
        arrive()

        func send(_ content: [UInt8], to port: Int) { sendPacket(17, to: gateway, half(700) + half(port) + half(8 + content.count) + [0, 0] + content) }
        send([0, 1] + Array("/sa".utf8) + [0] + Array("octet".utf8) + [0], to: 69)
        var received = [UInt8]()
        while true {
            let block = try XCTUnwrap(nextPacket(17)).payload
            XCTAssertEqual(block[9], 3)
            received += block[12...]
            send([0, 4, block[10], block[11]], to: number(block, 0, 2))
            if block.count < 524 { break }
        }
        XCTAssertEqual(received, bytes)
    }

    /// The PROM takes packets only for the address it has; and a fragment's
    /// data that looks like the boot server's port is still data.
    func testFactoryAddressAndFragmentsThatLookLikeABootRequest() throws {
        _ = try startBootNetwork(fileSize: 10)
        arrive()
        let host = hostSocket(SOCK_DGRAM)
        var content = [UInt8](repeating: 0, count: 4000)
        for index in stride(from: 1, to: content.count, by: 2) { content[index] = 67 }
        let datagram = half(900) + half(Int(host.port)) + half(8 + content.count) + [0, 0] + content
        for offset in stride(from: 0, to: datagram.count, by: 1480) {
            let end = min(datagram.count, offset + 1480)
            sendPacket(17, to: gateway, Array(datagram[offset..<end]), flagsAndOffset: offset / 8 | (end < datagram.count ? 0x2000 : 0), identification: 77)
        }
        var buffer = [UInt8](repeating: 0, count: 8192)
        XCTAssertEqual(recv(host.descriptor, &buffer, buffer.count, 0), 4000)
        var request = [UInt8](repeating: 0, count: 300)
        request.replaceSubrange(0..<4, with: [1, 1, 6, 0])
        request.replaceSubrange(12..<16, with: [192, 0, 2, 1])
        request.replaceSubrange(28..<34, with: guestHardware)
        sendPacket(17, to: gateway, half(68) + half(67) + half(308) + [0, 0] + request)
        let deadline = Date().addingTimeInterval(5)
        var frame: [UInt8]?
        while frame == nil, Date() < deadline { frame = network.receiveFrame(); if frame == nil { usleep(500) } }
        XCTAssertEqual(try XCTUnwrap(frame)[30..<34], [192, 0, 2, 1])
        XCTAssertEqual(try XCTUnwrap(frame)[58..<62], guest[...], "the address it is given")
    }

    /// As inst does it: rcmd with an error connection, a shell, a long dd, and
    /// an interrupt in the middle of it.
    func testRemoteShellReadsAFileAndCanBeInterrupted() throws {
        let bytes = try startBootNetwork(fileSize: 3_000_000)
        arrive()
        var next = connectToHost(514), sent: UInt32 = 1001
        func type(_ content: [UInt8]) { sendSegment(from: 1500, to: gateway, 514, sent, next, 0x18, content); sent &+= UInt32(content.count) }
        type(Array("1022".utf8) + [0])
        // The second connection comes from a port only a server may use.
        var opening: Segment?
        while opening == nil { let segment = try XCTUnwrap(nextSegment()); if segment.flags == 2 { opening = segment } }
        let errorPort = opening!.sourcePort
        XCTAssertEqual(opening!.port, 1022); XCTAssertLessThan(errorPort, 1024)
        var errorNext = opening!.sequence &+ 1
        sendSegment(from: 1022, to: gateway, errorPort, 7000, errorNext, 0x12)
        type(Array("root".utf8) + [0] + Array("guest".utf8) + [0] + Array("/bin/sh".utf8) + [0])

        var output = [UInt8](), errors = [UInt8]()
        /// Takes in what comes until a condition holds.
        func listen(until isDone: () -> Bool) {
            let end = Date().addingTimeInterval(20)
            while !isDone(), Date() < end {
                guard let segment = nextSegment(within: 1), !segment.content.isEmpty else { continue }
                if segment.port == 1500 {
                    if segment.sequence == next { output += segment.content; next &+= UInt32(segment.content.count) }
                    sendSegment(from: 1500, to: gateway, 514, sent, next, 0x10)
                } else {
                    if segment.sequence == errorNext { errors += segment.content; errorNext &+= UInt32(segment.content.count) }
                    sendSegment(from: 1022, to: gateway, errorPort, 7001, errorNext, 0x10)
                }
            }
            XCTAssertTrue(isDone())
        }
        func ends(_ text: String) -> () -> Bool { { output.suffix(text.utf8.count).elementsEqual(text.utf8) } }
        func command(_ text: String, _ mark: String) { type(Array("\(text) ; ( status=$? ; trap '' 2 ; echo '\(mark)' ; echo '\(mark)'$status 1>&2 )\n".utf8)) }
        listen { output == [0] }
        type(Array("trap : 2\n".utf8))
        output = []
        command("dd if=/sa bs=1024 iseek=2900", "1IsDone")
        listen(until: ends("1IsDone\n"))
        XCTAssertEqual(output.dropLast(8).count, bytes.count - 2900 * 1024)
        XCTAssertEqual(Array(output.dropLast(8)), Array(bytes[(2900 * 1024)...]))
        listen { String(decoding: errors, as: UTF8.self).hasSuffix("1IsDone0\n") }

        output = []
        command("dd if=/sa bs=1024", "2IsDone")
        listen { output.count > 100_000 }
        sendSegment(from: 1022, to: gateway, errorPort, 7001, errorNext, 0x18, [2])
        listen(until: ends("2IsDone\n"))
        XCTAssertLessThan(output.count, 2_000_000)
        XCTAssertEqual(Array(output.prefix(100_000)), Array(bytes[..<100_000]))
    }

    // MARK: FTP

    func testActiveTransfersBecomePassive() {
        var translator = FileTransferTranslator()
        func commands(_ text: String) -> String { String(decoding: translator.translateCommands(Array(text.utf8)[...]), as: UTF8.self) }
        func replies(_ text: String) -> String { String(decoding: translator.translateReplies(Array(text.utf8)[...]), as: UTF8.self) }
        XCTAssertEqual(commands("USER x\r\nPO"), "USER x\r\n")
        XCTAssertEqual(replies("331 Password\r\n"), "331 Password\r\n")
        XCTAssertEqual(commands("RT 10,0,2,15,4,1\r\n"), "PASV\r\n")
        XCTAssertEqual(replies("227 Entering Passive Mode (1,2,3,4,"), "")
        XCTAssertEqual(replies("200,10)\r\n"), "200 PORT command successful.\r\n")
        let transfer = translator.takeTransfer()
        XCTAssertEqual(transfer?.guestPort, 1025)
        XCTAssertEqual(transfer?.serverPort, 51210)
        XCTAssertNil(translator.takeTransfer())
        // A client that asks for passive mode itself is left alone.
        XCTAssertEqual(commands("PASV\r\n"), "PASV\r\n")
        XCTAssertEqual(replies("227 Entering Passive Mode (1,2,3,4,5,6)\r\n"), "227 Entering Passive Mode (1,2,3,4,5,6)\r\n")
        XCTAssertEqual(commands("PORT 10,0,2,15,4,2\r\n"), "PASV\r\n")
        XCTAssertEqual(replies("530 Log in first\r\n"), "530 Log in first\r\n")
        XCTAssertNil(translator.takeTransfer())
    }
}
