import XCTest
@testable import XIRI

final class ExpressGraphicsIntegrationTests: XCTestCase {
    private func makeMachine(xs24: Bool = false, entry: Bool = true) throws -> IndigoMachine {
        var configuration = IndigoMachine.Configuration()
        configuration.hasEntryGraphics = entry
        configuration.usesExperimentalXS24 = xs24
        return try IndigoMachine(configuration: configuration)
    }

    func testDefaultRemainsLG1() throws {
        let machine = try makeMachine()
        XCTAssertNil(machine.expressGraphics)
        XCTAssertEqual(try machine.physicalAddressSpace.readWord(0x1f06_a07c), 0)
        XCTAssertTrue(machine.timedDevices.contains { $0 === machine.entryGraphics })
        XCTAssertNotNil(machine.entryGraphics.verticalRetraceHandler)
    }

    func testXS24ReplacesLG1AndDoesNotTickItsRetrace() throws {
        let machine = try makeMachine(xs24: true)
        XCTAssertNotNil(machine.expressGraphics)
        XCTAssertEqual(try machine.physicalAddressSpace.readWord(0x1f06_a07c), 0xdead_beef)
        // No Entry graphics registers: the GR2 slot answers there with zero.
        try machine.physicalAddressSpace.writeWord(0x1f3f_000c, 0x1234_5678)
        XCTAssertEqual(try machine.physicalAddressSpace.readWord(0x1f3f_000c), 0)
        XCTAssertFalse(machine.timedDevices.contains { $0 === machine.entryGraphics })
        XCTAssertNil(machine.entryGraphics.verticalRetraceHandler)
        try machine.physicalAddressSpace.writeWord(0x1f00_0040, 0x1234_5678)
        XCTAssertEqual(machine.expressGraphics?.readRegister(offset: 0x40, byteCount: 4), 0x1234_5678)
    }

    func testXS24DrivesTheVerticalStatusBitThePROMPolls() throws {
        let machine = try makeMachine(xs24: true)
        let graphics = try XCTUnwrap(machine.expressGraphics)
        XCTAssertTrue(machine.timedDevices.contains { $0 === graphics })
        // INT2 mappable status, bit 0: high outside vertical blanking.
        XCTAssertEqual(try machine.physicalAddressSpace.readByte(0x1fb8_01d3) & 1, 1)
        try machine.physicalAddressSpace.writeByte(0x1f06_c004, 1)
        try machine.physicalAddressSpace.writeByte(0x1f06_c058, 0x3c)
        graphics.advanceEmulatedTime(toInstructionCount: ExpressGraphics.instructionsPerFrame)
        XCTAssertEqual(try machine.physicalAddressSpace.readByte(0x1fb8_01d3) & 1, 0)
        graphics.advanceEmulatedTime(toInstructionCount: ExpressGraphics.instructionsPerFrame
                                         + ExpressGraphics.instructionsPerVerticalBlanking)
        XCTAssertEqual(try machine.physicalAddressSpace.readByte(0x1fb8_01d3) & 1, 1)
        // The retrace interrupt latch needs arming, as with LG1.
        XCTAssertEqual(machine.interruptController.localOneStatus & 0x80, 0)
        try machine.physicalAddressSpace.writeByte(0x1fb8_01df, 0x08)
        graphics.advanceEmulatedTime(toInstructionCount: 2 * ExpressGraphics.instructionsPerFrame)
        XCTAssertEqual(machine.interruptController.localOneStatus & 0x80, 0x80)
        XCTAssertEqual(try makeMachine().interruptController.mappableStatus & 1, 0)
    }

    func testNoGraphicsRemainsUnmapped() throws {
        let machine = try makeMachine(entry: false)
        XCTAssertNil(machine.expressGraphics)
        XCTAssertThrowsError(try machine.physicalAddressSpace.readWord(0x1f06_a07c))
        XCTAssertThrowsError(try machine.physicalAddressSpace.readWord(0x1f3f_0000))
    }

    func testXS24DoesNotUseLG1DMAFastPath() throws {
        let machine = try makeMachine(xs24: true)
        var accesses = [ExpressGraphics.RegisterAccess]()
        machine.expressGraphics?.registerAccessHandler = { accesses.append($0) }
        _ = machine.memoryController.graphicsDMAWordWriter?(0x1f3f_0870, 0x1234_5678, 0xf)
        XCTAssertEqual(accesses.count, 1)
        XCTAssertEqual(accesses.first?.offset, 0x3f0870)
        XCTAssertEqual(accesses.first?.wasWrite, true)
        // The GR2 slot takes the word and ignores it; LG1 never sees it.
        XCTAssertEqual(accesses.first?.handled, true)
        XCTAssertEqual(machine.entryGraphics.frameBufferGeneration, 0)
    }

    func testObserverReportsSuccessfulAndRejectedAccessesWithoutChangingResults() {
        let graphics = ExpressGraphics()
        var accesses = [ExpressGraphics.RegisterAccess]()
        graphics.registerAccessHandler = { accesses.append($0) }
        XCTAssertTrue(graphics.writeRegister(offset: 0, byteCount: 4, value: 0x1234_5678))
        XCTAssertEqual(graphics.readRegister(offset: 0, byteCount: 4), 0x1234_5678)
        XCTAssertEqual(graphics.readRegister(offset: 0x6a07c, byteCount: 4), 0xdead_beef)
        // Revision reads succeed; an undocumented configuration value is rejected.
        XCTAssertEqual(graphics.readRegister(offset: 0x6c000, byteCount: 1), 0x0b)
        XCTAssertFalse(graphics.writeRegister(offset: 0x6c000, byteCount: 1, value: 0x46))
        XCTAssertEqual(accesses.map { $0.offset }, [0, 0, 0x6a07c, 0x6c000, 0x6c000])
        XCTAssertEqual(accesses.map { $0.byteCount }, [4, 4, 4, 1, 1])
        XCTAssertEqual(accesses.map { $0.wasWrite }, [true, false, false, false, true])
        XCTAssertEqual(accesses.map { $0.handled }, [true, true, true, true, false])
        XCTAssertEqual(accesses.map { $0.value }, [0x1234_5678, 0x1234_5678, 0xdead_beef, 0x0b, 0x46])
        graphics.registerAccessHandler = nil
        XCTAssertEqual(graphics.readRegister(offset: 0, byteCount: 4), 0x1234_5678)
        XCTAssertEqual(accesses.count, 5)
    }
}
