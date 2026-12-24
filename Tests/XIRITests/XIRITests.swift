import XCTest
@testable import XIRI

/// Assembles big-endian instruction words into memory at kseg0 0x80020000 and runs them.
final class ProcessorTestHarness {
    let physicalAddressSpace = PhysicalAddressSpace(mainMemorySizeInBytes: 8 * 1024 * 1024)
    lazy var processor = MIPSProcessor(physicalAddressSpace: physicalAddressSpace)
    static let programPhysicalAddress: UInt32 = 0x0802_0000

    func load(_ instructionWords: [UInt32]) {
        for (index, word) in instructionWords.enumerated() {
            try! physicalAddressSpace.writeWord(ProcessorTestHarness.programPhysicalAddress + UInt32(index * 4), word)
        }
        processor.cp0Status = 0x3000_0000 // kernel mode, CP0 and CP1 usable, normal vectors
        processor.jump(to: 0x8802_0000)
    }

    func run(_ instructionWords: [UInt32], steps: Int? = nil) {
        load(instructionWords)
        processor.executeInstructions(steps ?? instructionWords.count)
    }

    func register(_ index: Int) -> UInt64 { processor.readGeneralRegister(index) }
}

// Encoders for the few formats the tests use.
func encodeImmediate(_ opcode: UInt32, _ rs: UInt32, _ rt: UInt32, _ immediate: Int32) -> UInt32 {
    (opcode << 26) | (rs << 21) | (rt << 16) | (UInt32(bitPattern: immediate) & 0xffff)
}
func encodeRegister(_ rs: UInt32, _ rt: UInt32, _ rd: UInt32, _ shift: UInt32, _ function: UInt32) -> UInt32 {
    (rs << 21) | (rt << 16) | (rd << 11) | (shift << 6) | function
}
let noOperation: UInt32 = 0

final class ProcessorInstructionTests: XCTestCase {
    func testArithmeticSignExtendsThirtyTwoBitResults() {
        let harness = ProcessorTestHarness()
        harness.run([
            encodeImmediate(0x0f, 0, 8, 0x7fff),            // lui t0, 0x7fff
            encodeImmediate(0x0d, 8, 8, 0xffff),            // ori t0, t0, 0xffff
            encodeImmediate(0x09, 8, 9, 1),                 // addiu t1, t0, 1  -> 0xffffffff80000000
            encodeRegister(8, 8, 10, 0, 0x2d),              // daddu t2, t0, t0
        ])
        XCTAssertEqual(harness.register(8), 0x7fff_ffff)
        XCTAssertEqual(harness.register(9), 0xffff_ffff_8000_0000)
        XCTAssertEqual(harness.register(10), 0xffff_fffe)
    }

    func testAddOverflowRaisesExceptionAndKeepsDestination() {
        let harness = ProcessorTestHarness()
        harness.run([
            encodeImmediate(0x0f, 0, 8, 0x7fff),
            encodeImmediate(0x0d, 8, 8, 0xffff),
            encodeImmediate(0x08, 8, 9, 1),                 // addi t1, t0, 1 overflows
        ])
        XCTAssertEqual((harness.processor.cp0Cause >> 2) & 0x1f, MIPSExceptionCode.arithmeticOverflow.rawValue)
        XCTAssertEqual(harness.register(9), 0)
        XCTAssertEqual(UInt32(truncatingIfNeeded: harness.processor.cp0ExceptionProgramCounter), 0x8802_0008)
        XCTAssertEqual(harness.processor.programCounter, 0x8000_0180)
    }

    func testBranchExecutesDelaySlot() {
        let harness = ProcessorTestHarness()
        harness.run([
            encodeImmediate(0x04, 0, 0, 2),                 // beq zero, zero, +2
            encodeImmediate(0x09, 0, 8, 5),                 // delay slot: addiu t0, zero, 5
            encodeImmediate(0x09, 0, 9, 7),                 // skipped
            encodeImmediate(0x09, 0, 10, 9),                // target
        ], steps: 3)
        XCTAssertEqual(harness.register(8), 5)
        XCTAssertEqual(harness.register(9), 0)
        XCTAssertEqual(harness.register(10), 9)
    }

    func testBranchLikelyNotTakenNullifiesDelaySlot() {
        let harness = ProcessorTestHarness()
        harness.run([
            encodeImmediate(0x09, 0, 8, 1),
            encodeImmediate(0x14, 8, 0, 4),                 // beql t0, zero (not taken)
            encodeImmediate(0x09, 0, 9, 7),                 // nullified
            encodeImmediate(0x09, 0, 10, 3),
        ], steps: 3)
        XCTAssertEqual(harness.register(9), 0)
        XCTAssertEqual(harness.register(10), 3)
    }

    func testUnalignedWordLoadAndStorePairs() {
        let harness = ProcessorTestHarness()
        try! harness.physicalAddressSpace.writeWord(0x0803_0000, 0x1122_3344)
        try! harness.physicalAddressSpace.writeWord(0x0803_0004, 0x5566_7788)
        harness.run([
            encodeImmediate(0x0f, 0, 4, Int32(bitPattern: 0x8803)),  // lui a0, 0x8803
            encodeImmediate(0x22, 4, 8, 1),                 // lwl t0, 1(a0)
            encodeImmediate(0x26, 4, 8, 4),                 // lwr t0, 4(a0)
            encodeImmediate(0x2a, 4, 8, 9),                 // swl t0, 9(a0)
            encodeImmediate(0x2e, 4, 8, 12),                // swr t0, 12(a0)
        ])
        XCTAssertEqual(harness.register(8), 0x2233_4455)
        XCTAssertEqual(try harness.physicalAddressSpace.readWord(0x0803_0008), 0x0022_3344)
        XCTAssertEqual(try harness.physicalAddressSpace.readWord(0x0803_000c), 0x5500_0000)
    }

    func testMultiplyAndDivide() {
        let harness = ProcessorTestHarness()
        harness.run([
            encodeImmediate(0x09, 0, 8, -7),
            encodeImmediate(0x09, 0, 9, 2),
            encodeRegister(8, 9, 0, 0, 0x1a),               // div t0, t1
            encodeRegister(0, 0, 10, 0, 0x12),              // mflo t2
            encodeRegister(0, 0, 11, 0, 0x10),              // mfhi t3
            encodeRegister(8, 9, 0, 0, 0x18),               // mult t0, t1
            encodeRegister(0, 0, 12, 0, 0x12),
        ])
        XCTAssertEqual(Int64(bitPattern: harness.register(10)), -3)
        XCTAssertEqual(Int64(bitPattern: harness.register(11)), -1)
        XCTAssertEqual(Int64(bitPattern: harness.register(12)), -14)
    }

    func testTranslationMissUsesRefillVectorAndTLBWriteMapsPage() {
        let harness = ProcessorTestHarness()
        // Map virtual 0x00400000 (even page) to physical 0x08100000, valid + dirty.
        harness.processor.cp0EntryHigh = 0x0040_0000
        harness.processor.cp0EntryLow0 = (UInt64(0x0810_0000 >> 12) << 6) | 0x6
        harness.processor.cp0EntryLow1 = 0
        harness.processor.cp0Index = 3
        harness.processor.writeTranslationEntry(at: 3)
        try! harness.physicalAddressSpace.writeWord(0x0810_0010, 0xcafe_f00d)
        harness.run([
            encodeImmediate(0x0f, 0, 4, 0x0040),            // lui a0, 0x0040
            encodeImmediate(0x23, 4, 8, 0x10),              // lw t0, 16(a0)
            encodeImmediate(0x23, 4, 9, 0x1000),            // lw t1, 0x1000(a0): odd page invalid
        ])
        XCTAssertEqual(harness.register(8), 0xffff_ffff_cafe_f00d)
        XCTAssertEqual((harness.processor.cp0Cause >> 2) & 0x1f, MIPSExceptionCode.translationMissOnLoad.rawValue)
        XCTAssertEqual(harness.processor.programCounter, 0x8000_0180, "invalid entry (match found) uses the general vector")

        let missHarness = ProcessorTestHarness()
        missHarness.run([
            encodeImmediate(0x0f, 0, 4, 0x0050),
            encodeImmediate(0x23, 4, 8, 0),
        ])
        XCTAssertEqual(missHarness.processor.programCounter, 0x8000_0000, "no matching entry uses the refill vector")
        XCTAssertEqual(UInt32(truncatingIfNeeded: missHarness.processor.cp0BadVirtualAddress), 0x0050_0000)
    }

    func testCompareRegisterRaisesTimerInterrupt() {
        let harness = ProcessorTestHarness()
        harness.load([UInt32](repeating: noOperation, count: 64))
        harness.processor.cp0Count = 0
        harness.processor.cp0Compare = 10
        harness.processor.cp0Status = 0x3000_8001  // IM7 + IE
        harness.processor.executeInstructions(30)
        XCTAssertEqual(harness.processor.cp0Cause & 0x7c, 0, "interrupt exception code")
        XCTAssertEqual(harness.processor.programCounter & 0xffff_f000, 0x8000_0000)
        XCTAssertNotEqual(harness.processor.cp0Cause & 0x8000, 0)
    }

    func testFloatingPointArithmeticAndCompare() {
        let harness = ProcessorTestHarness()
        harness.processor.floatingPointRegisters[0] = UInt64(Float(1.5).bitPattern)
        harness.processor.floatingPointRegisters[2] = UInt64(Float(2.25).bitPattern)
        harness.run([
            0x4600_0000 | (2 << 16) | (0 << 11) | (4 << 6) | 0x00,   // add.s f4, f0, f2
            0x4600_0000 | (2 << 16) | (0 << 11) | (0 << 6) | 0x3c,   // c.lt.s f0, f2
        ])
        XCTAssertEqual(Float(bitPattern: UInt32(truncatingIfNeeded: harness.processor.floatingPointRegisters[4])), 3.75)
        XCTAssertTrue(harness.processor.floatingPointConditionFlag)
    }
}

final class IndigoDeviceTests: XCTestCase {
    func testIntervalTimerCountsDownAtOneMegahertz() {
        let timer = InterruptControllerAndIntervalTimer()
        _ = timer.writeRegister(offset: 0x3f, byteCount: 1, value: 0xb4)  // counter 2, LSB/MSB, mode 2
        _ = timer.writeRegister(offset: 0x3b, byteCount: 1, value: 0x10)
        _ = timer.writeRegister(offset: 0x3b, byteCount: 1, value: 0x27)  // 10000
        timer.advanceEmulatedTime(toInstructionCount: 100 * 2500)         // 2500 microseconds
        _ = timer.writeRegister(offset: 0x3f, byteCount: 1, value: 0x80)  // latch counter 2
        let low = timer.readRegister(offset: 0x3b, byteCount: 1)!
        let high = timer.readRegister(offset: 0x3b, byteCount: 1)!
        XCTAssertEqual(Int(high << 8 | low), 7500)
    }

    func testTimerIsReadAtTheTimeOfTheAccess() {
        let timer = InterruptControllerAndIntervalTimer()
        var now: UInt64 = 1_250
        timer.currentTimeProvider = { now }
        for (offset, value) in [(UInt32(0x3f), UInt64(0xb4)), (0x3b, 0x10), (0x3b, 0x27)] { _ = timer.writeRegister(offset: offset, byteCount: 1, value: value) }
        now += 2_100
        _ = timer.writeRegister(offset: 0x3f, byteCount: 1, value: 0x80)
        now += 5_000
        let low = timer.readRegister(offset: 0x3b, byteCount: 1)!, high = timer.readRegister(offset: 0x3b, byteCount: 1)!
        XCTAssertEqual(high << 8 | low, 10_000 - 21)
    }

    func testTimerZeroInterruptLatchesUntilCleared() {
        let timer = InterruptControllerAndIntervalTimer()
        var assertedLines = Set<Int>()
        timer.processorInterruptLineSetter = { line, asserted in
            if asserted { assertedLines.insert(line) } else { assertedLines.remove(line) }
        }
        _ = timer.writeRegister(offset: 0x3f, byteCount: 1, value: 0xb4)  // counter 2 divides by 10
        _ = timer.writeRegister(offset: 0x3b, byteCount: 1, value: 10)
        _ = timer.writeRegister(offset: 0x3b, byteCount: 1, value: 0)
        _ = timer.writeRegister(offset: 0x3f, byteCount: 1, value: 0x34)  // counter 0, mode 2
        _ = timer.writeRegister(offset: 0x33, byteCount: 1, value: 100)
        _ = timer.writeRegister(offset: 0x33, byteCount: 1, value: 0)
        timer.advanceEmulatedTime(toInstructionCount: 100 * 999)
        XCTAssertFalse(assertedLines.contains(2))
        timer.advanceEmulatedTime(toInstructionCount: 100 * 1001)
        XCTAssertTrue(assertedLines.contains(2))
        _ = timer.writeRegister(offset: 0x23, byteCount: 1, value: 1)
        XCTAssertFalse(assertedLines.contains(2))
    }

    func testCascadedTimersKeepElapsedTicksWhenCounterTwoReloads() {
        for rewriteControlWord in [false, true] {
            let timer = InterruptControllerAndIntervalTimer()
            _ = timer.writeRegister(offset: 0x3f, byteCount: 1, value: 0xb4)
            _ = timer.writeRegister(offset: 0x3b, byteCount: 1, value: 10)
            _ = timer.writeRegister(offset: 0x3b, byteCount: 1, value: 0)
            timer.advanceEmulatedTime(toInstructionCount: 100 * 50)
            for index in 0..<2 {
                _ = timer.writeRegister(offset: 0x3f, byteCount: 1, value: UInt64(0x34 + index * 0x40))
                _ = timer.writeRegister(offset: UInt32(0x33 + index * 4), byteCount: 1, value: 5)
                _ = timer.writeRegister(offset: UInt32(0x33 + index * 4), byteCount: 1, value: 0)
            }
            timer.advanceEmulatedTime(toInstructionCount: 100 * 70)
            if rewriteControlWord {
                _ = timer.writeRegister(offset: 0x3f, byteCount: 1, value: 0xb4)
                timer.advanceEmulatedTime(toInstructionCount: 100 * 70)
                XCTAssertEqual(timer.cascadedClockTicks, 7)
                XCTAssertFalse(timer.timerZeroInterruptPending)
                XCTAssertFalse(timer.timerOneInterruptPending)
            }
            _ = timer.writeRegister(offset: 0x3b, byteCount: 1, value: 20)
            _ = timer.writeRegister(offset: 0x3b, byteCount: 1, value: 0)
            timer.advanceEmulatedTime(toInstructionCount: 100 * 110)
            XCTAssertEqual(timer.cascadedClockTicks, 9)
            XCTAssertFalse(timer.timerZeroInterruptPending)
            XCTAssertFalse(timer.timerOneInterruptPending)
            timer.advanceEmulatedTime(toInstructionCount: 100 * 130)
            XCTAssertTrue(timer.timerZeroInterruptPending)
            XCTAssertTrue(timer.timerOneInterruptPending)
            _ = timer.writeRegister(offset: 0x23, byteCount: 1, value: 3)
            timer.advanceEmulatedTime(toInstructionCount: 100 * 230)
            XCTAssertTrue(timer.timerZeroInterruptPending)
            XCTAssertTrue(timer.timerOneInterruptPending)
        }
    }

    func testSerialControllerTransmitsAndReceives() {
        let controller = SerialCommunicationsController()
        var transmitted: [UInt8] = []
        controller.channelB.transmittedByteHandler = { transmitted.append($0) }
        _ = controller.writeRegister(offset: 0x7, byteCount: 1, value: 0x41)
        XCTAssertEqual(transmitted, [0x41])
        XCTAssertEqual(controller.readRegister(offset: 0x3, byteCount: 1)! & 0x05, 0x04, "Tx empty, no Rx data")
        controller.channelB.enqueueHostInput([0x62])
        controller.advanceEmulatedTime(toInstructionCount: 0)
        XCTAssertEqual(controller.readRegister(offset: 0x3, byteCount: 1)! & 0x01, 0x01)
        XCTAssertEqual(controller.readRegister(offset: 0x7, byteCount: 1), 0x62)
    }

    func testSerialReceiveInterruptReportedInChannelARR3() {
        let controller = SerialCommunicationsController()
        var lineAsserted = false
        controller.interruptLineSetter = { lineAsserted = $0 }
        _ = controller.writeRegister(offset: 0xb, byteCount: 1, value: 9)
        _ = controller.writeRegister(offset: 0xb, byteCount: 1, value: 0x08)   // WR9: MIE
        _ = controller.writeRegister(offset: 0x3, byteCount: 1, value: 1)
        _ = controller.writeRegister(offset: 0x3, byteCount: 1, value: 0x10)   // WR1 B: Rx int on all chars
        controller.channelB.enqueueHostInput([0x0d])
        controller.advanceEmulatedTime(toInstructionCount: 0)
        XCTAssertTrue(lineAsserted)
        _ = controller.writeRegister(offset: 0xb, byteCount: 1, value: 3)
        XCTAssertEqual(controller.readRegister(offset: 0xb, byteCount: 1), 0x04, "RR3: channel B Rx pending")
        _ = controller.readRegister(offset: 0x7, byteCount: 1)
        XCTAssertFalse(lineAsserted)
    }

    func testUnclaimedLoadRaisesBusErrorAndStoreIsPosted() {
        let space = PhysicalAddressSpace(mainMemorySizeInBytes: 4 * 1024 * 1024)
        XCTAssertThrowsError(try space.readWord(0x1f40_0000))
        XCTAssertNoThrow(try space.writeWord(0x1f40_0000, 1))
    }

    func testFirmwareReportsEnvironmentAndMemory() {
        let machine = try! IndigoMachine(configuration: IndigoMachine.Configuration())
        machine.firmware.installFirmwareStructures(loadedProgramPhysicalRange: nil)
        let signature = try! machine.physicalAddressSpace.readWord(0x1000)
        XCTAssertEqual(signature, 0x5343_5241)
        let vectorPointer = try! machine.physicalAddressSpace.readWord(0x1020)
        let getEnvironmentStub = try! machine.physicalAddressSpace.readWord((vectorPointer & 0x1fff_ffff) + 30 * 4)
        XCTAssertEqual(try! machine.physicalAddressSpace.readWord(getEnvironmentStub & 0x1fff_ffff), 0x7c00_001e)
        // Call GetEnvironmentVariable("cpufreq") through the service handler.
        _ = machine.firmware.writeStringToGuest(0x7800, "cpufreq")
        machine.processor.writeGeneralRegister(4, 0xffff_ffff_8000_7800)
        XCTAssertTrue(machine.firmware.handleServiceCall(machine.processor, serviceNumber: 30))
        let resultAddress = UInt32(truncatingIfNeeded: machine.processor.readGeneralRegister(2)) & 0x1fff_ffff
        let resultBytes = machine.physicalAddressSpace.copyFromPhysicalMemory(physicalAddress: resultAddress, byteCount: 4)
        XCTAssertEqual(resultBytes, Array("100\0".utf8))
        // The memory descriptors cover all of main memory.
        let totalPages = machine.firmware.memoryDescriptors.reduce(0) { $0 + $1.pageCount }
        XCTAssertEqual(totalPages, 64 * 256)
    }
}
