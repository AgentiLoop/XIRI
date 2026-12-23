// SerialCommunicationsController.swift
// A Zilog Z85C30 serial communications controller (SCC), as used by the
// Indigo's HPC for the two serial ports (0x1fb80d10) and the keyboard/mouse
// lines (0x1fb80d00). Each byte register sits in the low byte of a 32-bit
// word: channel B control 0x3, channel B data 0x7, channel A control 0xb,
// channel A data 0xf (NetBSD sgimips zs.c, struct zsdevice).
//
// Register semantics come from Zilog's Z80C30/Z85C30 SCC User Manual
// (UM010901): WR0 commands, WR1 interrupt enables, WR9 master control,
// RR0 status, RR3 interrupt-pending bits (readable on channel A only),
// WR14 local loopback (used by the PROM's keyboard/mouse diagnostic) and
// the 85C30's WR7' with extended read-back of WR3/4/5/10.
// Transmitted characters reach the host immediately. Received ones may be
// spaced in time (receiveCharacterInterval): a driver that empties the
// receiver until it reports nothing more would otherwise take a pasted text
// in one interrupt, which stopped IRIX's console for good.

import Foundation

public final class SerialChannel {
    public let channelName: String
    public var writeRegisters = [UInt8](repeating: 0, count: 16)
    /// WR7' (85C30 extension, written through WR7 while WR15 D0 is set).
    public var writeRegisterSevenPrime: UInt8 = 0x20
    var extendedReadEnabled: Bool { (writeRegisterSevenPrime & 0x40) != 0 }
    var registerPointer = 0
    var receiveQueue: [UInt8] = []
    var hostInputQueue: [UInt8] = []
    let hostInputLock = NSLock()
    /// Instructions between two characters from the host; 0 is no wait.
    public var receiveCharacterInterval: UInt64 = 0
    private var currentInstructionCount: UInt64 = 0
    private var nextCharacterInstructionCount: UInt64 = 0
    var transmitInterruptPending = false
    var receiveInterruptPending = false
    var externalStatusInterruptPending = false
    /// The state of the carrier detect input, asserted without it.
    var carrierDetectProvider: (() -> Bool)?
    /// Receives every byte the guest transmits on this channel.
    public var transmittedByteHandler: ((UInt8) -> Void)?

    init(channelName: String) { self.channelName = channelName }

    /// Host side: queue bytes for the guest to receive. Thread-safe.
    public func enqueueHostInput(_ bytes: [UInt8]) {
        hostInputLock.lock()
        hostInputQueue.append(contentsOf: bytes)
        hostInputLock.unlock()
    }

    /// SGI mouse(7): active-low L/M/R buttons followed by signed X1,Y1,X2,Y2.
    /// Positive motion is right/up. Split large motion without losing distance.
    public func enqueueMouseMovement(deltaX: Int, deltaY: Int, left: Bool, middle: Bool, right: Bool) {
        let buttons: UInt8 = 0x80 | (left ? 0 : 4) | (middle ? 0 : 2) | (right ? 0 : 1)
        var x = deltaX, y = deltaY
        var bytes: [UInt8] = []
        repeat {
            // Keep motion bytes outside the 0x80...0x87 packet-header range.
            let dx = max(-120, min(127, x)), dy = max(-120, min(127, y))
            bytes.append(contentsOf: [buttons, UInt8(truncatingIfNeeded: dx), UInt8(truncatingIfNeeded: dy), 0, 0])
            x -= dx; y -= dy
        } while x != 0 || y != 0
        enqueueHostInput(bytes)
    }

    var receiveInterruptsEnabled: Bool { (writeRegisters[1] & 0x18) != 0 }
    var transmitInterruptsEnabled: Bool { (writeRegisters[1] & 0x02) != 0 }

    func advance(toInstructionCount instructionCount: UInt64) {
        currentInstructionCount = instructionCount
        moveHostInputIntoReceiver()
    }

    func moveHostInputIntoReceiver() {
        guard receiveQueue.isEmpty, currentInstructionCount >= nextCharacterInstructionCount else { return }
        hostInputLock.lock()
        if !hostInputQueue.isEmpty {
            receiveQueue.append(hostInputQueue.removeFirst())
            nextCharacterInstructionCount = currentInstructionCount + receiveCharacterInterval
        }
        hostInputLock.unlock()
        if !receiveQueue.isEmpty && receiveInterruptsEnabled { receiveInterruptPending = true }
    }

    func resetChannel() {
        writeRegisters = [UInt8](repeating: 0, count: 16)
        writeRegisterSevenPrime = 0x20
        registerPointer = 0
        receiveQueue.removeAll()
        transmitInterruptPending = false
        receiveInterruptPending = false
        externalStatusInterruptPending = false
    }
}

public final class SerialCommunicationsController: MemoryMappedDevice, TimedDevice {
    public let channelA = SerialChannel(channelName: "A")
    public let channelB = SerialChannel(channelName: "B")
    var masterInterruptEnable: Bool { (channelA.writeRegisters[9] & 0x08) != 0 }
    var interruptVector: UInt8 = 0
    /// Wired by the machine to the interrupt controller.
    public var interruptLineSetter: ((Bool) -> Void)?

    public init() {}

    public var isInterruptAsserted: Bool {
        guard masterInterruptEnable else { return false }
        return channelA.transmitInterruptPending || channelA.receiveInterruptPending || channelA.externalStatusInterruptPending
            || channelB.transmitInterruptPending || channelB.receiveInterruptPending || channelB.externalStatusInterruptPending
    }

    func updateInterruptLine() { interruptLineSetter?(isInterruptAsserted) }

    public func advanceEmulatedTime(toInstructionCount currentInstructionCount: UInt64) {
        channelA.advance(toInstructionCount: currentInstructionCount)
        channelB.advance(toInstructionCount: currentInstructionCount)
        updateInterruptLine()
    }

    // MARK: Registers

    public func readRegister(offset: UInt32, byteCount: Int) -> UInt64? {
        let channel = (offset & 0x8) != 0 ? channelA : channelB
        let isDataRegister = (offset & 0x4) != 0
        let value = isDataRegister ? readData(channel) : readControl(channel)
        updateInterruptLine()
        return UInt64(value)
    }

    public func writeRegister(offset: UInt32, byteCount: Int, value: UInt64) -> Bool {
        let channel = (offset & 0x8) != 0 ? channelA : channelB
        let byteValue = UInt8(truncatingIfNeeded: value)
        if (offset & 0x4) != 0 { writeData(channel, byteValue) } else { writeControl(channel, byteValue) }
        updateInterruptLine()
        return true
    }

    func readData(_ channel: SerialChannel) -> UInt8 {
        guard !channel.receiveQueue.isEmpty else { return 0 }
        let receivedByte = channel.receiveQueue.removeFirst()
        channel.receiveInterruptPending = false
        channel.moveHostInputIntoReceiver()
        return receivedByte
    }

    func writeData(_ channel: SerialChannel, _ byteValue: UInt8) {
        let localLoopbackEnabled = (channel.writeRegisters[14] & 0x10) != 0
        if localLoopbackEnabled {
            // WR14 D4: the transmitter output is wired to the receiver input.
            if (channel.writeRegisters[3] & 0x01) != 0 { channel.receiveQueue.append(byteValue) }
            if channel.receiveInterruptsEnabled { channel.receiveInterruptPending = true }
        } else {
            channel.transmittedByteHandler?(byteValue)
        }
        if channel.transmitInterruptsEnabled { channel.transmitInterruptPending = true }
    }

    func readControl(_ channel: SerialChannel) -> UInt8 {
        let selectedRegister = channel.registerPointer
        channel.registerPointer = 0
        if channel.extendedReadEnabled {
            // 85C30 extended read (WR7' D6): write registers read back.
            switch selectedRegister {
            case 4: return channel.writeRegisters[4]
            case 5: return channel.writeRegisters[5]
            case 9: return channel.writeRegisters[3]
            case 11: return channel.writeRegisters[10]
            case 14: return channel.writeRegisterSevenPrime
            default: break
            }
        }
        switch selectedRegister {
        case 0, 4:
            channel.moveHostInputIntoReceiver()
            let receiveCharacterAvailable: UInt8 = channel.receiveQueue.isEmpty ? 0 : 0x01
            let transmitBufferEmpty: UInt8 = 0x04
            let dataCarrierDetect: UInt8 = channel.carrierDetectProvider?() ?? true ? 0x08 : 0
            let clearToSend: UInt8 = 0x20
            return receiveCharacterAvailable | transmitBufferEmpty | dataCarrierDetect | clearToSend
        case 1, 5: return 0x01 // all sent, no errors
        case 2, 6:
            if channel === channelA { return interruptVector }
            return modifiedInterruptVector()
        case 3, 7:
            guard channel === channelA else { return 0 }
            var pendingBits: UInt8 = 0
            if channelB.externalStatusInterruptPending { pendingBits |= 0x01 }
            if channelB.transmitInterruptPending { pendingBits |= 0x02 }
            if channelB.receiveInterruptPending { pendingBits |= 0x04 }
            if channelA.externalStatusInterruptPending { pendingBits |= 0x08 }
            if channelA.transmitInterruptPending { pendingBits |= 0x10 }
            if channelA.receiveInterruptPending { pendingBits |= 0x20 }
            return pendingBits
        case 8: return readData(channel)
        case 10: return 0
        case 12: return channel.writeRegisters[12]
        case 13: return channel.writeRegisters[13]
        case 15: return channel.writeRegisters[15]
        default: return 0
        }
    }

    /// RR2 read through channel B: the vector with status in bits 3:1.
    func modifiedInterruptVector() -> UInt8 {
        var statusCode: UInt8 = 3 // no interrupt pending
        if channelA.receiveInterruptPending { statusCode = 6 }
        else if channelA.transmitInterruptPending { statusCode = 4 }
        else if channelA.externalStatusInterruptPending { statusCode = 5 }
        else if channelB.receiveInterruptPending { statusCode = 2 }
        else if channelB.transmitInterruptPending { statusCode = 0 }
        else if channelB.externalStatusInterruptPending { statusCode = 1 }
        return (interruptVector & 0xf1) | (statusCode << 1)
    }

    func writeControl(_ channel: SerialChannel, _ byteValue: UInt8) {
        let selectedRegister = channel.registerPointer
        channel.registerPointer = 0
        if selectedRegister == 0 {
            channel.registerPointer = Int(byteValue & 7)
            switch (byteValue >> 3) & 7 {
            case 1: channel.registerPointer |= 8                    // point high
            case 2: channel.externalStatusInterruptPending = false  // reset ext/status interrupts
            case 5: channel.transmitInterruptPending = false        // reset Tx interrupt pending
            default: break                                          // error reset, reset IUS: nothing latched
            }
            return
        }
        switch selectedRegister {
        case 2:
            interruptVector = byteValue
            channelA.writeRegisters[2] = byteValue
            channelB.writeRegisters[2] = byteValue
        case 9:
            channelA.writeRegisters[9] = byteValue
            channelB.writeRegisters[9] = byteValue
            switch byteValue >> 6 {
            case 1: channelB.resetChannel(); channelB.writeRegisters[9] = byteValue
            case 2: channelA.resetChannel(); channelA.writeRegisters[9] = byteValue
            case 3:
                channelA.resetChannel(); channelB.resetChannel()
                channelA.writeRegisters[9] = byteValue & 0x3f
                channelB.writeRegisters[9] = byteValue & 0x3f
            default: break
            }
        case 7 where (channel.writeRegisters[15] & 0x01) != 0:
            channel.writeRegisterSevenPrime = byteValue
        default:
            channel.writeRegisters[selectedRegister] = byteValue
            if selectedRegister == 1 {
                if !channel.transmitInterruptsEnabled { channel.transmitInterruptPending = false }
                if !channel.receiveInterruptsEnabled { channel.receiveInterruptPending = false }
                else if !channel.receiveQueue.isEmpty { channel.receiveInterruptPending = true }
            }
        }
    }
}

// MARK: Saved states

extension SerialChannel {
    func transferState(_ state: MachineState) {
        hostInputLock.lock(); defer { hostInputLock.unlock() }
        state("writeRegisters", &writeRegisters)
        state("writeRegisterSevenPrime", &writeRegisterSevenPrime)
        state("registerPointer", &registerPointer)
        state("receiveQueue", &receiveQueue)
        state("hostInputQueue", &hostInputQueue)
        state("currentInstructionCount", &currentInstructionCount)
        state("nextCharacterInstructionCount", &nextCharacterInstructionCount)
        state("transmitInterruptPending", &transmitInterruptPending)
        state("receiveInterruptPending", &receiveInterruptPending)
        state("externalStatusInterruptPending", &externalStatusInterruptPending)
    }
}

// MARK: Saved states

extension SerialCommunicationsController {
    func transferState(_ state: MachineState) {
        state("interruptVector", &interruptVector)
        state.group("channelA") { channelA.transferState(state) }
        state.group("channelB") { channelB.transferState(state) }
    }
}
