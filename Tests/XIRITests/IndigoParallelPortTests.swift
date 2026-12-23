import XCTest
@testable import XIRI

/// The Centronics port as IRIX 5.3's driver hpcplp uses it.
final class IndigoParallelPortTests: XCTestCase {
    private var memory = [UInt8](repeating: 0, count: 0x10000)
    private var controller: HighPerformancePeripheralController!
    private var port: IndigoParallelPort { controller.parallelPort }
    private var interrupt = false, now: UInt64 = 0
    private var documents = [String]()
    /// Strobe times the driver starts with.
    private let strobe: UInt32 = 0x7f70_2100

    override func setUp() {
        controller = HighPerformancePeripheralController(scsiController: WesternDigitalSCSIController(physicalAddressSpace: PhysicalAddressSpace(mainMemorySizeInBytes: 4 << 20)))
        port.mainMemoryReader = { [unowned self] in Array(memory[Int($0)..<Int($0) + $1]) }
        port.interruptLineSetter = { [unowned self] in interrupt = $0 }
        port.printer!.documentHandler = { [unowned self] in documents.append(String(decoding: $0, as: UTF8.self)) }
    }

    private func write(_ offset: UInt32, _ value: UInt32) { XCTAssertTrue(controller.writeRegister(offset: offset, byteCount: 4, value: UInt64(value))) }
    private func read(_ offset: UInt32) -> UInt32 { UInt32(controller.readRegister(offset: offset, byteCount: 4)!) }
    private func pass(_ instructions: UInt64) { now += instructions; port.advanceEmulatedTime(toInstructionCount: now) }
    private func store(_ word: UInt32, at address: Int) { for index in 0..<4 { memory[address + index] = UInt8(truncatingIfNeeded: word >> (24 - 8 * index)) } }

    /// Buffers in a chain of descriptors from 0x100, sent as plp_dma does.
    private func start(_ parts: [String]) {
        var buffer = 0x1000
        for (index, part) in parts.enumerated() {
            let descriptor = 0x100 + index * 12, isLast = index == parts.count - 1
            memory.replaceSubrange(buffer..<buffer + part.utf8.count, with: Array(part.utf8))
            store(UInt32(part.utf8.count), at: descriptor)
            store(UInt32(buffer) | (isLast ? 0x8000_0000 : 0), at: descriptor + 4)
            store(isLast ? 0 : UInt32(descriptor + 12), at: descriptor + 8)
            buffer += 0x1000
        }
        write(0xac, 0x0bad_bad0)
        write(0xa8, 0x1bad)
        write(0xb0, 0x100)
        XCTAssertTrue(controller.writeRegister(offset: 0x135, byteCount: 1, value: 3))
        write(0xb4, strobe | 0x80)
    }
    /// plp_stop_dma, at the interrupt and once more when the port is closed.
    private func stop() { write(0xb4, read(0xb4) & ~0x80) }

    func testPrinterIsOnLineAndWell() {
        XCTAssertEqual(controller.readRegister(offset: 0x135, byteCount: 1), 0x09)
        port.printer = nil
        XCTAssertEqual(controller.readRegister(offset: 0x135, byteCount: 1), 0)
    }

    func testChainIsPrintedAndInterruptsOnce() {
        start(["Hello, ", "Indigo"])
        XCTAssertFalse(interrupt)
        XCTAssertEqual(read(0xb4) & 0x82, 0x80)
        pass(7 * 381)
        XCTAssertFalse(interrupt, "one buffer is left")
        XCTAssertEqual(read(0xb0), 0)
        XCTAssertEqual(read(0xa8), 6)
        pass(6 * 381)
        XCTAssertTrue(interrupt)
        XCTAssertEqual(read(0xb4) & 0x82, 0x02)
        XCTAssertEqual([read(0xa8), read(0xb0)], [0, 0], "the driver counts what is left by these")
        stop()
        XCTAssertFalse(interrupt)
        XCTAssertEqual(documents, [])
        stop()
        XCTAssertEqual(documents, ["Hello, Indigo"], "closing the port ends the document")
    }

    func testTwoWritesOfOneProgramAreOneDocument() {
        for part in ["one ", "two"] { start([part]); pass(10_000); stop() }
        stop()
        XCTAssertEqual(documents, ["one two"])
    }

    func testStoppedTransferIsNotPrinted() {
        start(["cancelled"])
        stop()
        pass(1_000_000)
        XCTAssertFalse(interrupt)
        XCTAssertEqual(documents, [])
    }

    func testGuestWaitsForAPrinter() {
        let printer = port.printer
        port.printer = nil
        start(["late"])
        pass(1_000_000)
        XCTAssertFalse(interrupt)
        port.printer = printer
        pass(1)
        XCTAssertTrue(interrupt)
        stop(); stop()
        XCTAssertEqual(documents, ["late"])
    }

    func testResetForgetsTheDocument() {
        start(["wrong"]); pass(10_000); stop()
        _ = controller.writeRegister(offset: 0x135, byteCount: 1, value: 0)
        _ = controller.writeRegister(offset: 0x135, byteCount: 1, value: 3)
        stop()
        XCTAssertEqual(documents, [])
    }

    func testReadingFromThePrinterFindsNothingAndCanBeFlushed() {
        write(0xb0, 0x100)
        write(0xb4, strobe | 0x90)
        pass(1_000_000)
        XCTAssertFalse(interrupt)
        write(0xb4, read(0xb4) | 0x40)
        XCTAssertEqual(read(0xb4) & 0x80, 0)
    }

    func testControlDAndSilenceEndDocuments() {
        let printer = port.printer!
        printer.receive(Array("\u{4}%!PS one\u{4}%!PS two".utf8), atInstruction: 0)
        XCTAssertEqual(documents, ["%!PS one"])
        printer.advanceEmulatedTime(toInstructionCount: IndigoPrinter.quietInstructions)
        XCTAssertEqual(documents, ["%!PS one", "%!PS two"])
        // Elsewhere control-D is a byte like any other.
        printer.receive([0x1b, 0x04, 0x05], atInstruction: 0)
        printer.finishDocument()
        XCTAssertEqual(documents.last, "\u{1b}\u{4}\u{5}")
    }
}
