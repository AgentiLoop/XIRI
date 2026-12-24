import XCTest
@testable import XIRI

final class SavedMachineTests: XCTestCase {
    var folder = ""

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "xiri-saved-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        folder = SavedMachine.absolute(folder)
        // Counts in memory and in a register, uncached, for ever.
        var code: [UInt32] = [0x3c08_a800, 0x2529_0001, 0xad09_2000, 0x0000_0000, 0x1000_fffc, 0x0000_0000]
        code += [UInt32](repeating: 0, count: 58)
        let prom = code.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (24 - 8 * $0)) } }
        FileManager.default.createFile(atPath: folder + "/prom", contents: Data(prom))
        FileManager.default.createFile(atPath: folder + "/disk", contents: Data(repeating: 1, count: 4096))
        FileManager.default.createFile(atPath: folder + "/disc", contents: Data(repeating: 7, count: 8192))
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: folder) }

    enum Board { case none, entry, xs24, xs24z }

    func makeMachine(_ board: Board = .none, metal: Bool = false) throws -> IndigoMachine {
        var configuration = IndigoMachine.Configuration()
        configuration.mainMemorySizeInMegabytes = 16
        configuration.bootPROMImagePath = folder + "/prom"
        configuration.nonvolatileMemoryImagePath = folder + "/nvram"
        configuration.hasEntryGraphics = board != .none
        configuration.usesExperimentalXS24 = board == .xs24 || board == .xs24z
        configuration.hasDepthPlanes = board == .xs24z
        configuration.usesMetalRenderer = metal
        configuration.scsiDevices = [(1, folder + "/disk", .hardDisk), (4, folder + "/disc", .compactDiscReader)]
        let machine = try IndigoMachine(configuration: configuration)
        try machine.powerOn()
        return machine
    }

    func state(of machine: IndigoMachine) -> [String: Data] {
        let state = MachineState()
        machine.transferState(state)
        XCTAssertNil(state.problem)
        return state.entries
    }

    // MARK: Nothing is forgotten

    /// Every stored property of a device is saved, or listed here as one that
    /// belongs to the host or is worked out again.
    func testEveryStoredPropertyIsSaved() throws {
        let machine = try makeMachine(.xs24z), entry = try makeMachine(.entry)
        machine.audioSystem.loopsDigitalOutputBack = true
        let keys = Set(state(of: machine).keys).union(state(of: entry).keys)
        let graphics = machine.expressGraphics!
        let devices: [(Any, String, Set<String>)] = [
            (machine.processor, "processor", ["physicalAddressSpace", "floatingPointImplementationRevision", "firmwareServiceCallHandler",
                "translationCacheVirtualPageTags", "translationCachePhysicalPageBases", "translationCacheWritableFlags", "hostPages", "idleLoop", "idleInstructionCount", "executesExactly", "floatingPointHostDoubles", "floatingPointHostSingles", "floatingPointHostInteger",
                "translationEntries", "recordsInstructionHistory", "instructionHistory", "instructionHistoryNext", "exceptionObserver"]),
            (machine.processor.translationEntries[0], "processor.translationEntries0", []),
            (machine.physicalAddressSpace, "memory", ["mainMemorySizeInBytes", "bootPROMBytes", "bootPROMSizeInBytes", "deviceWindows",
                "busFaultObserver", "memoryLayoutChangedHandler", "logsUnclaimedAccesses"]),
            (machine.memoryController, "memoryController", ["mainMemorySizeInBytes", "physicalWordReader", "physicalWordWriter",
                "graphicsDMAWordWriter", "physicalByteReader", "physicalByteWriter", "physicalMemoryWriter", "graphicsDMAInterruptLineSetter",
                "memoryBankConfigurationHandler", "tracesRegisterAccess"]),
            (machine.interruptController, "interruptController", ["counters", "processorInterruptLineSetter", "currentTimeProvider"]),
            (machine.interruptController.counters[0], "interruptController.counters0", []),
            (machine.peripheralController, "peripheralController", ["serialEEPROM", "scsiController", "ethernetController", "audioSystem", "parallelPort"]),
            (machine.parallelPort, "parallelPort", ["printer", "mainMemoryReader", "interruptLineSetter"]),
            (machine.parallelPort.printer!, "printer", ["documentHandler"]),
            (machine.peripheralController.serialEEPROM, "serialEEPROM", ["contentsChangedHandler"]),
            (machine.serialPortsController, "serialPorts", ["channelA", "channelB", "interruptLineSetter"]),
            (machine.serialPortsController.channelA, "serialPorts.channelA", ["channelName", "hostInputLock", "receiveCharacterInterval",
                "carrierDetectProvider", "transmittedByteHandler"]),
            (machine.realTimeClock, "realTimeClock", ["hostClock"]),
            (machine.keyboard, "keyboard", ["serialChannel"]),
            // Made again by powerOn, but for the variables.
            (machine.firmware, "firmware", ["physicalAddressSpace", "components", "memoryDescriptors", "systemIdentifierAddress", "timeFieldsAddress",
                "consoleOutputHandler", "consoleInputProvider", "consoleInputAvailable", "machineStopRequestHandler", "traceServiceCalls"]),
            (machine.ethernetController, "ethernet", ["link", "interruptLineSetter", "mainMemoryReader", "mainMemoryWriter"]),
            (machine.audioSystem, "audio", ["interruptLineSetter", "mainMemoryReader", "mainMemoryWriter", "outputFrameHandler", "inputFrameProvider",
                "digitalOutputFrameHandler", "digitalInput", "loopsDigitalOutputBack", "followsHostClock", "hostClockStart", "hostClocksRun",
                "hasReportedFault", "frameWords", "$__lazy_storage_$_processor"]),
            (machine.audioSystem.processor, "audio.processor", ["board"]),
            (machine.scsiController, "scsi", ["targets", "physicalAddressSpace", "interruptLineSetter", "tracesCommands"]),
            (machine.scsiController.targets[4]!, "scsi4", ["deviceKind", "imageFileHandle", "imageSizeInBytes", "isReadOnly", "lock",
                "guestEjectedDiscHandler", "audioSectorHandler", "playbackClock", "hasImageToItself"]),
            (entry.entryGraphics, "entryGraphics", ["generation", "frameBufferLock", "verticalRetraceHandler", "tracesRegisterAccess"]),
            (graphics, "expressGraphics", ["verticalStatusLevelHandler", "verticalRetraceHandler", "registerAccessHandler", "displayStateLock",
                "displayGeneration", "colorMappingControllers", "videoTimingController", "commandEngine", "frameBuffer", "kernelRequestInterpreter",
                "windowSystemCommandInterpreter", "geometryCommandInterpreter"]),
            (graphics.frameBuffer, "expressGraphics.frameBuffer", ["renderer", "hasDepthPlanes", "softwarePixelWords", "softwareDepthWords"]),
            (graphics.videoTimingController, "expressGraphics.videoTimingController", []),
            (graphics.colorMappingControllers[0], "expressGraphics.colorMappingControllers0", []),
            (graphics.commandEngine, "expressGraphics.commandEngine", ["geometryEngines"]),
            (graphics.commandEngine.geometryEngines, "expressGraphics.commandEngine.geometryEngines", ["installedEngineCount"]),
            (graphics.kernelRequestInterpreter, "expressGraphics.kernelRequestInterpreter", []),
            (graphics.windowSystemCommandInterpreter, "expressGraphics.windowSystemCommandInterpreter", []),
            (graphics.geometryCommandInterpreter, "expressGraphics.geometryCommandInterpreter", ["hasDepthPlanes"]),
        ]
        for (device, group, exceptions) in devices {
            let names = Set(Mirror(reflecting: device).children.compactMap(\.label))
            XCTAssertFalse(names.isEmpty && !exceptions.isEmpty, group)
            let forgotten = names.filter { !keys.contains(group + "." + $0) && !exceptions.contains($0) }
            XCTAssertEqual(forgotten.sorted(), [], "not saved in \(group)")
            XCTAssertEqual(exceptions.subtracting(names).sorted(), [], "no longer in \(group)")
        }
    }

    // MARK: Going on

    func testRestoredMachineGoesOnExactlyAsTheFirst() throws {
        for board in [Board.none, .entry, .xs24, .xs24z] {
            let first = try makeMachine(board)
            first.run(instructionCount: 3_210_000)
            first.consoleSerialChannel.enqueueHostInput(Array("abc".utf8))
            first.peripheralController.serialEEPROM.storedWords[3] = 0x1234
            let saved = folder + "/a.xiristate"
            try SavedMachine.save(first, host: .init(), to: saved)
            let kept = state(of: first)
            first.run(instructionCount: 2_000_000)

            let second = try IndigoMachine(configuration: try SavedMachine(folder: saved).makeConfiguration())
            try second.powerOn()
            // The first still has the disk, so the second gets one of its own.
            XCTAssertEqual(try SavedMachine(folder: saved).restore(into: second).count, 1)
            let loaded = state(of: second)
            XCTAssertEqual(Set(kept.keys), Set(loaded.keys))
            XCTAssertEqual(kept.keys.filter { kept[$0] != loaded[$0] && !isListOfPairs($0) }, [])
            second.run(instructionCount: 2_000_000)
            let one = state(of: first), two = state(of: second)
            XCTAssertEqual(one.keys.filter { one[$0] != two[$0] && !isListOfPairs($0) }, [])
            XCTAssertEqual(FileManager.default.contents(atPath: folder + "/nvram")![6...7], Data([0x12, 0x34]))
        }
    }

    /// Dictionaries are written in any order.
    private func isListOfPairs(_ key: String) -> Bool {
        ["registerValues", "secondaryCacheStoredTags", "Counts", "context"].contains { key.hasSuffix($0) }
    }

    func testSavingChangesNothing() throws {
        let machine = try makeMachine(.xs24)
        machine.run(instructionCount: 100_000)
        let before = state(of: machine), after = state(of: machine)
        XCTAssertEqual(before.keys.filter { before[$0] != after[$0] && !isListOfPairs($0) }, [])
    }

    func testPictureMovesBetweenMetalAndTheProcessor() throws {
        let first = try makeMachine(.xs24z, metal: true)
        try XCTSkipUnless(first.expressGraphics!.drawsWithMetal)
        first.expressGraphics!.frameBuffer.renderer!.draw(.box, left: 10, bottom: 20, right: 300, top: 400, source: 0x123456, writeMask: 0xff_ffff, rasterOperation: 3)
        try SavedMachine.save(first, host: .init(), to: folder + "/m")
        let second = try makeMachine(.xs24z)
        let generation = second.expressGraphics!.frameBufferGeneration
        _ = try SavedMachine(folder: folder + "/m").restore(into: second)
        XCTAssertEqual(second.expressGraphics!.frameBuffer.pixelWord(x: 299, y: 399), 0x123456)
        XCTAssertEqual(second.expressGraphics!.frameBuffer.pixelWords, first.expressGraphics!.frameBuffer.pixelWords)
        XCTAssertNotEqual(second.expressGraphics!.frameBufferGeneration, generation, "the window has to be drawn again")
    }

    // MARK: Disks

    func write(_ machine: IndigoMachine, _ byte: UInt8) {
        let outcome = machine.scsiController.targets[1]!.executeCommand([0x2a, 0, 0, 0, 0, 0, 0, 0, 1, 0], dataFromInitiator: [UInt8](repeating: byte, count: 512))
        XCTAssertEqual(outcome.statusByte, 0)
    }
    func read(_ machine: IndigoMachine) -> UInt8? {
        machine.scsiController.targets[1]!.executeCommand([0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0], dataFromInitiator: []).dataForInitiator.first
    }
    var keptDisks: [String] { try! FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasPrefix("disk.before-") } }

    func testUnchangedDiskStaysAndAChangedOneIsKept() throws {
        let machine = try makeMachine()
        write(machine, 0x22)
        try SavedMachine.save(machine, host: .init(), to: folder + "/s")
        XCTAssertEqual(try SavedMachine(folder: folder + "/s").restore(into: machine), [])
        XCTAssertEqual(keptDisks, [])
        write(machine, 0x33)
        let notes = try SavedMachine(folder: folder + "/s").restore(into: machine)
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(read(machine), 0x22)
        XCTAssertEqual(keptDisks.count, 1)
        XCTAssertEqual(FileManager.default.contents(atPath: folder + "/" + keptDisks[0])?.first, 0x33)
        // The saved machine is still whole after its disk was written again.
        write(machine, 0x44)
        _ = try SavedMachine(folder: folder + "/s").restore(into: machine)
        XCTAssertEqual(read(machine), 0x22)
        XCTAssertEqual(keptDisks.count, 2)
    }

    func testDiskThatAnotherMachineUsesIsNotShared() throws {
        let running = try makeMachine()
        write(running, 0x22)
        try SavedMachine.save(running, host: .init(), to: folder + "/s")
        let second = try makeMachine()
        _ = try SavedMachine(folder: folder + "/s").restore(into: second)
        write(second, 0x55)
        XCTAssertEqual(read(running), 0x22)
        XCTAssertEqual(read(second), 0x55)
    }

    func testMissingDiskComesBack() throws {
        let machine = try makeMachine()
        write(machine, 0x22)
        try SavedMachine.save(machine, host: .init(), to: folder + "/s")
        try FileManager.default.removeItem(atPath: folder + "/disk")
        let second = try IndigoMachine(configuration: try SavedMachine(folder: folder + "/s").makeConfiguration())
        try second.powerOn()
        _ = try SavedMachine(folder: folder + "/s").restore(into: second)
        XCTAssertEqual(read(second), 0x22)
    }

    func testDiscInTheDriveIsPartOfTheState() throws {
        let machine = try makeMachine(), drive = machine.compactDiscReader!
        try SavedMachine.save(machine, host: .init(), to: folder + "/s")
        try drive.ejectDisc()
        _ = try SavedMachine(folder: folder + "/s").restore(into: machine)
        XCTAssertEqual(drive.imagePath, folder + "/disc")
        try drive.ejectDisc()
        try FileManager.default.removeItem(atPath: folder + "/disc")
        XCTAssertEqual(try SavedMachine(folder: folder + "/s").restore(into: machine).count, 1)
        XCTAssertNil(drive.imagePath)
    }

    // MARK: Trouble

    func testDamagedOrForeignStatesChangeNothing() throws {
        let machine = try makeMachine()
        machine.run(instructionCount: 5000)
        try SavedMachine.save(machine, host: .init(), to: folder + "/s")
        XCTAssertThrowsError(try SavedMachine(folder: folder))
        XCTAssertThrowsError(try SavedMachine.save(machine, host: .init(), to: folder), "a folder of something else is left alone")
        let other = try makeMachine(.entry), before = state(of: other)
        XCTAssertThrowsError(try SavedMachine(folder: folder + "/s").restore(into: other))
        XCTAssertEqual(before["processor.programCounter"], state(of: other)["processor.programCounter"])

        var file = FileManager.default.contents(atPath: folder + "/s.xiristate/state") ?? FileManager.default.contents(atPath: folder + "/s/state")!
        file[file.count / 2] ^= 1
        FileManager.default.createFile(atPath: folder + "/s/state", contents: file)
        XCTAssertThrowsError(try SavedMachine(folder: folder + "/s")) { XCTAssertTrue("\($0)".contains("damaged")) }
    }

    func testStateOfAnotherVersionIsUndone() throws {
        let machine = try makeMachine()
        machine.run(instructionCount: 5000)
        var entries = state(of: machine)
        entries["scsi.busPhase"] = nil
        let loading = MachineState(loading: entries)
        machine.transferState(loading)
        XCTAssertEqual(loading.problem, "scsi.busPhase is missing")
    }

    // MARK: Network

    func testNetworkEndsConnectionsAndKeepsFrames() throws {
        let network = UserModeNetwork()!
        defer { network.stop() }
        let guest: [UInt8] = [8, 0, 0x69, 1, 2, 3]
        network.sendFrame([UInt8](repeating: 0xff, count: 6) + guest + [8, 6, 0, 1, 8, 0, 6, 4, 0, 1] + guest + [10, 0, 2, 15] + [0, 0, 0, 0, 0, 0, 10, 0, 2, 2])
        let state = MachineState()
        // The answer is waiting by then, or the question is.
        usleep(200_000)
        network.transferState(state)
        let other = UserModeNetwork()!
        defer { other.stop() }
        let loading = MachineState(loading: state.entries)
        other.transferState(loading)
        XCTAssertNil(loading.problem)
        let answer = try XCTUnwrap(other.receiveFrame())
        XCTAssertEqual(Array(answer[0..<6]), guest)
        XCTAssertEqual(Array(answer[12..<14]), [8, 6])
    }
}
