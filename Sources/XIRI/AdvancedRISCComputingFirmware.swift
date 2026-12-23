// AdvancedRISCComputingFirmware.swift
// A built-in replacement for the Indigo's ARCS boot PROM services.
//
// The IP20 PROM implements the ARC (Advanced RISC Computing) firmware
// interface: a System Parameter Block at physical 0x1000 (kseg0 0x80001000)
// whose firmware vector lists the entry points of the PROM services (ARC
// Specification 1.2, chapter 4; field order as in NetBSD's arcbios.h for
// sgimips). Here every vector entry points at a three-word stub
//     <service-call opcode 0x1F | index>, jr ra, nop
// placed in low memory; the processor hands the reserved opcode to this
// class, which performs the service in Swift with the o32 calling
// convention (arguments a0-a3, result v0).

import Foundation

public final class AdvancedRISCComputingFirmware {
    public enum FirmwareService: Int, CaseIterable {
        case load = 0, invoke, execute, halt, powerDown, restart, reboot, enterInteractiveMode, returnFromMain
        case getPeer, getChild, getParent, getConfigurationData, addChild, deleteComponent, getComponent
        case saveConfiguration, getSystemIdentifier, getMemoryDescriptor, signal, getTime, getRelativeTime
        case getDirectoryEntry, open, close, read, getReadStatus, write, seek, mount
        case getEnvironmentVariable, setEnvironmentVariable, getFileInformation, setFileInformation
        case flushAllCaches, testUnicode, getDisplayStatus
    }

    /// Service-call numbers above the vector range, used by the PROM area.
    public static let unexpectedExceptionServiceNumber: UInt32 = 0xfe

    // Guest physical layout of the firmware area (inside main memory's low alias).
    static let systemParameterBlockAddress: UInt32 = 0x1000
    static let firmwareVectorAddress: UInt32 = 0x1100
    static let serviceStubsAddress: UInt32 = 0x1200
    static let componentAreaAddress: UInt32 = 0x2000
    static let dataAreaAddress: UInt32 = 0x4000
    static let stringReturnBufferAddress: UInt32 = 0x6000
    static let argumentAreaAddress: UInt32 = 0x7000
    public static let firmwareStackTopAddress: UInt32 = 0x8000_fff0
    public static let firmwareAreaEndAddress: UInt32 = 0x0001_0000

    static func kernelSegmentZeroAddress(_ physicalAddress: UInt32) -> UInt32 { physicalAddress | 0x8000_0000 }

    struct FirmwareComponent {
        var componentClass: UInt32
        var componentType: UInt32
        var flags: UInt32
        var key: UInt32
        var identifier: String
        var parentIndex: Int?
        var guestAddress: UInt32 = 0
    }

    struct MemoryDescriptor {
        var descriptorType: UInt32
        var basePage: UInt32
        var pageCount: UInt32
        var guestAddress: UInt32 = 0
    }

    let physicalAddressSpace: PhysicalAddressSpace
    public var environmentVariables: [(name: String, value: String)]
    var components: [FirmwareComponent] = []
    var memoryDescriptors: [MemoryDescriptor] = []
    var systemIdentifierAddress: UInt32 = 0
    var timeFieldsAddress: UInt32 = 0

    /// Console bytes written by the guest through the Write service.
    public var consoleOutputHandler: ((UInt8) -> Void)?
    /// Supplies console input for Read; returns nil when nothing is waiting.
    public var consoleInputProvider: (() -> UInt8?)?
    public var consoleInputAvailable: (() -> Bool)?
    /// Called by Halt, PowerDown, Restart, Reboot and EnterInteractiveMode.
    public var machineStopRequestHandler: ((String) -> Void)?
    public var traceServiceCalls = false

    public init(physicalAddressSpace: PhysicalAddressSpace, environmentVariables: [(name: String, value: String)]) {
        self.physicalAddressSpace = physicalAddressSpace
        self.environmentVariables = environmentVariables
    }

    // MARK: Building the in-memory firmware structures

    public func installFirmwareStructures(loadedProgramPhysicalRange: Range<UInt32>?) {
        writeSystemParameterBlockAndVector()
        buildComponentTree()
        buildMemoryDescriptors(loadedProgramPhysicalRange: loadedProgramPhysicalRange)
        writeDataArea()
    }

    func writeWordToGuest(_ physicalAddress: UInt32, _ value: UInt32) {
        try? physicalAddressSpace.writeWord(physicalAddress, value)
    }

    func writeHalfwordToGuest(_ physicalAddress: UInt32, _ value: UInt16) {
        try? physicalAddressSpace.writeHalfword(physicalAddress, value)
    }

    func writeStringToGuest(_ physicalAddress: UInt32, _ text: String) -> UInt32 {
        let bytes = Array(text.utf8) + [0]
        physicalAddressSpace.copyIntoPhysicalMemory(bytes, physicalAddress: physicalAddress)
        return physicalAddress + UInt32(bytes.count)
    }

    func writeSystemParameterBlockAndVector() {
        let block = AdvancedRISCComputingFirmware.systemParameterBlockAddress
        let serviceCount = UInt32(FirmwareService.allCases.count)
        writeWordToGuest(block + 0x00, 0x5343_5241)   // "ARCS"
        writeWordToGuest(block + 0x04, 0x38)          // length of the block
        writeHalfwordToGuest(block + 0x08, 1)         // version
        writeHalfwordToGuest(block + 0x0a, 10)        // revision
        writeWordToGuest(block + 0x0c, 0)             // restart block
        writeWordToGuest(block + 0x10, 0)             // debug block
        writeWordToGuest(block + 0x14, 0)             // general exception vector
        writeWordToGuest(block + 0x18, 0)             // TLB miss vector
        writeWordToGuest(block + 0x1c, serviceCount * 4)
        writeWordToGuest(block + 0x20, AdvancedRISCComputingFirmware.kernelSegmentZeroAddress(AdvancedRISCComputingFirmware.firmwareVectorAddress))
        writeWordToGuest(block + 0x24, 0)             // private vector length
        writeWordToGuest(block + 0x28, 0)             // private vector
        writeWordToGuest(block + 0x2c, 0)             // adapter count
        for serviceIndex in 0..<serviceCount {
            let stubAddress = AdvancedRISCComputingFirmware.serviceStubsAddress + serviceIndex * 12
            writeWordToGuest(AdvancedRISCComputingFirmware.firmwareVectorAddress + serviceIndex * 4,
                             AdvancedRISCComputingFirmware.kernelSegmentZeroAddress(stubAddress))
            writeWordToGuest(stubAddress, 0x7c00_0000 | serviceIndex)
            writeWordToGuest(stubAddress + 4, 0x03e0_0008) // jr ra
            writeWordToGuest(stubAddress + 8, 0)           // nop
        }
    }

    func buildComponentTree() {
        // Class/type numbers are the sgimips ARCS values (arcbios.h).
        let cacheKeyEightKilobytesSixteenByteLines: UInt32 = (4 << 24) | (4 << 16) | 1
        components = [
            FirmwareComponent(componentClass: 0, componentType: 0, flags: 0, key: 0, identifier: "SGI-IP20", parentIndex: nil),
            FirmwareComponent(componentClass: 1, componentType: 1, flags: 0, key: 0, identifier: "MIPS-R4000", parentIndex: 0),
            FirmwareComponent(componentClass: 1, componentType: 2, flags: 0, key: 0, identifier: "MIPS-R4000FPC", parentIndex: 1),
            FirmwareComponent(componentClass: 2, componentType: 3, flags: 0, key: cacheKeyEightKilobytesSixteenByteLines, identifier: "", parentIndex: 1),
            FirmwareComponent(componentClass: 2, componentType: 4, flags: 0, key: cacheKeyEightKilobytesSixteenByteLines, identifier: "", parentIndex: 1),
            FirmwareComponent(componentClass: 3, componentType: 8, flags: 0, key: 0, identifier: "", parentIndex: 0),
        ]
        var nextAddress = AdvancedRISCComputingFirmware.componentAreaAddress
        let componentStructureSize: UInt32 = 36
        for componentIndex in components.indices {
            components[componentIndex].guestAddress = nextAddress
            nextAddress += componentStructureSize
        }
        for component in components {
            let base = component.guestAddress
            writeWordToGuest(base + 0, component.componentClass)
            writeWordToGuest(base + 4, component.componentType)
            writeWordToGuest(base + 8, component.flags)
            writeHalfwordToGuest(base + 12, 1)
            writeHalfwordToGuest(base + 14, 0)
            writeWordToGuest(base + 16, component.key)
            writeWordToGuest(base + 20, 1)                 // affinity mask
            writeWordToGuest(base + 24, 0)                 // configuration data size
            writeWordToGuest(base + 28, UInt32(component.identifier.utf8.count))
            if component.identifier.isEmpty {
                writeWordToGuest(base + 32, 0)
            } else {
                writeWordToGuest(base + 32, AdvancedRISCComputingFirmware.kernelSegmentZeroAddress(nextAddress))
                nextAddress = writeStringToGuest(nextAddress, component.identifier)
                nextAddress = (nextAddress + 3) & ~3
            }
        }
    }

    func buildMemoryDescriptors(loadedProgramPhysicalRange: Range<UInt32>?) {
        let pageSize: UInt32 = 4096
        let memoryBase = PhysicalAddressSpace.mainMemoryPhysicalBase
        let memoryEnd = memoryBase + physicalAddressSpace.mainMemorySizeInBytes
        let firmwareEnd = memoryBase + AdvancedRISCComputingFirmware.firmwareAreaEndAddress
        memoryDescriptors = [
            MemoryDescriptor(descriptorType: 0, basePage: memoryBase / pageSize, pageCount: 1),
            MemoryDescriptor(descriptorType: 1, basePage: memoryBase / pageSize + 1, pageCount: 1),
            MemoryDescriptor(descriptorType: 7, basePage: memoryBase / pageSize + 2, pageCount: (firmwareEnd - memoryBase) / pageSize - 2),
        ]
        func appendFreeRange(_ start: UInt32, _ end: UInt32) {
            let firstPage = (start + pageSize - 1) / pageSize
            let lastPage = end / pageSize
            if lastPage > firstPage {
                memoryDescriptors.append(MemoryDescriptor(descriptorType: 3, basePage: firstPage, pageCount: lastPage - firstPage))
            }
        }
        if let programRange = loadedProgramPhysicalRange, programRange.lowerBound >= firmwareEnd, programRange.upperBound <= memoryEnd {
            appendFreeRange(firmwareEnd, programRange.lowerBound)
            let programFirstPage = programRange.lowerBound / pageSize
            let programLastPage = (programRange.upperBound + pageSize - 1) / pageSize
            memoryDescriptors.append(MemoryDescriptor(descriptorType: 5, basePage: programFirstPage, pageCount: programLastPage - programFirstPage))
            appendFreeRange(programLastPage * pageSize, memoryEnd)
        } else {
            appendFreeRange(firmwareEnd, memoryEnd)
        }
    }

    func writeDataArea() {
        var nextAddress = AdvancedRISCComputingFirmware.dataAreaAddress
        systemIdentifierAddress = nextAddress
        physicalAddressSpace.copyIntoPhysicalMemory(Array("SGI\0\0\0\0\0".utf8) + Array("IP20\0\0\0\0".utf8), physicalAddress: nextAddress)
        nextAddress += 16
        for descriptorIndex in memoryDescriptors.indices {
            memoryDescriptors[descriptorIndex].guestAddress = nextAddress
            writeWordToGuest(nextAddress, memoryDescriptors[descriptorIndex].descriptorType)
            writeWordToGuest(nextAddress + 4, memoryDescriptors[descriptorIndex].basePage)
            writeWordToGuest(nextAddress + 8, memoryDescriptors[descriptorIndex].pageCount)
            nextAddress += 12
        }
        timeFieldsAddress = nextAddress
    }

    /// Writes argv/envp for the loaded program and returns (argc, argv, envp) as kseg0 pointers.
    public func writeProgramArguments(_ arguments: [String]) -> (argumentCount: UInt32, argumentVector: UInt32, environmentVector: UInt32) {
        let environmentStrings = environmentVariables.map { "\($0.name)=\($0.value)" }
        let pointerTableAddress = AdvancedRISCComputingFirmware.argumentAreaAddress
        let environmentTableAddress = pointerTableAddress + UInt32(arguments.count + 1) * 4
        var stringAddress = environmentTableAddress + UInt32(environmentStrings.count + 1) * 4
        for (argumentIndex, argument) in arguments.enumerated() {
            writeWordToGuest(pointerTableAddress + UInt32(argumentIndex) * 4, AdvancedRISCComputingFirmware.kernelSegmentZeroAddress(stringAddress))
            stringAddress = writeStringToGuest(stringAddress, argument)
        }
        writeWordToGuest(pointerTableAddress + UInt32(arguments.count) * 4, 0)
        for (environmentIndex, entry) in environmentStrings.enumerated() {
            writeWordToGuest(environmentTableAddress + UInt32(environmentIndex) * 4, AdvancedRISCComputingFirmware.kernelSegmentZeroAddress(stringAddress))
            stringAddress = writeStringToGuest(stringAddress, entry)
        }
        writeWordToGuest(environmentTableAddress + UInt32(environmentStrings.count) * 4, 0)
        return (UInt32(arguments.count),
                AdvancedRISCComputingFirmware.kernelSegmentZeroAddress(pointerTableAddress),
                AdvancedRISCComputingFirmware.kernelSegmentZeroAddress(environmentTableAddress))
    }

    // MARK: Guest memory access through virtual addresses

    func readGuestString(_ processor: MIPSProcessor, _ virtualAddress: UInt32, maximumLength: Int = 256) -> String {
        var bytes: [UInt8] = []
        var address = virtualAddress
        while bytes.count < maximumLength, let physical = processor.physicalAddressForDebugger(address),
              let byte = try? physicalAddressSpace.readByte(physical), byte != 0 {
            bytes.append(byte)
            address &+= 1
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func writeGuestWord(_ processor: MIPSProcessor, _ virtualAddress: UInt32, _ value: UInt32) {
        guard virtualAddress != 0, let physical = processor.physicalAddressForDebugger(virtualAddress) else { return }
        try? physicalAddressSpace.writeWord(physical, value)
    }

    // MARK: Service dispatch

    /// Entry point wired to `MIPSProcessor.firmwareServiceCallHandler`.
    public func handleServiceCall(_ processor: MIPSProcessor, serviceNumber: UInt32) -> Bool {
        func argument(_ index: Int) -> UInt32 { UInt32(truncatingIfNeeded: processor.readGeneralRegister(4 + index)) }
        func returnValue(_ value: UInt32) { processor.writeGeneralRegister(2, MIPSProcessor.signExtendWord(value)) }

        if serviceNumber == AdvancedRISCComputingFirmware.unexpectedExceptionServiceNumber {
            let causeCode = (processor.cp0Cause >> 2) & 0x1f
            machineStopRequestHandler?(String(format: "unexpected exception before the guest installed its vectors: cause %u, EPC 0x%08x, BadVAddr 0x%08x",
                                              causeCode, UInt32(truncatingIfNeeded: processor.cp0ExceptionProgramCounter),
                                              UInt32(truncatingIfNeeded: processor.cp0BadVirtualAddress)))
            return true
        }
        guard let service = FirmwareService(rawValue: Int(serviceNumber)) else { return false }
        if traceServiceCalls {
            FileHandle.standardError.write("xiri: ARCS \(service) a0=0x\(String(argument(0), radix: 16)) a1=0x\(String(argument(1), radix: 16))\n".data(using: .utf8)!)
        }
        let errorNoDevice: UInt32 = 13
        let errorInvalid: UInt32 = 7
        let errorTryAgain: UInt32 = 3

        switch service {
        case .halt, .powerDown, .restart, .reboot, .enterInteractiveMode, .returnFromMain:
            machineStopRequestHandler?("guest called the firmware \(service) service")
            returnValue(0)
        case .getPeer:
            returnValue(componentAddress(relativeTo: argument(0), relation: .peer))
        case .getChild:
            returnValue(componentAddress(relativeTo: argument(0), relation: .child))
        case .getParent:
            returnValue(componentAddress(relativeTo: argument(0), relation: .parent))
        case .getConfigurationData:
            returnValue(errorInvalid)
        case .addChild, .getComponent:
            returnValue(0)
        case .deleteComponent:
            returnValue(errorInvalid)
        case .saveConfiguration, .flushAllCaches, .signal:
            returnValue(0)
        case .getSystemIdentifier:
            returnValue(AdvancedRISCComputingFirmware.kernelSegmentZeroAddress(systemIdentifierAddress))
        case .getMemoryDescriptor:
            returnValue(nextMemoryDescriptorAddress(after: argument(0)))
        case .getTime:
            writeTimeFields()
            returnValue(AdvancedRISCComputingFirmware.kernelSegmentZeroAddress(timeFieldsAddress))
        case .getRelativeTime:
            returnValue(UInt32(truncatingIfNeeded: processor.executedInstructionCount / EmulatedTimeBase.processorClockHertz))
        case .read:
            let fileIdentifier = argument(0)
            guard fileIdentifier == 0 else { returnValue(errorNoDevice); break }
            let requestedCount = argument(2)
            var transferred: UInt32 = 0
            var bufferAddress = argument(1)
            while transferred < requestedCount, let inputByte = consoleInputProvider?() {
                if let physical = processor.physicalAddressForDebugger(bufferAddress) { try? physicalAddressSpace.writeByte(physical, inputByte) }
                bufferAddress &+= 1
                transferred += 1
            }
            if transferred == 0 && requestedCount > 0 {
                // Nothing typed yet: re-execute the service call until input arrives.
                processor.jump(to: processor.currentInstructionAddress)
                return true
            }
            writeGuestWord(processor, argument(3), transferred)
            returnValue(0)
        case .getReadStatus:
            returnValue(argument(0) == 0 && (consoleInputAvailable?() ?? false) ? 0 : errorTryAgain)
        case .write:
            let fileIdentifier = argument(0)
            guard fileIdentifier == 1 || fileIdentifier == 0 else { returnValue(errorNoDevice); break }
            let byteCount = argument(2)
            var bufferAddress = argument(1)
            for _ in 0..<byteCount {
                if let physical = processor.physicalAddressForDebugger(bufferAddress), let byte = try? physicalAddressSpace.readByte(physical) {
                    consoleOutputHandler?(byte)
                }
                bufferAddress &+= 1
            }
            writeGuestWord(processor, argument(3), byteCount)
            returnValue(0)
        case .getEnvironmentVariable:
            let requestedName = readGuestString(processor, argument(0))
            if let entry = environmentVariables.first(where: { $0.name.caseInsensitiveCompare(requestedName) == .orderedSame }) {
                _ = writeStringToGuest(AdvancedRISCComputingFirmware.stringReturnBufferAddress, entry.value)
                returnValue(AdvancedRISCComputingFirmware.kernelSegmentZeroAddress(AdvancedRISCComputingFirmware.stringReturnBufferAddress))
            } else {
                returnValue(0)
            }
        case .setEnvironmentVariable:
            let name = readGuestString(processor, argument(0))
            let value = readGuestString(processor, argument(1))
            environmentVariables.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            if !value.isEmpty { environmentVariables.append((name, value)) }
            returnValue(0)
        case .load, .invoke, .execute, .getDirectoryEntry, .open, .close, .seek, .mount,
             .getFileInformation, .setFileInformation, .testUnicode, .getDisplayStatus:
            returnValue(errorNoDevice)
        }
        return true
    }

    enum ComponentRelation { case peer, child, parent }

    func componentAddress(relativeTo kernelSegmentAddress: UInt32, relation: ComponentRelation) -> UInt32 {
        let encode = { (index: Int) -> UInt32 in AdvancedRISCComputingFirmware.kernelSegmentZeroAddress(self.components[index].guestAddress) }
        if kernelSegmentAddress == 0 {
            return relation == .child ? encode(0) : 0
        }
        let physicalAddress = kernelSegmentAddress & 0x1fff_ffff
        guard let currentIndex = components.firstIndex(where: { $0.guestAddress == physicalAddress }) else { return 0 }
        switch relation {
        case .parent:
            return components[currentIndex].parentIndex.map(encode) ?? 0
        case .child:
            return components.firstIndex(where: { $0.parentIndex == currentIndex }).map(encode) ?? 0
        case .peer:
            let parent = components[currentIndex].parentIndex
            guard parent != nil else { return 0 }
            return components[(currentIndex + 1)...].firstIndex(where: { $0.parentIndex == parent }).map(encode) ?? 0
        }
    }

    func nextMemoryDescriptorAddress(after kernelSegmentAddress: UInt32) -> UInt32 {
        if kernelSegmentAddress == 0 {
            return memoryDescriptors.first.map { AdvancedRISCComputingFirmware.kernelSegmentZeroAddress($0.guestAddress) } ?? 0
        }
        let physicalAddress = kernelSegmentAddress & 0x1fff_ffff
        guard let currentIndex = memoryDescriptors.firstIndex(where: { $0.guestAddress == physicalAddress }),
              currentIndex + 1 < memoryDescriptors.count else { return 0 }
        return AdvancedRISCComputingFirmware.kernelSegmentZeroAddress(memoryDescriptors[currentIndex + 1].guestAddress)
    }

    func writeTimeFields() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: Date())
        let fields = [parts.year ?? 2000, parts.month ?? 1, parts.day ?? 1, parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0, 0, (parts.weekday ?? 1) - 1]
        for (fieldIndex, fieldValue) in fields.enumerated() {
            writeHalfwordToGuest(timeFieldsAddress + UInt32(fieldIndex) * 2, UInt16(fieldValue))
        }
    }
}

// MARK: Saved states

extension AdvancedRISCComputingFirmware {
    func transferState(_ state: MachineState) {
        var variables = environmentVariables.map { [$0.name, $0.value] }
        state("environmentVariables", &variables)
        if state.isLoading { environmentVariables = variables.filter { $0.count == 2 }.map { ($0[0], $0[1]) } }
    }
}
