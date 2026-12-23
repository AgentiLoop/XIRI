import XCTest
@testable import XIRI

final class EmptyGraphicsSlotTests: XCTestCase {
    /// The boot PROM looks for GR2 and then LG1 without a bus error handler.
    func testProbesOfAnEmptySlotCompleteAndFindNothing() throws {
        var configuration = IndigoMachine.Configuration()
        configuration.hasEntryGraphics = false
        let machine = try IndigoMachine(configuration: configuration)
        let space = machine.physicalAddressSpace
        XCTAssertNil(machine.expressGraphics)
        XCTAssertNotEqual(try space.readWord(0x1f06_a07c), 0xdead_beef)
        try space.writeWord(0x1f3f_000c, 0x1234_5678)
        try space.writeWord(0x1f3f_0000, 0)
        _ = try space.readWord(0x1f3f_0800)
        XCTAssertNotEqual(try space.readWord(0x1f3f_0014), 0x033c_0000)
        XCTAssertEqual(machine.memoryController.gioErrorStatus, 0)
        // An expansion slot with nothing in it still times out.
        XCTAssertThrowsError(try space.readWord(0x1f40_0000))
        XCTAssertNotEqual(machine.memoryController.gioErrorStatus, 0)
    }

    func testEntryGraphicsAnswersTheSameProbe() throws {
        let space = try IndigoMachine(configuration: IndigoMachine.Configuration()).physicalAddressSpace
        try space.writeWord(0x1f3f_000c, 0x1234_5678)
        try space.writeWord(0x1f3f_0000, 0)
        _ = try space.readWord(0x1f3f_0800)
        XCTAssertEqual(try space.readWord(0x1f3f_0014), 0x033c_0000)
    }
}
