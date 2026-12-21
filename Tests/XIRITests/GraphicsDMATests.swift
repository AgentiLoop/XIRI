import XCTest
@testable import XIRI

/// The MC's graphics DMA engine, driven the way the IRIX 5.3 kernel does
/// (vdma.o and the LG1 driver's Lg1PixelDma).
final class GraphicsDMATests: XCTestCase {
    func makeMachine() throws -> IndigoMachine {
        var configuration = IndigoMachine.Configuration()
        configuration.mainMemorySizeInMegabytes = 16
        return try IndigoMachine(configuration: configuration)
    }

    func writeController(_ machine: IndigoMachine, _ register: UInt32, _ value: UInt32) {
        try! machine.physicalAddressSpace.writeWord(0x1fa0_0000 + register, value)
    }

    func readController(_ machine: IndigoMachine, _ register: UInt32) -> UInt32 {
        try! machine.physicalAddressSpace.readWord(0x1fa0_0000 + register)
    }

    func rex(_ machine: IndigoMachine, _ register: UInt32, _ value: UInt32) {
        try! machine.physicalAddressSpace.writeWord(0x1f3f_0000 + register, value)
    }

    let memoryBase: UInt32 = 0x0800_0000

    /// VdmaInit, vdma_set_tlb for one 4 MB region and its page table.
    func mapUserPages(_ machine: IndigoMachine, virtualAddress: UInt32, frames: [(frame: UInt32, flags: UInt32)], pageTable: UInt32) {
        writeController(machine, 0x16c, 0x2000_410c)
        for register: UInt32 in [0x154, 0x15c, 0x164] { writeController(machine, register, 0) }
        for entry in UInt32(0)..<4 { writeController(machine, 0x184 + entry * 16, 0); writeController(machine, 0x18c + entry * 16, 0) }
        writeController(machine, 0x184, virtualAddress & 0xffc0_0000)
        writeController(machine, 0x18c, (pageTable >> 12) << 6 | 2)
        for (index, page) in frames.enumerated() {
            let slot = ((virtualAddress >> 12) & 0x3ff) + UInt32(index)
            try! machine.physicalAddressSpace.writeWord(pageTable + slot * 4, (page.frame >> 12) << 6 | page.flags)
        }
    }

    /// MCdma(desc, 0) for a host-to-graphics rectangle.
    func startTransfer(_ machine: IndigoMachine, address: UInt32, width: UInt32, lines: UInt32, stride: UInt32 = 0, mode: UInt32 = 0x50, target: UInt32 = 0x1f3f_0870) {
        writeController(machine, 0x164, 0)
        writeController(machine, 0x16c, (readController(machine, 0x16c) | 0x100) & ~0x10)
        writeController(machine, 0x2004, address)
        writeController(machine, 0x2034, mode)
        writeController(machine, 0x2014, lines << 16 | width)
        writeController(machine, 0x201c, 1 << 16 | (lines == 1 ? 0 : stride))
        writeController(machine, 0x202c, target)
    }

    func testRectangleFromUserPagesReachesTheFrameBuffer() throws {
        let machine = try makeMachine()
        let graphics = machine.entryGraphics
        let pageTable = memoryBase + 0x10_0000, firstFrame = memoryBase + 0x20_3000, secondFrame = memoryBase + 0x30_7000
        let virtualAddress: UInt32 = 0x1040_2ff0   // sixteen bytes before a page boundary
        mapUserPages(machine, virtualAddress: virtualAddress, frames: [(firstFrame, 0x40000006), (secondFrame, 0x40000006)], pageTable: pageTable)
        // Three lines of eight pixels, twelve bytes apart in memory.
        for line in UInt32(0)..<3 {
            for pixel in UInt32(0)..<8 {
                let offset = 0xff0 + line * 12 + pixel
                let physical = offset < 0x1000 ? firstFrame + offset : secondFrame + offset - 0x1000
                try machine.physicalAddressSpace.writeByte(physical, UInt8(line * 16 + pixel + 1))
            }
        }
        rex(machine, 0x0c, 100); rex(machine, 0x1c, 50); rex(machine, 0x84, 107); rex(machine, 0x88, 52)
        rex(machine, 0x800, 0)
        rex(machine, 0x00, 0x3020_00a9)
        startTransfer(machine, address: virtualAddress, width: 8, lines: 3, stride: 4)
        XCTAssertEqual(readController(machine, 0x204c), 0x08, "complete")
        for line in 0..<3 {
            let start = (50 + line) * 1024 + 100
            XCTAssertEqual(Array(graphics.frameBuffer[start..<start + 8]), (1...8).map { UInt8(line * 16 + $0) })
        }
        XCTAssertEqual(graphics.frameBuffer.filter { $0 != 0 }.count, 24)
        XCTAssertEqual(readController(machine, 0x2004), virtualAddress + 36)
        XCTAssertEqual(machine.memoryController.graphicsDMAWordCount, 6)
        XCTAssertEqual(machine.interruptController.localZeroStatus & 0x10, 0, "MCdma polls with the interrupt off")
    }

    func testUnalignedWallpaperDMAKeepsNeighboringBordersAndCompletesEveryRow() throws {
        let machine = try makeMachine()
        let pageTable = memoryBase + 0x10_0000, frame = memoryBase + 0x20_0000
        let virtualBase: UInt32 = 0x1040_2000
        mapUserPages(machine, virtualAddress: virtualBase, frames: (0..<10).map { (frame + UInt32($0) * 0x1000, 0x40000006) }, pageTable: pageTable)
        for alignment in 0..<4 {
            for width in [1, 2, 5, 141, 142, 143, 144] {
                let left = 112 + alignment, top = 10, height = 159
                for y in top - 1...top + height {
                    for x in 110...260 { machine.entryGraphics.plot(x, y, 0x7e) }
                }
                for y in 0..<height {
                    for x in 0..<width {
                        try machine.physicalAddressSpace.writeByte(frame + UInt32(alignment + y * 256 + x), UInt8((x + y) % 61 + 1))
                    }
                }
                rex(machine, 0x0c, 112); rex(machine, 0x1c, UInt32(top))
                rex(machine, 0x84, UInt32(left + width - 1)); rex(machine, 0x88, UInt32(top + height - 1))
                rex(machine, 0x800, 0); rex(machine, 0x08, 0x00ff_0000)
                rex(machine, 0x00, 0x3020_00a9); rex(machine, 0x47f8, 0x807f_e000)
                startTransfer(machine, address: virtualBase + UInt32(alignment), width: UInt32(width), lines: UInt32(height), stride: UInt32(256 - width))
                let pixels = machine.entryGraphics.frameBuffer
                var mismatches = 0
                for y in top - 1...top + height {
                    for x in 110...260 {
                        let expected: UInt8 = y >= top && y < top + height && x >= left && x < left + width
                            ? UInt8((x - left + y - top) % 61 + 1) : 0x7e
                        if pixels[y * 1024 + x] != expected { mismatches += 1 }
                    }
                }
                XCTAssertEqual(mismatches, 0, "alignment \(alignment), width \(width)")
                XCTAssertEqual(readController(machine, 0x204c), 0x08)
            }
        }
    }

    /// vdma_wait: a page whose valid bit the kernel cleared to sample
    /// references stops the engine with only bit 0 set; the kernel sets the
    /// bit and writes DMA_STDMA to carry on.
    func testInvalidPageStopsAndResumes() throws {
        let machine = try makeMachine()
        let pageTable = memoryBase + 0x10_0000, frame = memoryBase + 0x20_0000
        let virtualAddress: UInt32 = 0x0040_0ffc
        mapUserPages(machine, virtualAddress: virtualAddress, frames: [(frame, 0x40000006), (frame + 0x1000, 0x40000004)], pageTable: pageTable)
        for index in UInt32(0)..<8 { try machine.physicalAddressSpace.writeByte(frame + 0xffc + index, UInt8(0x21 + index)) }
        rex(machine, 0x0c, 0); rex(machine, 0x1c, 0); rex(machine, 0x84, 7); rex(machine, 0x88, 0)
        rex(machine, 0x800, 0)
        rex(machine, 0x00, 0x3020_00a9)
        startTransfer(machine, address: virtualAddress, width: 8, lines: 1)
        XCTAssertEqual(readController(machine, 0x204c), 0x01)
        XCTAssertEqual(readController(machine, 0x2004), virtualAddress + 4, "the fault address")
        XCTAssertEqual(Array(machine.entryGraphics.frameBuffer.prefix(8)), [0x21, 0x22, 0x23, 0x24, 0, 0, 0, 0])
        let slot = ((virtualAddress + 4) >> 12) & 0x3ff
        try machine.physicalAddressSpace.writeWord(pageTable + slot * 4, ((frame + 0x1000) >> 12) << 6 | 0x40000006)
        writeController(machine, 0x164, 0)
        writeController(machine, 0x2044, 1)
        XCTAssertEqual(readController(machine, 0x204c), 0x08)
        XCTAssertEqual(Array(machine.entryGraphics.frameBuffer.prefix(8)), [0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28])
    }

    func testUnalignedDMAResumesAtPageBoundaryWithoutOverwritingDisabledLanes() throws {
        for alignment in 1...3 {
            let machine = try makeMachine()
            let pageTable = memoryBase + 0x10_0000, frame = memoryBase + 0x20_0000
            let virtualAddress = UInt32(0x0040_0ffc + alignment)
            mapUserPages(machine, virtualAddress: virtualAddress,
                         frames: [(frame, 0x40000006), (frame + 0x1000, 0x40000004)], pageTable: pageTable)
            for x in 0..<12 { machine.entryGraphics.plot(x, 0, 0x7e) }
            for index in 0..<5 {
                try machine.physicalAddressSpace.writeByte(frame + UInt32(0xffc + alignment + index), UInt8(0x21 + index))
            }
            rex(machine, 0x0c, 0); rex(machine, 0x1c, 0)
            rex(machine, 0x84, UInt32(alignment + 4)); rex(machine, 0x88, 0)
            rex(machine, 0x800, 0); rex(machine, 0x00, 0x3020_00a9)
            startTransfer(machine, address: virtualAddress, width: 5, lines: 1)
            XCTAssertEqual(readController(machine, 0x204c), 0x01)
            XCTAssertEqual(readController(machine, 0x2004), 0x0040_1000)
            XCTAssertEqual(machine.memoryController.graphicsDMAWordCount, 1)
            var expected = [UInt8](repeating: 0x7e, count: 12)
            for index in 0..<(4 - alignment) { expected[alignment + index] = UInt8(0x21 + index) }
            XCTAssertEqual(Array(machine.entryGraphics.frameBuffer.prefix(12)), expected)
            try machine.physicalAddressSpace.writeWord(pageTable + 4, ((frame + 0x1000) >> 12) << 6 | 0x40000006)
            writeController(machine, 0x164, 0); writeController(machine, 0x2044, 1)
            for index in 0..<5 { expected[alignment + index] = UInt8(0x21 + index) }
            XCTAssertEqual(readController(machine, 0x204c), 0x08)
            XCTAssertEqual(readController(machine, 0x2004), virtualAddress + 5)
            XCTAssertEqual(machine.memoryController.graphicsDMAWordCount, 2)
            XCTAssertEqual(Array(machine.entryGraphics.frameBuffer.prefix(12)), expected)
        }
    }

    /// Graphics to host: LDPIXEL words into a writable page; a page without
    /// the dirty bit is not written.
    func testPixelsReadBackIntoMemory() throws {
        let machine = try makeMachine()
        let pageTable = memoryBase + 0x10_0000, frame = memoryBase + 0x20_0000
        let virtualAddress: UInt32 = 0x7fc0_1000
        mapUserPages(machine, virtualAddress: virtualAddress, frames: [(frame, 0x40000006), (frame + 0x1000, 0x40000002)], pageTable: pageTable)
        for x in 0..<16 { machine.entryGraphics.plot(x, 3, UInt8(0x40 + x)) }
        rex(machine, 0x0c, 0); rex(machine, 0x1c, 3); rex(machine, 0x84, 15); rex(machine, 0x88, 3)
        rex(machine, 0x800, 0)
        rex(machine, 0x00, 0x0020_00ab)
        _ = try machine.physicalAddressSpace.readWord(0x1f3f_0870)   // the first fetch
        startTransfer(machine, address: virtualAddress, width: 12, lines: 1, mode: 0x52)
        XCTAssertEqual(readController(machine, 0x204c), 0x08)
        XCTAssertEqual(machine.physicalAddressSpace.copyFromPhysicalMemory(physicalAddress: frame, byteCount: 13),
                       (0..<12).map { UInt8(0x40 + $0) } + [0])
        startTransfer(machine, address: virtualAddress + 0x1000, width: 4, lines: 1, mode: 0x52)
        XCTAssertEqual(readController(machine, 0x204c), 0x01, "clean page")
        XCTAssertEqual(try machine.physicalAddressSpace.readWord(frame + 0x1000), 0)
    }

    /// The kernel's start-up probe (tst_vdma_intr): a four-byte fill of one
    /// word with the interrupt enabled must raise local 0 bit 4.
    func testProbeFillRaisesTheDoneInterruptAndCauseWriteClearsIt() throws {
        let machine = try makeMachine()
        writeController(machine, 0x16c, 0x2000_410c)
        writeController(machine, 0x16c, (readController(machine, 0x16c) | 0x10) & ~0x100)
        writeController(machine, 0x2004, memoryBase + 0x1000)
        writeController(machine, 0x2034, 0x5a)
        writeController(machine, 0x201c, 0x10000)
        writeController(machine, 0x2014, 0x10004)
        writeController(machine, 0x202c, 0x89ab_cdef)
        XCTAssertEqual(readController(machine, 0x204c), 0x08, "complete, not running")
        XCTAssertEqual(try machine.physicalAddressSpace.readWord(memoryBase + 0x1000), 0x89ab_cdef)
        XCTAssertEqual(try machine.physicalAddressSpace.readWord(memoryBase + 0x1004), 0)
        XCTAssertEqual(machine.interruptController.localZeroStatus & 0x10, 0x10)
        XCTAssertEqual(machine.memoryController.cpuErrorStatus, 0)
        writeController(machine, 0x164, 0)
        XCTAssertEqual(machine.interruptController.localZeroStatus & 0x10, 0)
    }

    /// The boot PROM clears main memory with one fill: 2048 lines of 32768
    /// bytes (here fewer) from 0x08000000, data 0.
    func testPROMMemoryClearFillsWholeLines() throws {
        let machine = try makeMachine()
        for offset: UInt32 in [0, 0x7ffc, 0x8000, 0x3_fffc, 0x4_0000] { try machine.physicalAddressSpace.writeWord(memoryBase + offset, 0xdead_beef) }
        writeController(machine, 0x16c, 0)
        writeController(machine, 0x164, 0)
        writeController(machine, 0x2004, memoryBase)
        writeController(machine, 0x2034, 0x5a)
        writeController(machine, 0x203c, 0x10000)
        writeController(machine, 0x201c, 0x10000)
        writeController(machine, 0x2014, 0x0008_8000)
        writeController(machine, 0x202c, 0)
        XCTAssertEqual(readController(machine, 0x204c), 0x08)
        for offset: UInt32 in [0, 0x7ffc, 0x8000, 0x3_fffc] { XCTAssertEqual(try machine.physicalAddressSpace.readWord(memoryBase + offset), 0) }
        XCTAssertEqual(try machine.physicalAddressSpace.readWord(memoryBase + 0x4_0000), 0xdead_beef, "one byte past the fill")
        XCTAssertEqual(readController(machine, 0x2004), memoryBase + 0x4_0000)
    }

    /// Without a matching TLB entry the transfer fails for good.
    func testMissingTranslationIsFatal() throws {
        let machine = try makeMachine()
        mapUserPages(machine, virtualAddress: 0x0040_0000, frames: [], pageTable: memoryBase + 0x10_0000)
        startTransfer(machine, address: 0x0080_0000, width: 4, lines: 1)
        XCTAssertNotEqual(readController(machine, 0x204c) & 0x36, 0)
        XCTAssertEqual(readController(machine, 0x204c) & 0x08, 0)
    }
}
