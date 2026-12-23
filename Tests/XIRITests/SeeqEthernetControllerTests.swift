import XCTest
@testable import XIRI

/// The Ethernet channel as IRIX 5.3's driver uses it.
final class SeeqEthernetControllerTests: XCTestCase {
    private final class Cable: EthernetLink {
        var sent = [[UInt8]](), waiting = [[UInt8]]()
        func sendFrame(_ frame: [UInt8]) { sent.append(frame) }
        func receiveFrame() -> [UInt8]? { waiting.isEmpty ? nil : waiting.removeFirst() }
    }

    private var machine: IndigoMachine!
    private let cable = Cable()
    private var instructionCount: UInt64 = 0
    private let station: [UInt8] = [8, 0, 0x69, 1, 2, 3]
    private let transmitRing: UInt32 = 0x0800_1000, receiveRing: UInt32 = 0x0800_2000, buffers: UInt32 = 0x0801_0000

    override func setUpWithError() throws {
        machine = try IndigoMachine(configuration: .init())
        machine.ethernetController.link = cable
        write(0x3c, 7); write(0x3c, 4)
        XCTAssertEqual(read(0x11c) & 0xff, 0x80, "the driver looks for this after a reset")
        write(0x11c, 0)
        for (index, byte) in station.enumerated() { write(0x100 + UInt32(index) * 4, UInt32(byte)) }
        write(0x11c, 0x4f)
        write(0x118, 0xbe)
    }

    private func write(_ offset: UInt32, _ value: UInt32) {
        XCTAssertTrue(machine.peripheralController.writeRegister(offset: offset, byteCount: 4, value: UInt64(value)))
    }
    private func read(_ offset: UInt32) -> UInt32 {
        UInt32(truncatingIfNeeded: machine.peripheralController.readRegister(offset: offset, byteCount: 4)!)
    }
    private func run(microseconds: UInt64) {
        for _ in 0..<microseconds / 10 {
            instructionCount += 1000
            machine.ethernetController.advanceEmulatedTime(toInstructionCount: instructionCount)
        }
    }
    private var interrupts: Bool { machine.interruptController.localZeroStatus & 0x08 != 0 }
    private func memory(_ address: UInt32) -> UInt32 { try! machine.physicalAddressSpace.readWord(address) }
    private func putDescriptor(_ address: UInt32, _ words: UInt32...) {
        for (index, word) in words.enumerated() { try! machine.physicalAddressSpace.writeWord(address + UInt32(index) * 4, word) }
    }
    private func frame(to destination: [UInt8], count: Int, seed: UInt8 = 0) -> [UInt8] {
        destination + [2, 0, 0, 0, 0, 1, 8, 0] + (14..<count).map { UInt8(truncatingIfNeeded: $0) &+ seed }
    }

    func testFramesGoOutFromSeveralBuffersAndMoreMayBeAddedMeanwhile() {
        let first = frame(to: station, count: 100), second = frame(to: station, count: 60, seed: 9)
        machine.physicalAddressSpace.copyIntoPhysicalMemory(first, physicalAddress: buffers + 1)
        machine.physicalAddressSpace.copyIntoPhysicalMemory(second, physicalAddress: buffers + 0x800)
        let ring = transmitRing
        putDescriptor(ring, 0x4000_0000 | 14, buffers + 1, ring + 16)
        putDescriptor(ring + 16, 0xc000_8000 | 86, 0x8000_0000 | (buffers + 15), ring + 32)
        write(0x10, ring); write(0x20, ring); write(0x24, ring)
        write(0x34, 0x40_0000)
        XCTAssertEqual(cable.sent, [first])
        run(microseconds: 50)
        XCTAssertFalse(interrupts, "a hundred bytes take a tenth of a millisecond")
        XCTAssertEqual(read(0x34) & 0x40_0000, 0x40_0000)
        // The driver adds a frame and takes the end marks off the last one.
        putDescriptor(ring + 32, 0xc000_8000 | 60, 0x8000_0000 | (buffers + 0x800), ring + 48)
        putDescriptor(ring + 16, 0xc000_0000 | 86, buffers + 15, ring + 32)
        run(microseconds: 100)
        XCTAssertEqual(cable.sent, [first, second])
        XCTAssertFalse(interrupts)
        run(microseconds: 100)
        XCTAssertTrue(interrupts)
        XCTAssertEqual(read(0x34) & 0x48_0000, 0x08_0000, "stopped, last frame good")
        XCTAssertEqual(read(0x20) & ~15, ring + 32, "the driver goes on from the last descriptor")
        XCTAssertEqual(read(0x3c) & 2, 2)
        write(0x3c, 6)
        XCTAssertFalse(interrupts)
    }

    func testReceivedFramesFillTheRingAndStopAtItsEnd() {
        let ring = receiveRing
        putDescriptor(ring, 0x8000_0632, buffers, ring + 16)
        putDescriptor(ring + 16, 0x8000_0632, 0x8000_0000 | (buffers + 0x800), ring)
        write(0x50, ring); write(0x54, ring + 16)
        cable.waiting = [frame(to: [8, 0, 0x69, 9, 9, 9], count: 64), frame(to: station, count: 200),
                         frame(to: [UInt8](repeating: 0xff, count: 6), count: 42), frame(to: station, count: 300)]
        run(microseconds: 100)
        XCTAssertEqual(cable.waiting.count, 4, "nothing is taken before the channel runs")
        write(0x38, 0x4000)
        run(microseconds: 1000)
        XCTAssertTrue(interrupts)
        // As the driver computes the length: 0x62f less what is left over.
        XCTAssertEqual(memory(ring) >> 31, 0)
        XCTAssertEqual(0x62f - memory(ring) & 0x1fff, 200)
        XCTAssertEqual(machine.physicalAddressSpace.copyFromPhysicalMemory(physicalAddress: buffers + 2, byteCount: 201),
                       frame(to: station, count: 200) + [0x30])
        XCTAssertEqual(0x62f - memory(ring + 16) & 0x1fff, 60, "short frames are padded")
        XCTAssertEqual(read(0x38) & 0x4000, 0)
        XCTAssertEqual(read(0x54) & ~15, ring + 16)
        XCTAssertEqual(cable.waiting.count, 1, "the rest waits until there is a buffer")
        XCTAssertEqual(machine.ethernetController.receivedFrameCount, 2)
    }

    func testMulticastGoesThroughTheHashFilter() {
        let group: [UInt8] = [1, 0, 0x5e, 0, 0, 9], other: [UInt8] = [1, 0, 0x5e, 0, 0, 5]
        XCTAssertNotEqual(SeeqEthernetController.addressHash(group[...]), SeeqEthernetController.addressHash(other[...]))
        let hash = SeeqEthernetController.addressHash(group[...])
        func setFilter(_ index: UInt32, _ value: UInt32) {
            write(0x11c, index < 6 ? 0x20 : 0x40)
            write(0x100 + (index % 6) * 4, value)
        }
        for index in 0..<8 as Range<UInt32> { setFilter(index, index == hash >> 3 ? 1 << (hash & 7) : 0) }
        write(0x11c, 0x4f); write(0x10c, 0x3f); write(0x118, 0xfe)
        putDescriptor(receiveRing, 0x8000_0632, buffers, receiveRing + 16)
        putDescriptor(receiveRing + 16, 0x8000_0632, 0x8000_0000 | (buffers + 0x800), receiveRing)
        write(0x50, receiveRing); write(0x38, 0x4000)
        cable.waiting = [frame(to: other, count: 80), frame(to: group, count: 80)]
        run(microseconds: 1000)
        XCTAssertEqual(machine.ethernetController.receivedFrameCount, 1)
        XCTAssertEqual(machine.physicalAddressSpace.copyFromPhysicalMemory(physicalAddress: buffers + 2, byteCount: 6), group)
    }

    func testLoopbackAndUnpluggedCable() {
        let own = frame(to: station, count: 70)
        machine.physicalAddressSpace.copyIntoPhysicalMemory(own, physicalAddress: buffers + 0x800)
        putDescriptor(receiveRing, 0x8000_0632, 0x8000_0000 | buffers, receiveRing)
        putDescriptor(transmitRing, 0xc000_8000 | 70, 0x8000_0000 | (buffers + 0x800), transmitRing)
        write(0x3c, 0)
        write(0x50, receiveRing); write(0x38, 0x4000)
        write(0x10, transmitRing); write(0x34, 0x40_0000)
        run(microseconds: 500)
        XCTAssertTrue(cable.sent.isEmpty)
        XCTAssertEqual(machine.physicalAddressSpace.copyFromPhysicalMemory(physicalAddress: buffers + 2, byteCount: 70), own)
        XCTAssertEqual(read(0x114) & 2, 0)
        machine.ethernetController.link = nil
        XCTAssertEqual(read(0x114) & 2, 2, "no carrier")
    }

    /// The boot PROM's driver: descriptors 20 bytes apart, the ring's address
    /// written once, and sent frames freed up to the one register 0x24 names.
    func testBootPROMSendsFrameAfterFrameWithoutNamingTheDescriptorAgain() {
        let ring = transmitRing + 8, frames = (0..<3).map { frame(to: station, count: 60 + $0, seed: UInt8($0)) }
        for (index, frame) in frames.enumerated() {
            let place = UInt32(index)
            machine.physicalAddressSpace.copyIntoPhysicalMemory(frame, physicalAddress: buffers + place * 0x800)
            putDescriptor(ring + place * 20, 0x8000_0000 | UInt32(frame.count), 0x8000_0000 | (buffers + place * 0x800), ring + (place + 1) % 3 * 20)
        }
        write(0x10, ring)
        for index in 0..<3 as Range<UInt32> {
            write(0x34, 0x40_0000)
            run(microseconds: 200)
            XCTAssertEqual(read(0x34) & 0x40_0000, 0)
            XCTAssertEqual(read(0x24), ring + index * 20)
        }
        XCTAssertEqual(cable.sent, frames)
    }

    func testLinkShowsOnTheMousePortsCarrierDetect() {
        func carrierDetect() -> UInt64 { (machine.keyboardMouseSerialController.readRegister(offset: 0x3, byteCount: 1) ?? 0) & 8 }
        XCTAssertEqual(carrierDetect(), 0, "low with a link")
        machine.ethernetController.link = nil
        XCTAssertEqual(carrierDetect(), 8)
        XCTAssertEqual((machine.serialPortsController.readRegister(offset: 0x3, byteCount: 1) ?? 0) & 8, 8)
    }
}
