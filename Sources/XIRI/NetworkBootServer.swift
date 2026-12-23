// NetworkBootServer.swift
// The network's answers to a machine that boots from it: BOOTP names an
// address, a server and a file, TFTP hands the file over. Files come from a
// NetworkBootSource and are read-only.
// Written from RFC 951, 1350 and 1533, and checked against what the Indigo's
// boot PROM does with the answers.

import Foundation

struct NetworkBootServer {
    let source: NetworkBootSource
    let address: IPv4Address, nameServer: IPv4Address, defaultGuest: IPv4Address
    var report: (String) -> Void = { _ in }

    /// 192.0.2.1 is what an Indigo has before it is given an address.
    private static let unsetAddresses: Set<IPv4Address> = [IPv4Address(0), IPv4Address(192, 0, 2, 1)]

    // MARK: BOOTP

    /// The answer to a request, and whom it is for; nil for anything else.
    func answer(toBootRequest request: [UInt8]) -> (reply: [UInt8], guest: IPv4Address, hardwareAddress: [UInt8])? {
        guard request.count >= 236, request[0] == 1, request[1] == 1, request[2] == 6 else { return nil }
        let claimed = IPv4Address(request[12], request[13], request[14], request[15])
        let isUnset = Self.unsetAddresses.contains(claimed), guest = isUnset ? defaultGuest : claimed
        func bytes(_ address: IPv4Address) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: address.value >> (24 - 8 * $0)) } }
        var reply = [UInt8](repeating: 0, count: 300)
        reply[0] = 2; reply[1] = 1; reply[2] = 6
        reply.replaceSubrange(4..<8, with: request[4..<8])
        reply.replaceSubrange(12..<16, with: request[12..<16])
        // A guest that knows its address keeps it.
        if isUnset { reply.replaceSubrange(16..<20, with: bytes(guest)) }
        reply.replaceSubrange(20..<24, with: bytes(address))
        reply.replaceSubrange(28..<44, with: request[28..<44])
        // The server by the name the guest used, or a number it need not look up.
        let name = request[44..<108].prefix { $0 != 0 }
        let server = name.isEmpty ? Array(address.description.utf8) : Array(name)
        reply.replaceSubrange(44..<44 + min(63, server.count), with: server.prefix(63))
        reply.replaceSubrange(108..<236, with: request[108..<236])
        reply[235] = 0
        let options: [UInt8] = [99, 130, 83, 99, 1, 4, 255, 255, 255, 0, 3, 4] + bytes(address) + [6, 4] + bytes(nameServer) + [255]
        reply.replaceSubrange(236..<236 + options.count, with: options)
        return (reply, guest, Array(request[28..<34]))
    }

    // MARK: TFTP

    private struct Transfer {
        let name: String, file: NetworkBootFile, port: UInt16
        /// The block under way, from 1; only its low half is sent.
        var block = 1
        var sendTime: Double, sendCount = 1
        var offset: Int { (block - 1) * 512 }
    }
    /// By the guest's port.
    private var transfers = [UInt16: Transfer]()
    private var nextPort: UInt16 = 3000

    private final class MemoryFile: NetworkBootFile {
        let bytes: [UInt8]
        var size: Int { bytes.count }
        init(_ bytes: [UInt8]) { self.bytes = bytes }
        func read(at offset: Int, count: Int) -> [UInt8] { Array(bytes[min(offset, size)..<min(offset + count, size)]) }
    }

    var isWaiting: Bool { !transfers.isEmpty }
    func serves(port: UInt16) -> Bool { port == 69 || transfers.values.contains { $0.port == port } }

    typealias Datagram = (port: UInt16, content: [UInt8])

    private static func failure(_ code: UInt8, _ text: String) -> [UInt8] { [0, 5, 0, code] + Array(text.utf8) + [0] }

    private static func data(_ transfer: Transfer) -> [UInt8] {
        [0, 3, UInt8(truncatingIfNeeded: transfer.block >> 8), UInt8(truncatingIfNeeded: transfer.block)]
            + transfer.file.read(at: transfer.offset, count: 512)
    }

    /// A datagram from the guest to one of this server's ports; the answer
    /// goes back to the port it came from.
    mutating func receive(_ content: [UInt8], from guestPort: UInt16, to port: UInt16, now: Double) -> Datagram? {
        guard content.count >= 4 else { return nil }
        if port == 69 { return startTransfer(content, from: guestPort, now: now) }
        guard var transfer = transfers[guestPort], transfer.port == port else { return (port, Self.failure(5, "Unknown transfer ID")) }
        switch content[1] {
        case 4:
            // Only the block under way: answering an old acknowledgement
            // would send everything after it twice.
            guard Int(content[2]) << 8 | Int(content[3]) == transfer.block & 0xffff else { return nil }
            guard transfer.offset + 512 <= transfer.file.size else {
                report("sent \(transfer.name), \(transfer.file.size) bytes")
                transfers[guestPort] = nil
                return nil
            }
            transfer.block += 1
            (transfer.sendTime, transfer.sendCount) = (now, 1)
            transfers[guestPort] = transfer
            return (port, Self.data(transfer))
        case 5: transfers[guestPort] = nil
        default: break
        }
        return nil
    }

    private mutating func startTransfer(_ request: [UInt8], from guestPort: UInt16, now: Double) -> Datagram? {
        let fields = request[2...].split(separator: 0, maxSplits: 2, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        guard request[0] == 0, request[1] == 1 || request[1] == 2, fields.count >= 3 else { return nil }
        // The same request again: its answer was slow or is lost.
        if let transfer = transfers[guestPort], transfer.name == fields[0], transfer.block == 1 { return (transfer.port, Self.data(transfer)) }
        nextPort = nextPort >= 3999 ? 3000 : nextPort + 1
        guard request[1] == 1 else { return (nextPort, Self.failure(2, "Access violation")) }
        guard var file = source.open(fields[0]) else {
            report("the guest asked for \(fields[0]), which is not there")
            return (nextPort, Self.failure(1, "File not found"))
        }
        switch fields[1].lowercased() {
        case "octet", "binary", "image": break
        case "netascii" where file.size < 1 << 24:
            file = MemoryFile(file.read(at: 0, count: file.size).flatMap { $0 == 10 ? [13, 10] : $0 == 13 ? [13, 0] : [$0] })
        default: return (nextPort, Self.failure(4, "Illegal TFTP operation"))
        }
        let transfer = Transfer(name: fields[0], file: file, port: nextPort, sendTime: now)
        transfers[guestPort] = transfer
        return (nextPort, Self.data(transfer))
    }

    /// What was not acknowledged for a second, again; given up after ten.
    mutating func repeatUnacknowledged(now: Double) -> [(guestPort: UInt16, datagram: Datagram)] {
        var result = [(guestPort: UInt16, datagram: Datagram)]()
        for (guestPort, var transfer) in transfers where now - transfer.sendTime >= 1 {
            transfer.sendCount += 1; transfer.sendTime = now
            guard transfer.sendCount <= 10 else { transfers[guestPort] = nil; continue }
            transfers[guestPort] = transfer
            result.append((guestPort, (transfer.port, Self.data(transfer))))
        }
        return result
    }
}
