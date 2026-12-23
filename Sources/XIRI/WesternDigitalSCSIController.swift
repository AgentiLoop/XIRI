// WesternDigitalSCSIController.swift
// The Western Digital WD33C93A SCSI bus interface controller on the Indigo's
// HPC1.5, together with the HPC's SCSI DMA channel.
//
// Chip behaviour follows the WD33C93A SCSI-Bus Interface Controller data
// sheet: indirect register file selected through the address register,
// auxiliary status (INT, LCI, BSY, CIP, DBR), the SCSI status register's
// interrupt codes, level-I/II commands (RESET, ABORT, SELECT, SELECT-AND-
// TRANSFER, TRANSFER INFO, NEGATE ACK, ASSERT ATN) and the command phase
// register used by SELECT-AND-TRANSFER.
//
// Placement (NetBSD sgimips hpcreg.h, wdsc.c): auxiliary status/address at
// HPC offset 0x122, data register at 0x126; DMA channel registers at 0x88
// (byte count), 0x8c (current buffer), 0x90 (next descriptor), 0x94
// (control: 0x01 reset, 0x02 flush, 0x10 device-to-memory, 0x80 active).
// HPC1 descriptors are three words: byte count, buffer address (bit 31 =
// end of chain), next descriptor address.
//
// Targets respond instantly; the CPU interrupt line is raised a short
// emulated time after the chip posts an interrupt, as real hardware does.

import Foundation

public final class WesternDigitalSCSIController: TimedDevice {
    enum BusPhase: UInt8, Codable {
        case dataOut = 0, dataIn = 1, command = 2, status = 3, messageOut = 6, messageIn = 7
        case busFree = 0xff
    }

    // MARK: Register file

    var registers = [UInt8](repeating: 0, count: 32)
    var selectedRegisterIndex = 0
    var auxiliaryStatus: UInt8 = 0
    var queuedStatusCodes: [UInt8] = []
    static let auxiliaryInterruptPending: UInt8 = 0x80
    static let auxiliaryBusy: UInt8 = 0x20
    static let auxiliaryDataBufferReady: UInt8 = 0x01
    static let registerOwnIdentifier = 0x00, registerControl = 0x01, registerTargetLogicalUnit = 0x0f
    static let registerCommandPhase = 0x10, registerTransferCountHigh = 0x12, registerDestinationIdentifier = 0x15
    static let registerStatus = 0x17, registerCommand = 0x18, registerData = 0x19, registerAuxiliaryStatus = 0x1f

    // MARK: Targets and bus state

    public var targets: [Int: SCSIStorageDevice] = [:]
    var connectedTargetIdentifier: Int?
    var busPhase: BusPhase = .busFree
    var receivedMessageBytes: [UInt8] = []
    var receivedCommandBytes: [UInt8] = []
    var expectedDataOutLength = 0
    var receivedDataOutBytes: [UInt8] = []
    var pendingDataInBytes: [UInt8] = []
    var pendingDataInIndex = 0
    var statusByteToSend: UInt8 = 0
    var messageInBytes: [UInt8] = []
    var messageInIndex = 0
    var messageInAwaitingAcknowledge = false
    var phaseAfterMessageIn: BusPhase = .busFree
    var attentionAsserted = false

    // Transfer-info state
    var transferInProgress = false
    var transferRemainingThisCommand = 0
    var transferUsesDirectMemoryAccess = false
    var combinationCommandActive = false

    // MARK: DMA channel registers

    public var dmaByteCount: UInt32 = 0
    public var dmaCurrentBufferPointer: UInt32 = 0
    public var dmaNextDescriptorPointer: UInt32 = 0
    public var dmaControl: UInt32 = 0
    public var dmaConfiguration: UInt32 = 0
    var dmaCurrentDescriptorIsLast = false
    var dmaDescriptorLoaded = false
    static let dmaControlReset: UInt32 = 0x01, dmaControlFlush: UInt32 = 0x02
    static let dmaControlDeviceToMemory: UInt32 = 0x10, dmaControlActive: UInt32 = 0x80

    let physicalAddressSpace: PhysicalAddressSpace
    var currentInstructionCount: UInt64 = 0
    var interruptVisibleAtInstruction: UInt64 = 0
    static let interruptLatencyInstructions: UInt64 = 2_000
    public var interruptLineSetter: ((Bool) -> Void)?
    public var tracesCommands = false

    public init(physicalAddressSpace: PhysicalAddressSpace) {
        self.physicalAddressSpace = physicalAddressSpace
    }

    // MARK: Bus-side register windows (offsets within the HPC)

    public func readChipRegister(isDataRegister: Bool) -> UInt8 {
        if !isDataRegister { return auxiliaryStatus }
        let index = selectedRegisterIndex
        let value: UInt8
        switch index {
        case WesternDigitalSCSIController.registerStatus:
            value = registers[index]
            acknowledgeInterrupt()
        case WesternDigitalSCSIController.registerData:
            value = readDataRegister()
        case WesternDigitalSCSIController.registerAuxiliaryStatus:
            value = auxiliaryStatus
        default:
            value = registers[index & 0x1f]
        }
        advanceRegisterPointer()
        return value
    }

    public func writeChipRegister(isDataRegister: Bool, value: UInt8) {
        if !isDataRegister { selectedRegisterIndex = Int(value & 0x1f); return }
        let index = selectedRegisterIndex
        switch index {
        case WesternDigitalSCSIController.registerCommand:
            registers[index] = value
            executeCommand(value)
        case WesternDigitalSCSIController.registerData:
            writeDataRegister(value)
        case WesternDigitalSCSIController.registerStatus, WesternDigitalSCSIController.registerAuxiliaryStatus:
            break
        default:
            registers[index & 0x1f] = value
        }
        advanceRegisterPointer()
    }

    func advanceRegisterPointer() {
        let index = selectedRegisterIndex
        if index != WesternDigitalSCSIController.registerCommand && index != WesternDigitalSCSIController.registerData
            && index != WesternDigitalSCSIController.registerAuxiliaryStatus {
            selectedRegisterIndex = (index + 1) & 0x1f
        }
    }

    // MARK: Interrupts

    func postInterrupt(statusCode: UInt8) {
        if tracesCommands { FileHandle.standardError.write("xiri: wd33c93 interrupt csr=0x\(String(statusCode, radix: 16)) phase=\(busPhase)\n".data(using: .utf8)!) }
        if (auxiliaryStatus & WesternDigitalSCSIController.auxiliaryInterruptPending) != 0 {
            queuedStatusCodes.append(statusCode)
            return
        }
        registers[WesternDigitalSCSIController.registerStatus] = statusCode
        auxiliaryStatus |= WesternDigitalSCSIController.auxiliaryInterruptPending
        auxiliaryStatus &= ~WesternDigitalSCSIController.auxiliaryBusy
        interruptVisibleAtInstruction = currentInstructionCount + WesternDigitalSCSIController.interruptLatencyInstructions
        updateInterruptLine()
    }

    func acknowledgeInterrupt() {
        auxiliaryStatus &= ~WesternDigitalSCSIController.auxiliaryInterruptPending
        if !queuedStatusCodes.isEmpty {
            let next = queuedStatusCodes.removeFirst()
            postInterrupt(statusCode: next)
        }
        updateInterruptLine()
    }

    public var isInterruptAsserted: Bool {
        (auxiliaryStatus & WesternDigitalSCSIController.auxiliaryInterruptPending) != 0 && currentInstructionCount >= interruptVisibleAtInstruction
    }

    func updateInterruptLine() { interruptLineSetter?(isInterruptAsserted) }

    public func advanceEmulatedTime(toInstructionCount currentInstructionCount: UInt64) {
        self.currentInstructionCount = currentInstructionCount
        pumpDirectMemoryAccess()
        updateInterruptLine()
    }

    // MARK: Transfer count

    var transferCount: Int {
        get {
            let base = WesternDigitalSCSIController.registerTransferCountHigh
            return Int(registers[base]) << 16 | Int(registers[base + 1]) << 8 | Int(registers[base + 2])
        }
        set {
            let base = WesternDigitalSCSIController.registerTransferCountHigh
            registers[base] = UInt8((newValue >> 16) & 0xff)
            registers[base + 1] = UInt8((newValue >> 8) & 0xff)
            registers[base + 2] = UInt8(newValue & 0xff)
        }
    }

    var directMemoryAccessModeSelected: Bool { (registers[WesternDigitalSCSIController.registerControl] & 0xe0) != 0 }

    // MARK: Commands

    func executeCommand(_ commandByte: UInt8) {
        let singleByteTransfer = (commandByte & 0x80) != 0
        let command = commandByte & 0x7f
        if tracesCommands { FileHandle.standardError.write("xiri: wd33c93 command 0x\(String(commandByte, radix: 16)) phase=\(busPhase)\n".data(using: .utf8)!) }
        switch command {
        case 0x00: resetChip()
        case 0x01: // ABORT
            transferInProgress = false
            combinationCommandActive = false
            auxiliaryStatus &= ~(WesternDigitalSCSIController.auxiliaryBusy | WesternDigitalSCSIController.auxiliaryDataBufferReady)
        case 0x02: attentionAsserted = true
        case 0x03: negateAcknowledge()
        case 0x04: disconnectFromBus()
        case 0x06, 0x07: selectTarget(withAttention: command == 0x06)
        case 0x08, 0x09: runSelectAndTransfer(withAttention: command == 0x08)
        case 0x0f: break // SET IDI
        case 0x20, 0x19: beginTransferInformation(singleByte: singleByteTransfer)
        default:
            postInterrupt(statusCode: 0x40) // invalid command
        }
    }

    func resetChip() {
        let ownIdentifier = registers[WesternDigitalSCSIController.registerOwnIdentifier]
        registers = [UInt8](repeating: 0, count: 32)
        registers[WesternDigitalSCSIController.registerOwnIdentifier] = ownIdentifier
        registers[0x03] = 0x00 // microcode revision (cdb1, valid with RAF)
        disconnectFromBus()
        queuedStatusCodes.removeAll()
        auxiliaryStatus = 0
        let advancedFeaturesEnabled = (ownIdentifier & 0x08) != 0
        postInterrupt(statusCode: advancedFeaturesEnabled ? 0x01 : 0x00)
    }

    func disconnectFromBus() {
        connectedTargetIdentifier = nil
        busPhase = .busFree
        transferInProgress = false
        combinationCommandActive = false
        messageInAwaitingAcknowledge = false
        attentionAsserted = false
    }

    var selectedTarget: SCSIStorageDevice? {
        connectedTargetIdentifier.flatMap { targets[$0] }
    }

    func selectTarget(withAttention: Bool) {
        let targetIdentifier = Int(registers[WesternDigitalSCSIController.registerDestinationIdentifier] & 7)
        guard targets[targetIdentifier] != nil else {
            busPhase = .busFree
            postInterrupt(statusCode: 0x42) // selection timeout
            return
        }
        connectTarget(targetIdentifier)
        busPhase = withAttention ? .messageOut : .command
        postInterrupt(statusCode: 0x88 | busPhase.rawValue) // bus service required in the new phase
    }

    func connectTarget(_ targetIdentifier: Int) {
        connectedTargetIdentifier = targetIdentifier
        receivedMessageBytes = []
        receivedCommandBytes = []
        receivedDataOutBytes = []
        pendingDataInBytes = []
        pendingDataInIndex = 0
        messageInBytes = []
        messageInIndex = 0
        messageInAwaitingAcknowledge = false
        attentionAsserted = false
    }

    // MARK: Target-side sequencing

    var commandBlockIsComplete: Bool {
        guard let firstByte = receivedCommandBytes.first else { return false }
        return receivedCommandBytes.count >= SCSIStorageDevice.commandDescriptorBlockLength(forOperationCode: firstByte)
    }

    /// Runs the command once the CDB (and any DATA OUT bytes) have arrived; returns the next phase.
    func executeTargetCommand() -> BusPhase {
        guard let target = selectedTarget else { return .busFree }
        let commandBlock = receivedCommandBytes
        if tracesCommands { FileHandle.standardError.write("xiri: scsi target \(connectedTargetIdentifier ?? -1) cdb \(commandBlock.map { String(format: "%02x", $0) }.joined(separator: " "))\n".data(using: .utf8)!) }
        let identifyMessage = receivedMessageBytes.first(where: { ($0 & 0x80) != 0 }) ?? 0x80
        if (identifyMessage & 0x07) != 0 {
            // Only logical unit 0 exists: INQUIRY reports "not present", others fail.
            if commandBlock[0] == 0x12 {
                var inquiry = [UInt8](repeating: 0, count: 36)
                inquiry[0] = 0x7f
                pendingDataInBytes = Array(inquiry.prefix(Int(commandBlock[4])))
                pendingDataInIndex = 0
                statusByteToSend = SCSICommandOutcome.goodStatus
                return .dataIn
            }
            statusByteToSend = SCSICommandOutcome.checkConditionStatus
            return .status
        }
        let outcome = target.executeCommand(commandBlock, dataFromInitiator: receivedDataOutBytes)
        statusByteToSend = outcome.statusByte
        pendingDataInBytes = outcome.dataForInitiator
        pendingDataInIndex = 0
        return pendingDataInBytes.isEmpty ? .status : .dataIn
    }

    /// Target decision after the initiator has finished sending in an OUT phase.
    func targetPhaseAfterOutPhase() -> BusPhase {
        switch busPhase {
        case .messageOut:
            if receivedMessageBytes.contains(0x01) {
                // Extended message (synchronous negotiation): reject it, stay asynchronous.
                receivedMessageBytes.removeAll { $0 != 0x80 && ($0 & 0x80) == 0 }
                messageInBytes = [0x07]
                messageInIndex = 0
                phaseAfterMessageIn = receivedCommandBytes.isEmpty ? .command : busPhase
                return .messageIn
            }
            return .command
        case .command:
            guard commandBlockIsComplete, let target = selectedTarget else { return .command }
            expectedDataOutLength = target.dataOutLength(for: receivedCommandBytes)
            if expectedDataOutLength > 0 { return .dataOut }
            return executeTargetCommand()
        case .dataOut:
            if receivedDataOutBytes.count < expectedDataOutLength { return .dataOut }
            return executeTargetCommand()
        default:
            return busPhase
        }
    }

    func enterMessageInWithCommandComplete() {
        messageInBytes = [0x00] // COMMAND COMPLETE
        messageInIndex = 0
        phaseAfterMessageIn = .busFree
        busPhase = .messageIn
    }

    // MARK: TRANSFER INFO

    func beginTransferInformation(singleByte: Bool) {
        guard busPhase != .busFree else { postInterrupt(statusCode: 0x41); return }
        transferRemainingThisCommand = singleByte ? 1 : transferCount
        if transferRemainingThisCommand == 0 { transferRemainingThisCommand = singleByte ? 1 : 0 }
        transferUsesDirectMemoryAccess = !singleByte && directMemoryAccessModeSelected && (busPhase == .dataIn || busPhase == .dataOut)
        transferInProgress = true
        combinationCommandActive = false
        auxiliaryStatus |= WesternDigitalSCSIController.auxiliaryBusy
        if transferRemainingThisCommand == 0 {
            completeTransferInformation()
            return
        }
        refreshDataBufferReady()
        pumpDirectMemoryAccess()
    }

    func refreshDataBufferReady() {
        let wantsProgrammedIO = transferInProgress && !transferUsesDirectMemoryAccess && transferRemainingThisCommand > 0
        let phaseHasData: Bool
        switch busPhase {
        case .dataIn: phaseHasData = pendingDataInIndex < pendingDataInBytes.count
        case .status, .messageIn: phaseHasData = true
        case .messageOut, .command, .dataOut: phaseHasData = true
        case .busFree: phaseHasData = false
        }
        if wantsProgrammedIO && phaseHasData {
            auxiliaryStatus |= WesternDigitalSCSIController.auxiliaryDataBufferReady
        } else {
            auxiliaryStatus &= ~WesternDigitalSCSIController.auxiliaryDataBufferReady
        }
    }

    /// One byte from the target in the current IN phase.
    func takeByteFromTarget() -> UInt8? {
        switch busPhase {
        case .dataIn:
            guard pendingDataInIndex < pendingDataInBytes.count else { return nil }
            defer { pendingDataInIndex += 1 }
            return pendingDataInBytes[pendingDataInIndex]
        case .status:
            return statusByteToSend
        case .messageIn:
            guard messageInIndex < messageInBytes.count else { return nil }
            defer { messageInIndex += 1 }
            return messageInBytes[messageInIndex]
        default:
            return nil
        }
    }

    /// One byte from the initiator in the current OUT phase.
    func giveByteToTarget(_ byte: UInt8) {
        switch busPhase {
        case .messageOut: receivedMessageBytes.append(byte)
        case .command: receivedCommandBytes.append(byte)
        case .dataOut: receivedDataOutBytes.append(byte)
        default: break
        }
    }

    func readDataRegister() -> UInt8 {
        guard transferInProgress, !transferUsesDirectMemoryAccess, transferRemainingThisCommand > 0 else { return registers[WesternDigitalSCSIController.registerData] }
        let byte = takeByteFromTarget() ?? 0
        registers[WesternDigitalSCSIController.registerData] = byte
        noteBytesTransferred(1)
        return byte
    }

    func writeDataRegister(_ byte: UInt8) {
        registers[WesternDigitalSCSIController.registerData] = byte
        guard transferInProgress, !transferUsesDirectMemoryAccess, transferRemainingThisCommand > 0 else { return }
        giveByteToTarget(byte)
        noteBytesTransferred(1)
    }

    func noteBytesTransferred(_ byteCount: Int) {
        transferRemainingThisCommand -= byteCount
        if transferCount >= byteCount { transferCount -= byteCount } else { transferCount = 0 }
        if combinationCommandActive {
            refreshDataBufferReady()
            combinationDataProgress()
            return
        }
        let phaseExhausted: Bool
        switch busPhase {
        case .dataIn: phaseExhausted = pendingDataInIndex >= pendingDataInBytes.count
        case .status: phaseExhausted = true
        case .messageIn: phaseExhausted = true // each message byte needs NEGATE ACK
        case .command: phaseExhausted = commandBlockIsComplete
        case .dataOut: phaseExhausted = receivedDataOutBytes.count >= expectedDataOutLength
        case .messageOut: phaseExhausted = false
        case .busFree: phaseExhausted = true
        }
        if transferRemainingThisCommand <= 0 || phaseExhausted {
            completeTransferInformation()
        } else {
            refreshDataBufferReady()
        }
    }

    func completeTransferInformation() {
        transferInProgress = false
        auxiliaryStatus &= ~(WesternDigitalSCSIController.auxiliaryDataBufferReady | WesternDigitalSCSIController.auxiliaryBusy)
        let previousPhase = busPhase
        let leftoverCount = transferRemainingThisCommand
        switch previousPhase {
        case .messageIn:
            messageInAwaitingAcknowledge = true
            postInterrupt(statusCode: 0x20) // message received, ACK asserted
            return
        case .messageOut, .command, .dataOut:
            busPhase = targetPhaseAfterOutPhase()
        case .dataIn:
            if pendingDataInIndex >= pendingDataInBytes.count { busPhase = .status }
        case .status:
            enterMessageInWithCommandComplete()
        case .busFree:
            break
        }
        let mismatch = leftoverCount > 0 && busPhase != previousPhase
        postInterrupt(statusCode: (mismatch ? 0x48 : 0x18) | (busPhase == .busFree ? 0 : busPhase.rawValue))
    }

    func negateAcknowledge() {
        guard messageInAwaitingAcknowledge else { return }
        messageInAwaitingAcknowledge = false
        if attentionAsserted {
            attentionAsserted = false
            busPhase = .messageOut
            postInterrupt(statusCode: 0x88 | busPhase.rawValue)
            return
        }
        if messageInIndex < messageInBytes.count {
            postInterrupt(statusCode: 0x88 | BusPhase.messageIn.rawValue)
            return
        }
        busPhase = phaseAfterMessageIn
        if busPhase == .busFree {
            disconnectFromBus()
            postInterrupt(statusCode: 0x85) // disconnected, bus free
        } else {
            postInterrupt(statusCode: 0x88 | busPhase.rawValue)
        }
    }

    // MARK: SELECT-AND-TRANSFER

    /// Runs the whole command sequence the WD33C93A automates, using the
    /// command phase register (0x10) as the resume point.
    func runSelectAndTransfer(withAttention: Bool) {
        let commandPhaseRegister = WesternDigitalSCSIController.registerCommandPhase
        var resumePoint = registers[commandPhaseRegister]
        if resumePoint < 0x10 {
            let targetIdentifier = Int(registers[WesternDigitalSCSIController.registerDestinationIdentifier] & 7)
            guard targets[targetIdentifier] != nil else {
                registers[commandPhaseRegister] = 0x00
                postInterrupt(statusCode: 0x42)
                return
            }
            connectTarget(targetIdentifier)
            registers[commandPhaseRegister] = 0x10
            if withAttention {
                let logicalUnit = registers[WesternDigitalSCSIController.registerTargetLogicalUnit] & 7
                receivedMessageBytes = [0x80 | logicalUnit]
            }
            resumePoint = 0x20
        }
        if resumePoint < 0x30 {
            busPhase = .command
            registers[commandPhaseRegister] = 0x30
            let operationCode = registers[0x03]
            let commandLength = SCSIStorageDevice.commandDescriptorBlockLength(forOperationCode: operationCode)
            receivedCommandBytes = Array(registers[0x03..<(0x03 + commandLength)])
            registers[commandPhaseRegister] = 0x30 + UInt8(commandLength)
            busPhase = targetPhaseAfterOutPhase()
            resumePoint = 0x41
        }
        registers[commandPhaseRegister] = max(registers[commandPhaseRegister], resumePoint < 0x46 ? 0x41 : resumePoint)
        if busPhase == .dataIn || busPhase == .dataOut {
            // Data phase: move bytes by DMA (or PIO) under the transfer count, then finish.
            combinationCommandActive = true
            transferRemainingThisCommand = transferCount
            transferUsesDirectMemoryAccess = directMemoryAccessModeSelected
            transferInProgress = true
            auxiliaryStatus |= WesternDigitalSCSIController.auxiliaryBusy
            if transferRemainingThisCommand == 0 {
                transferInProgress = false
                combinationCommandActive = false
                postInterrupt(statusCode: 0x48 | busPhase.rawValue) // count exhausted in a data phase
                return
            }
            refreshDataBufferReady()
            pumpDirectMemoryAccess()
            return
        }
        finishSelectAndTransferAfterData()
    }

    /// Status and message-in phases of SELECT-AND-TRANSFER.
    func finishSelectAndTransferAfterData() {
        combinationCommandActive = false
        transferInProgress = false
        auxiliaryStatus &= ~(WesternDigitalSCSIController.auxiliaryBusy | WesternDigitalSCSIController.auxiliaryDataBufferReady)
        if busPhase == .dataIn { pendingDataInIndex = pendingDataInBytes.count; busPhase = .status }
        guard busPhase == .status else {
            postInterrupt(statusCode: 0x48 | (busPhase == .busFree ? 0 : busPhase.rawValue))
            return
        }
        registers[WesternDigitalSCSIController.registerTargetLogicalUnit] = statusByteToSend
        registers[WesternDigitalSCSIController.registerCommandPhase] = 0x60
        disconnectFromBus()
        postInterrupt(statusCode: 0x16) // select-and-transfer completed
    }

    // MARK: Combination-command data movement by PIO

    func combinationDataProgress() {
        guard combinationCommandActive else { return }
        let phaseDone: Bool
        if busPhase == .dataIn { phaseDone = pendingDataInIndex >= pendingDataInBytes.count }
        else { phaseDone = receivedDataOutBytes.count >= expectedDataOutLength }
        if phaseDone {
            if busPhase == .dataOut { busPhase = executeTargetCommand() }
            if busPhase == .dataIn && pendingDataInIndex >= pendingDataInBytes.count { busPhase = .status }
            registers[WesternDigitalSCSIController.registerCommandPhase] = 0x46
            finishSelectAndTransferAfterData()
        } else if transferRemainingThisCommand <= 0 {
            transferInProgress = false
            combinationCommandActive = false
            auxiliaryStatus &= ~(WesternDigitalSCSIController.auxiliaryBusy | WesternDigitalSCSIController.auxiliaryDataBufferReady)
            registers[WesternDigitalSCSIController.registerCommandPhase] = 0x45
            postInterrupt(statusCode: 0x48 | busPhase.rawValue)
        }
    }

    // MARK: HPC DMA channel

    public func readDMARegister(offset: UInt32) -> UInt32 {
        switch offset {
        case 0x88: return dmaByteCount
        case 0x8c: return dmaCurrentBufferPointer
        case 0x90: return dmaNextDescriptorPointer
        case 0x94: return dmaControl
        case 0x98: return dmaConfiguration
        case 0x9c: return 0
        default: return 0
        }
    }

    public func writeDMARegister(offset: UInt32, value: UInt32) {
        switch offset {
        case 0x88: dmaByteCount = value
        case 0x8c: dmaCurrentBufferPointer = value & 0x0fff_ffff
        case 0x90:
            dmaNextDescriptorPointer = value & 0x0fff_ffff
            dmaDescriptorLoaded = false
        case 0x94:
            if tracesCommands { FileHandle.standardError.write("xiri: hpc dma control 0x\(String(value, radix: 16)) remaining=\(transferRemainingThisCommand) tc=\(transferCount)\n".data(using: .utf8)!) }
            if (value & WesternDigitalSCSIController.dmaControlReset) != 0 {
                dmaControl = 0
                dmaDescriptorLoaded = false
                for target in targets.values { target.busWasReset() }
                resetChip()
                return
            }
            dmaControl = value & ~(WesternDigitalSCSIController.dmaControlFlush)
            if (value & WesternDigitalSCSIController.dmaControlFlush) != 0 {
                dmaControl &= ~WesternDigitalSCSIController.dmaControlActive
            }
            if (dmaControl & WesternDigitalSCSIController.dmaControlActive) != 0 && !dmaDescriptorLoaded {
                loadNextDescriptor()
            }
            pumpDirectMemoryAccess()
        case 0x98: dmaConfiguration = value
        default: break
        }
    }

    func loadNextDescriptor() {
        let descriptorAddress = dmaNextDescriptorPointer & 0x0fff_ffff
        guard let controlWord = try? physicalAddressSpace.readWord(descriptorAddress),
              let bufferAddress = try? physicalAddressSpace.readWord(descriptorAddress + 4),
              let nextAddress = try? physicalAddressSpace.readWord(descriptorAddress + 8) else {
            dmaControl &= ~WesternDigitalSCSIController.dmaControlActive
            return
        }
        if tracesCommands { FileHandle.standardError.write("xiri: hpc dma descriptor @0x\(String(descriptorAddress, radix: 16)): ctl=0x\(String(controlWord, radix: 16)) buf=0x\(String(bufferAddress, radix: 16)) next=0x\(String(nextAddress, radix: 16))\n".data(using: .utf8)!) }
        // HPC1: word 0 holds the byte count in bits 12:0 (the upper bits are
        // not looked at, and the PROM leaves leftovers there); word 1 holds
        // the 28-bit physical buffer address, end-of-chain in bit 31, and
        // ignored bits 30:28.
        dmaByteCount = controlWord & 0x1fff
        dmaCurrentBufferPointer = bufferAddress & 0x0fff_ffff
        dmaCurrentDescriptorIsLast = (bufferAddress & 0x8000_0000) != 0 || (nextAddress & 0x0fff_ffff) == 0
        dmaNextDescriptorPointer = nextAddress & 0x0fff_ffff
        dmaDescriptorLoaded = true
    }

    var dmaActive: Bool { (dmaControl & WesternDigitalSCSIController.dmaControlActive) != 0 }

    /// Moves bytes between the target and memory while both sides are ready.
    func pumpDirectMemoryAccess() {
        if combinationCommandActive && !transferUsesDirectMemoryAccess {
            refreshDataBufferReady()
            combinationDataProgress()
            return
        }
        guard transferInProgress, transferUsesDirectMemoryAccess else { return }
        while transferRemainingThisCommand > 0 && dmaActive {
            if !dmaDescriptorLoaded { loadNextDescriptor(); if !dmaActive { break } }
            var segmentRemaining = Int(dmaByteCount & 0x1fff)
            if segmentRemaining == 0 {
                if dmaCurrentDescriptorIsLast { dmaControl &= ~WesternDigitalSCSIController.dmaControlActive; break }
                dmaDescriptorLoaded = false
                continue
            }
            let deviceToMemory = (dmaControl & WesternDigitalSCSIController.dmaControlDeviceToMemory) != 0
            var movedThisRound = 0
            while segmentRemaining > 0 && transferRemainingThisCommand - movedThisRound > 0 {
                if deviceToMemory {
                    guard busPhase == .dataIn, let byte = takeByteFromTarget() else { break }
                    try? physicalAddressSpace.writeByte(dmaCurrentBufferPointer & 0x1fff_ffff, byte)
                } else {
                    guard busPhase == .dataOut, receivedDataOutBytes.count < expectedDataOutLength,
                          let byte = try? physicalAddressSpace.readByte(dmaCurrentBufferPointer & 0x1fff_ffff) else { break }
                    giveByteToTarget(byte)
                }
                dmaCurrentBufferPointer &+= 1
                segmentRemaining -= 1
                movedThisRound += 1
            }
            if tracesCommands && movedThisRound > 0 {
                let start = (dmaCurrentBufferPointer &- UInt32(movedThisRound)) & 0x1fff_ffff
                let head = physicalAddressSpace.copyFromPhysicalMemory(physicalAddress: start, byteCount: min(8, movedThisRound))
                FileHandle.standardError.write("xiri: hpc dma moved \(movedThisRound) to 0x\(String(start, radix: 16)) head=\(head.map { String(format: "%02x", $0) }.joined())\n".data(using: .utf8)!)
            }
            dmaByteCount = (dmaByteCount & 0x8000_0000) | UInt32(segmentRemaining)
            if movedThisRound == 0 { break }
            transferRemainingThisCommand -= movedThisRound
            transferCount = max(0, transferCount - movedThisRound)
            if segmentRemaining == 0 {
                if dmaCurrentDescriptorIsLast { dmaControl &= ~WesternDigitalSCSIController.dmaControlActive } else { dmaDescriptorLoaded = false }
            }
            let phaseExhausted = busPhase == .dataIn ? pendingDataInIndex >= pendingDataInBytes.count : receivedDataOutBytes.count >= expectedDataOutLength
            if phaseExhausted || transferRemainingThisCommand <= 0 { break }
        }
        let phaseExhausted = busPhase == .dataIn ? pendingDataInIndex >= pendingDataInBytes.count : receivedDataOutBytes.count >= expectedDataOutLength
        if phaseExhausted || transferRemainingThisCommand <= 0 {
            if combinationCommandActive {
                combinationDataProgress()
            } else {
                completeTransferInformation()
            }
        }
    }
}

// MARK: Saved states

extension WesternDigitalSCSIController {
    func transferState(_ state: MachineState) {
        state("registers", &registers)
        state("selectedRegisterIndex", &selectedRegisterIndex)
        state("auxiliaryStatus", &auxiliaryStatus)
        state("queuedStatusCodes", &queuedStatusCodes)
        state("connectedTargetIdentifier", &connectedTargetIdentifier)
        state("busPhase", &busPhase)
        state("receivedMessageBytes", &receivedMessageBytes)
        state("receivedCommandBytes", &receivedCommandBytes)
        state("expectedDataOutLength", &expectedDataOutLength)
        state("receivedDataOutBytes", &receivedDataOutBytes)
        state("pendingDataInBytes", &pendingDataInBytes)
        state("pendingDataInIndex", &pendingDataInIndex)
        state("statusByteToSend", &statusByteToSend)
        state("messageInBytes", &messageInBytes)
        state("messageInIndex", &messageInIndex)
        state("messageInAwaitingAcknowledge", &messageInAwaitingAcknowledge)
        state("phaseAfterMessageIn", &phaseAfterMessageIn)
        state("attentionAsserted", &attentionAsserted)
        state("transferInProgress", &transferInProgress)
        state("transferRemainingThisCommand", &transferRemainingThisCommand)
        state("transferUsesDirectMemoryAccess", &transferUsesDirectMemoryAccess)
        state("combinationCommandActive", &combinationCommandActive)
        state("dmaByteCount", &dmaByteCount)
        state("dmaCurrentBufferPointer", &dmaCurrentBufferPointer)
        state("dmaNextDescriptorPointer", &dmaNextDescriptorPointer)
        state("dmaControl", &dmaControl)
        state("dmaConfiguration", &dmaConfiguration)
        state("dmaCurrentDescriptorIsLast", &dmaCurrentDescriptorIsLast)
        state("dmaDescriptorLoaded", &dmaDescriptorLoaded)
        state("currentInstructionCount", &currentInstructionCount)
        state("interruptVisibleAtInstruction", &interruptVisibleAtInstruction)
    }
}
