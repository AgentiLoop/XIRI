// IndigoMachine.swift
// The SGI IRIS Indigo (IP20) system board: an R4000 processor, MC memory
// controller, HPC1.5 with two Z85C30 SCCs, the INT2 interrupt controller and
// 8254 timer, and the DP8573A clock. Boots either a real boot PROM image or,
// with the built-in ARCS firmware, a kernel loaded directly into memory.

import Foundation

public final class IndigoMachine {
    public struct Configuration {
        public var mainMemorySizeInMegabytes: UInt32 = 64
        public var bootPROMImagePath: String?
        /// 256-byte NVRAM (93CS56 serial EEPROM) image; loaded at start, rewritten when the guest changes it.
        public var nonvolatileMemoryImagePath: String?
        public var kernelImagePath: String?
        public var kernelArguments: [String] = []
        public var environmentVariables: [(name: String, value: String)] = [
            ("cpufreq", "100"),
            ("ConsoleIn", "serial(0)"),
            ("ConsoleOut", "serial(0)"),
            ("SystemPartition", "scsi(0)disk(1)rdisk(0)partition(8)"),
            ("OSLoadPartition", "scsi(0)disk(1)rdisk(0)partition(0)"),
            ("OSLoadOptions", "auto"),
            ("dbaud", "9600"),
            ("console", "d"),
        ]
        /// SCSI targets on the built-in bus: (SCSI ID, image path, kind). SGI's
        /// convention puts the system disk at ID 1 and the CD-ROM at ID 4. A
        /// CD-ROM or tape drive without an image is empty.
        public var scsiDevices: [(identifier: Int, imagePath: String?, kind: SCSIStorageDevice.DeviceKind)] = []
        public var tracesSCSI = false
        /// Fit the Entry (LG1) graphics board. With ConsoleOut=video() the guest uses it as console.
        public var hasEntryGraphics = true
        /// Replace LG1 with the incomplete GR2 model for PROM bring-up only.
        public var usesExperimentalXS24 = false
        /// Fit the GR2 board's Z option: depth and stencil planes.
        public var hasDepthPlanes = false
        /// Draw the GR2 board's pixels on the GPU where Metal allows it.
        public var usesMetalRenderer = true
        public var tracesUnclaimedBusAccesses = false
        public var tracesFirmwareCalls = false
        public init() {}
    }

    // Physical addresses of the Indigo's on-board devices (NetBSD GENERIC32_IP2x, hpc.c, int2reg.h).
    public static let memoryControllerAddress: UInt32 = 0x1fa0_0000
    public static let peripheralControllerAddress: UInt32 = 0x1fb8_0000
    public static let interruptControllerAddress: UInt32 = 0x1fb8_01c0
    public static let keyboardMouseSerialAddress: UInt32 = 0x1fb8_0d00
    public static let serialPortsAddress: UInt32 = 0x1fb8_0d10
    public static let realTimeClockAddress: UInt32 = 0x1fb8_0e00
    /// INT2 local 0 bit used by both serial controllers (hpc.c device table).
    public static let serialInterruptLocalZeroBit = 5
    /// INT2 local 0 bit of the WD33C93A SCSI controller (hpc.c device table).
    public static let scsiInterruptLocalZeroBit = 2
    /// LIO_CENTR in IRIX's sys/IP20.h.
    public static let parallelPortInterruptLocalZeroBit = 1
    /// INT2 local 0 bit of the Ethernet channel (IRIX 5.3 if_ec2.o: setlclvector 3).
    public static let ethernetInterruptLocalZeroBit = 3
    /// INT2 local 0 bit of the MC's graphics DMA engine (IRIX LIO_GDMA).
    public static let graphicsDMAInterruptLocalZeroBit = 4
    /// INT2 local 1 bit of the audio processor (IRIX 5.3 hdsp.o: setlclvector 12).
    public static let audioInterruptLocalOneBit = 4

    public let configuration: Configuration
    public let physicalAddressSpace: PhysicalAddressSpace
    public let processor: MIPSProcessor
    public let memoryController: MemoryController
    public let scsiController: WesternDigitalSCSIController
    public let peripheralController: HighPerformancePeripheralController
    public let interruptController = InterruptControllerAndIntervalTimer()
    public let keyboardMouseSerialController = SerialCommunicationsController()
    public let serialPortsController = SerialCommunicationsController()
    public let realTimeClock = RealTimeClock()
    public let entryGraphics = LightEntryGraphics()
    public private(set) var expressGraphics: ExpressGraphics?
    /// The board whose screen the host shows: GR2 when fitted, else LG1.
    public var screenImageSource: IndigoScreenImageSource { expressGraphics ?? entryGraphics }
    public var ethernetController: SeeqEthernetController { peripheralController.ethernetController }
    /// The CD-ROM drive with the lowest SCSI ID, whose disc the host can change.
    public var compactDiscReader: SCSIStorageDevice? {
        scsiController.targets.sorted { $0.key < $1.key }.lazy.compactMap { $0.value as? SCSIStorageDevice }.first { $0.deviceKind == .compactDiscReader }
    }
    public var tapeDrive: SCSITapeDrive? { scsiController.targets.sorted { $0.key < $1.key }.lazy.compactMap { $0.value as? SCSITapeDrive }.first }
    public var audioSystem: IndigoAudioSystem { peripheralController.audioSystem }
    public var parallelPort: IndigoParallelPort { peripheralController.parallelPort }
    public let keyboard: SiliconGraphicsKeyboard
    public let firmware: AdvancedRISCComputingFirmware
    var timedDevices: [TimedDevice] = []

    public private(set) var stopReason: String?

    /// Serial port 1 of the Indigo (the console port): SCC at 0x1fb80d10, channel B.
    public var consoleSerialChannel: SerialChannel { serialPortsController.channelB }
    /// Serial port 2: channel A of the same SCC.
    public var secondSerialChannel: SerialChannel { serialPortsController.channelA }

    public init(configuration: Configuration) throws {
        self.configuration = configuration
        let memoryBytes = configuration.mainMemorySizeInMegabytes * 1024 * 1024
        physicalAddressSpace = PhysicalAddressSpace(mainMemorySizeInBytes: memoryBytes)
        physicalAddressSpace.logsUnclaimedAccesses = configuration.tracesUnclaimedBusAccesses
        processor = MIPSProcessor(physicalAddressSpace: physicalAddressSpace)
        memoryController = MemoryController(mainMemorySizeInBytes: memoryBytes)
        scsiController = WesternDigitalSCSIController(physicalAddressSpace: physicalAddressSpace)
        scsiController.tracesCommands = configuration.tracesSCSI
        for device in configuration.scsiDevices {
            scsiController.targets[device.identifier] = device.kind == .tapeDrive ? try SCSITapeDrive(tapePath: device.imagePath)
                : try SCSIStorageDevice(imagePath: device.imagePath, deviceKind: device.kind)
        }
        peripheralController = HighPerformancePeripheralController(scsiController: scsiController)
        firmware = AdvancedRISCComputingFirmware(physicalAddressSpace: physicalAddressSpace, environmentVariables: configuration.environmentVariables)
        firmware.traceServiceCalls = configuration.tracesFirmwareCalls

        physicalAddressSpace.attachDevice(memoryController, physicalStart: IndigoMachine.memoryControllerAddress, length: 0x2_0000, name: "MC")
        physicalAddressSpace.attachDevice(peripheralController, physicalStart: IndigoMachine.peripheralControllerAddress, length: 0x8_0000, name: "HPC1.5")
        physicalAddressSpace.attachDevice(interruptController, physicalStart: IndigoMachine.interruptControllerAddress, length: 0x40, name: "INT2")
        physicalAddressSpace.attachDevice(keyboardMouseSerialController, physicalStart: IndigoMachine.keyboardMouseSerialAddress, length: 0x10, name: "SCC0")
        physicalAddressSpace.attachDevice(serialPortsController, physicalStart: IndigoMachine.serialPortsAddress, length: 0x10, name: "SCC1")
        physicalAddressSpace.attachDevice(realTimeClock, physicalStart: IndigoMachine.realTimeClockAddress, length: 0x200, name: "DP8573A")
        if let nvramPath = configuration.nonvolatileMemoryImagePath {
            let eeprom = peripheralController.serialEEPROM
            if let bytes = FileManager.default.contents(atPath: nvramPath) { eeprom.loadContents(bigEndianBytes: [UInt8](bytes)) }
            eeprom.contentsChangedHandler = { [eeprom] _ in
                FileManager.default.createFile(atPath: nvramPath, contents: Data(eeprom.contentsAsBigEndianBytes))
            }
        }
        keyboard = SiliconGraphicsKeyboard(serialChannel: keyboardMouseSerialController.channelA)
        keyboardMouseSerialController.channelA.transmittedByteHandler = { [keyboard] byte in keyboard.receiveControlByte(byte) }
        if configuration.usesExperimentalXS24 {
            let graphics = ExpressGraphics(usesMetalRenderer: configuration.usesMetalRenderer,
                                           hasDepthPlanes: configuration.hasDepthPlanes)
            expressGraphics = graphics
            physicalAddressSpace.attachDevice(graphics, physicalStart: ExpressGraphics.physicalAddress,
                                              length: ExpressGraphics.graphicsSlotLength, name: "GR2 experimental")
            interruptController.setGraphicsVerticalStatusLevel(isHigh: true)
            graphics.verticalStatusLevelHandler = { [interruptController] isHigh in
                interruptController.setGraphicsVerticalStatusLevel(isHigh: isHigh)
            }
            graphics.verticalRetraceHandler = { [interruptController] in interruptController.signalVerticalRetrace() }
        }
        if configuration.hasEntryGraphics && !configuration.usesExperimentalXS24 {
            physicalAddressSpace.attachDevice(entryGraphics, physicalStart: LightEntryGraphics.graphicsSlotAddress,
                                              length: LightEntryGraphics.graphicsSlotLength, name: "LG1")
            entryGraphics.verticalRetraceHandler = { [interruptController] in interruptController.signalVerticalRetrace() }
        }
        if !configuration.hasEntryGraphics && !configuration.usesExperimentalXS24 {
            physicalAddressSpace.attachDevice(EmptyGraphicsSlot(), physicalStart: LightEntryGraphics.graphicsSlotAddress,
                                              length: LightEntryGraphics.graphicsSlotLength, name: "empty graphics slot")
        }
        memoryController.memoryBankConfigurationHandler = { [physicalAddressSpace] descriptors in
            physicalAddressSpace.configureMemoryBanks(descriptors: descriptors)
        }
        physicalAddressSpace.configureMemoryBanks(descriptors: memoryController.memoryBankDescriptors)
        physicalAddressSpace.busFaultObserver = { [memoryController] fault in memoryController.recordBusFault(fault) }
        memoryController.physicalWordReader = { [physicalAddressSpace] address in try? physicalAddressSpace.readWord(address) }
        memoryController.physicalWordWriter = { [physicalAddressSpace] address, value in (try? physicalAddressSpace.writeWord(address, value)) != nil }
        memoryController.graphicsDMAWordWriter = { [entryGraphics, physicalAddressSpace] address, value, lanes in
            if configuration.hasEntryGraphics && !configuration.usesExperimentalXS24 && address == 0x1f3f_0870 {
                return entryGraphics.writeDMAWord(value, byteLaneMask: lanes)
            }
            return (try? physicalAddressSpace.writeWord(address, value)) != nil
        }
        memoryController.physicalByteReader = { [physicalAddressSpace] address in try? physicalAddressSpace.readByte(address) }
        memoryController.physicalByteWriter = { [physicalAddressSpace] address, value in (try? physicalAddressSpace.writeByte(address, value)) != nil }
        memoryController.physicalMemoryWriter = { [physicalAddressSpace] bytes, address in
            physicalAddressSpace.copyIntoPhysicalMemory(bytes, physicalAddress: address)
        }
        memoryController.graphicsDMAInterruptLineSetter = { [interruptController] asserted in
            interruptController.setLocalInterruptSource(group: 0, bit: IndigoMachine.graphicsDMAInterruptLocalZeroBit, asserted: asserted)
        }

        let audioSystem = peripheralController.audioSystem
        audioSystem.mainMemoryReader = { [physicalAddressSpace] address in try? physicalAddressSpace.readWord(address & ~3) }
        audioSystem.mainMemoryWriter = { [physicalAddressSpace] address, value in try? physicalAddressSpace.writeWord(address & ~3, value) }
        audioSystem.interruptLineSetter = { [interruptController] asserted in
            interruptController.setLocalInterruptSource(group: 1, bit: IndigoMachine.audioInterruptLocalOneBit, asserted: asserted)
        }

        let ethernetController = peripheralController.ethernetController
        ethernetController.mainMemoryReader = { [physicalAddressSpace] address, byteCount in
            physicalAddressSpace.copyFromPhysicalMemory(physicalAddress: address, byteCount: byteCount)
        }
        ethernetController.mainMemoryWriter = { [physicalAddressSpace] bytes, address in
            physicalAddressSpace.copyIntoPhysicalMemory(bytes, physicalAddress: address)
        }
        ethernetController.interruptLineSetter = { [interruptController] asserted in
            interruptController.setLocalInterruptSource(group: 0, bit: IndigoMachine.ethernetInterruptLocalZeroBit, asserted: asserted)
        }

        let parallelPort = peripheralController.parallelPort
        parallelPort.mainMemoryReader = { [physicalAddressSpace] address, byteCount in
            physicalAddressSpace.copyFromPhysicalMemory(physicalAddress: address, byteCount: byteCount)
        }
        parallelPort.interruptLineSetter = { [interruptController] asserted in
            interruptController.setLocalInterruptSource(group: 0, bit: IndigoMachine.parallelPortInterruptLocalZeroBit, asserted: asserted)
        }

        timedDevices = [parallelPort, audioSystem, ethernetController, memoryController, interruptController, keyboardMouseSerialController, serialPortsController, scsiController]
        for case let drive as SCSIStorageDevice in scsiController.targets.values where drive.deviceKind == .compactDiscReader {
            // Music keeps its pitch as the audio system's does.
            drive.playbackClock = { [audioSystem, processor] in
                audioSystem.followsHostClock ? ProcessInfo.processInfo.systemUptime
                    : Double(processor.executedInstructionCount) / Double(EmulatedTimeBase.processorClockHertz)
            }
            timedDevices.append(drive)
        }
        if configuration.hasEntryGraphics && !configuration.usesExperimentalXS24 { timedDevices.append(entryGraphics) }
        if let expressGraphics { timedDevices.append(expressGraphics) }
        scsiController.interruptLineSetter = { [interruptController] asserted in
            interruptController.setLocalInterruptSource(group: 0, bit: IndigoMachine.scsiInterruptLocalZeroBit, asserted: asserted)
        }

        interruptController.processorInterruptLineSetter = { [processor] lineIndex, asserted in
            processor.setHardwareInterruptLine(lineIndex, asserted: asserted)
        }
        interruptController.currentTimeProvider = { [processor] in processor.executedInstructionCount }
        let serialInterruptUpdater: (Bool) -> Void = { [unowned(unsafe) self] _ in
            let anySerialInterrupt = keyboardMouseSerialController.isInterruptAsserted || serialPortsController.isInterruptAsserted
            interruptController.setLocalInterruptSource(group: 0, bit: IndigoMachine.serialInterruptLocalZeroBit, asserted: anySerialInterrupt)
        }
        keyboardMouseSerialController.interruptLineSetter = serialInterruptUpdater
        serialPortsController.interruptLineSetter = serialInterruptUpdater
        // The mouse port's carrier detect input tells of the Ethernet cable:
        // low with a link. IRIX and the boot PROM look there.
        keyboardMouseSerialController.channelB.carrierDetectProvider = { [unowned self] in ethernetController.link == nil }
        // Ten bits a character at 9600 baud, IRIX's console rate.
        for channel in [serialPortsController.channelA, serialPortsController.channelB] {
            channel.receiveCharacterInterval = 1042 * EmulatedTimeBase.processorInstructionsPerMicrosecond
        }

        processor.firmwareServiceCallHandler = { [unowned self] processor, serviceNumber in
            firmware.handleServiceCall(processor, serviceNumber: serviceNumber)
        }
        firmware.machineStopRequestHandler = { [unowned self] reason in stopReason = reason }
        firmware.consoleOutputHandler = { [unowned self] byte in consoleSerialChannel.transmittedByteHandler?(byte) }
        firmware.consoleInputProvider = { [unowned self] in
            let channel = consoleSerialChannel
            channel.hostInputLock.lock(); defer { channel.hostInputLock.unlock() }
            return channel.hostInputQueue.isEmpty ? nil : channel.hostInputQueue.removeFirst()
        }
        firmware.consoleInputAvailable = { [unowned self] in
            let channel = consoleSerialChannel
            channel.hostInputLock.lock(); defer { channel.hostInputLock.unlock() }
            return !channel.hostInputQueue.isEmpty
        }
    }

    /// Prepares the machine to run: loads the PROM or the kernel with built-in firmware.
    public func powerOn() throws {
        processor.resetProcessor()
        if let promPath = configuration.bootPROMImagePath {
            let promBytes = try [UInt8](Data(contentsOf: URL(fileURLWithPath: promPath)))
            physicalAddressSpace.installBootPROMImage(IndigoMachine.bigEndianBootPROMImage(promBytes))
            processor.jump(to: 0xbfc0_0000)
            return
        }
        installBuiltInPROMTrap()
        var loadedRange: Range<UInt32>?
        var entryPoint: UInt32 = 0xbfc0_0000
        if let kernelPath = configuration.kernelImagePath {
            let kernelBytes = try [UInt8](Data(contentsOf: URL(fileURLWithPath: kernelPath)))
            let image = try ExecutableImageLoader.loadExecutable(kernelBytes, into: physicalAddressSpace)
            loadedRange = image.lowestPhysicalAddress..<image.highestPhysicalAddress
            entryPoint = image.entryPointAddress
        }
        firmware.installFirmwareStructures(loadedProgramPhysicalRange: loadedRange)
        let programArguments = [configuration.kernelImagePath.map { "scsi(0)disk(1)rdisk(0)partition(0)/" + URL(fileURLWithPath: $0).lastPathComponent } ?? "unix"]
            + configuration.kernelArguments
        let arguments = firmware.writeProgramArguments(programArguments)
        // As the PROM leaves it: kernel mode, interrupts off, CP0 usable, boot exception vectors.
        processor.cp0Status = 0x1040_0000
        processor.writeGeneralRegister(4, MIPSProcessor.signExtendWord(arguments.argumentCount))
        processor.writeGeneralRegister(5, MIPSProcessor.signExtendWord(arguments.argumentVector))
        processor.writeGeneralRegister(6, MIPSProcessor.signExtendWord(arguments.environmentVector))
        processor.writeGeneralRegister(7, 0)
        processor.writeGeneralRegister(29, MIPSProcessor.signExtendWord(AdvancedRISCComputingFirmware.firmwareStackTopAddress))
        processor.writeGeneralRegister(31, MIPSProcessor.signExtendWord(0xbfc0_0000))
        processor.jump(to: entryPoint)
    }

    /// The reset vector holds a `j` instruction (opcode 2). Dumps made with
    /// a little-endian reader store each 32-bit word byte-reversed; such
    /// images are recognised by finding the opcode in the last byte instead.
    public static func bigEndianBootPROMImage(_ promBytes: [UInt8]) -> [UInt8] {
        guard promBytes.count >= 4, promBytes[0] >> 2 != 0x02, promBytes[3] >> 2 == 0x02 else { return promBytes }
        var swappedBytes = promBytes
        for wordStart in stride(from: 0, to: promBytes.count - 3, by: 4) {
            swappedBytes[wordStart] = promBytes[wordStart + 3]
            swappedBytes[wordStart + 1] = promBytes[wordStart + 2]
            swappedBytes[wordStart + 2] = promBytes[wordStart + 1]
            swappedBytes[wordStart + 3] = promBytes[wordStart]
        }
        return swappedBytes
    }

    /// Without a PROM image the PROM window holds service calls that report
    /// any exception taken through the boot vectors (BEV = 1).
    func installBuiltInPROMTrap() {
        let trapWord = 0x7c00_0000 | AdvancedRISCComputingFirmware.unexpectedExceptionServiceNumber
        var promImage = [UInt8](repeating: 0, count: 0x1000)
        for wordOffset in stride(from: 0, to: promImage.count, by: 4) {
            promImage[wordOffset] = UInt8(trapWord >> 24)
            promImage[wordOffset + 1] = UInt8((trapWord >> 16) & 0xff)
            promImage[wordOffset + 2] = UInt8((trapWord >> 8) & 0xff)
            promImage[wordOffset + 3] = UInt8(trapWord & 0xff)
        }
        physicalAddressSpace.installBootPROMImage(promImage)
    }

    /// Runs up to `instructionCount` instructions in slices of 1000, keeping
    /// devices in step. Returns false once the machine has stopped.
    @discardableResult
    public func run(instructionCount: UInt64) -> Bool {
        let sliceLength = 1000
        var remaining = instructionCount
        while remaining > 0 && stopReason == nil {
            let thisSlice = Int(min(UInt64(sliceLength), remaining))
            processor.executeInstructions(thisSlice)
            remaining -= UInt64(thisSlice)
            let now = processor.executedInstructionCount
            for device in timedDevices { device.advanceEmulatedTime(toInstructionCount: now) }
        }
        return stopReason == nil
    }

    public func requestStop(reason: String) { stopReason = reason }
}
