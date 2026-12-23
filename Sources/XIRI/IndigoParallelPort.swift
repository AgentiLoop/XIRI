// IndigoParallelPort.swift
// The Indigo's Centronics port, a DMA channel of the HPC1.5, and the printer
// connected to it. Offsets from physical 0x1fb80000:
//   0xa8  byte count            0xac  current buffer
//   0xb0  next descriptor       0xb4  control
//   0xb8, 0xbc  DMA FIFO        0x135 printer status in, reset and direction out
// A descriptor is three words like the SCSI channel's: byte count (13 bits),
// buffer address (bit 31: the last one), next descriptor. Names and bits:
// IRIX 5.3's sys/IP20.h and sys/plp.h; behaviour from what its driver hpcplp
// does with them. Not compared with a real Indigo.

import Foundation

public final class IndigoParallelPort: TimedDevice {
    private static let reset: UInt32 = 0x01, interrupt: UInt32 = 0x02, towardsMemory: UInt32 = 0x10
    private static let flush: UInt32 = 0x40, start: UInt32 = 0x80

    var byteCount: UInt32 = 0
    var currentBuffer: UInt32 = 0
    var nextDescriptor: UInt32 = 0
    var control: UInt32 = 0
    var interruptPending = false
    /// Bit 0 is low while the printer is told to reset (INPUT PRIME).
    var statusOutput: UInt8 = 3
    var currentDescriptorIsLast = false
    /// When the printer has taken the bytes of the current descriptor.
    var descriptorEndsAtInstruction: UInt64?
    var currentInstructionCount: UInt64 = 0

    /// None: the cable is unplugged.
    public var printer: IndigoPrinter? = IndigoPrinter()
    var mainMemoryReader: ((_ address: UInt32, _ byteCount: Int) -> [UInt8])?
    var interruptLineSetter: ((Bool) -> Void)?

    // MARK: Registers

    func readRegister(offset: UInt32) -> UInt32 {
        switch offset {
        case 0xa8: return byteCount
        case 0xac: return currentBuffer
        case 0xb0: return nextDescriptor
        case 0xb4: return control | (interruptPending ? Self.interrupt : 0)
        default: return 0   // The FIFO never keeps anything.
        }
    }

    func writeRegister(offset: UInt32, value: UInt32) {
        switch offset {
        case 0xa8: byteCount = value
        case 0xac: currentBuffer = value
        case 0xb0: nextDescriptor = value & 0x0fff_ffff
        case 0xb4: writeControl(value)
        default: break
        }
    }

    /// FAULT is active low: 1 all is well, 2 out of ink, 4 out of paper, 8 on line.
    func readStatus() -> UInt8 { printer == nil ? 0 : 0x09 }

    func writeStatus(_ value: UInt8) {
        if statusOutput & 1 != 0, value & 1 == 0 { printer?.reset() }
        statusOutput = value
    }

    private func writeControl(_ value: UInt32) {
        let wasRunning = control & Self.start != 0
        // IRIX's driver stops the idle channel when the last program closes
        // the port: no printer could see that, but it is the end of a job.
        if !wasRunning, !interruptPending, value & (Self.start | Self.reset | Self.flush | Self.towardsMemory) == 0 { printer?.finishDocument() }
        control = value & ~Self.interrupt
        if value & (Self.interrupt | Self.reset) != 0 { setInterrupt(false) }
        if value & (Self.reset | Self.flush) != 0 { control &= ~Self.start }
        if control & Self.start == 0 {
            descriptorEndsAtInstruction = nil
        } else if !wasRunning, control & Self.towardsMemory == 0 {
            fetchDescriptor()
        }
        // A printer that is read from has nothing to say; the driver's timer ends that.
    }

    private func setInterrupt(_ pending: Bool) {
        interruptPending = pending
        interruptLineSetter?(pending)
    }

    // MARK: Transfer

    private func fetchDescriptor() {
        guard let words = mainMemoryReader?(nextDescriptor, 12), words.count == 12 else { return }
        func word(_ index: Int) -> UInt32 { words[index * 4..<index * 4 + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        byteCount = word(0) & 0x1fff
        currentBuffer = word(1) & 0x0fff_ffff
        currentDescriptorIsLast = word(1) & 0x8000_0000 != 0
        nextDescriptor = word(2) & 0x0fff_ffff
        // The strobe's cycle in ticks of 30 ns is the time of a byte.
        let ticks = UInt64(max(34, control >> 24 & 0x7f))
        descriptorEndsAtInstruction = currentInstructionCount
            + max(1, UInt64(byteCount)) * ticks * 30 * EmulatedTimeBase.processorInstructionsPerMicrosecond / 1000
    }

    public func advanceEmulatedTime(toInstructionCount currentInstructionCount: UInt64) {
        self.currentInstructionCount = currentInstructionCount
        // Without a printer nobody acknowledges a byte: the guest waits for one.
        guard let printer else { return }
        if let end = descriptorEndsAtInstruction, currentInstructionCount >= end {
            descriptorEndsAtInstruction = nil
            printer.receive(mainMemoryReader?(currentBuffer, Int(byteCount)) ?? [], atInstruction: currentInstructionCount)
            currentBuffer += byteCount
            byteCount = 0
            if currentDescriptorIsLast {
                control &= ~Self.start
                setInterrupt(true)
            } else {
                fetchDescriptor()
            }
        }
        printer.advanceEmulatedTime(toInstructionCount: currentInstructionCount)
    }

    /// As after power-on, for a machine saved before there was a port.
    func powerOnReset() {
        writeControl(Self.reset)
        (control, byteCount, currentBuffer, nextDescriptor, statusOutput) = (0, 0, 0, 0, 3)
        printer?.reset()
    }
}

/// Collects what the guest prints and hands over whole documents.
public final class IndigoPrinter: TimedDevice {
    /// A document ends when the guest closes the port, with control-D if it
    /// is PostScript, or when nothing has come for this long.
    static let quietInstructions = 10 * EmulatedTimeBase.processorClockHertz
    static let largestDocument = 256 << 20

    var receivedBytes = [UInt8]()
    var lastByteAtInstruction: UInt64 = 0
    /// On the emulation thread.
    public var documentHandler: (([UInt8]) -> Void)?

    public init() {}

    public static func isPostScript(_ bytes: [UInt8]) -> Bool { bytes.starts(with: Array("%!".utf8)) }

    func receive(_ bytes: [UInt8], atInstruction instruction: UInt64) {
        lastByteAtInstruction = instruction
        for byte in bytes {
            if byte == 0x04 {
                // One in front of a document only ends an earlier one.
                if receivedBytes.isEmpty { continue }
                if Self.isPostScript(receivedBytes) { finishDocument(); continue }
            }
            receivedBytes.append(byte)
        }
        if receivedBytes.count > Self.largestDocument { finishDocument() }
    }

    func reset() { receivedBytes = [] }

    /// Hands over what has come so far.
    public func finishDocument() {
        guard !receivedBytes.isEmpty else { return }
        let document = receivedBytes
        receivedBytes = []
        documentHandler?(document)
    }

    public func advanceEmulatedTime(toInstructionCount currentInstructionCount: UInt64) {
        if !receivedBytes.isEmpty, currentInstructionCount >= lastByteAtInstruction + Self.quietInstructions { finishDocument() }
    }
}

// MARK: Saved states

extension IndigoParallelPort {
    func transferState(_ state: MachineState) {
        state("byteCount", &byteCount)
        state("currentBuffer", &currentBuffer)
        state("nextDescriptor", &nextDescriptor)
        state("control", &control)
        state("interruptPending", &interruptPending)
        state("statusOutput", &statusOutput)
        state("currentDescriptorIsLast", &currentDescriptorIsLast)
        state("descriptorEndsAtInstruction", &descriptorEndsAtInstruction)
        state("currentInstructionCount", &currentInstructionCount)
    }
}

extension IndigoPrinter {
    func transferState(_ state: MachineState) {
        state("receivedBytes", &receivedBytes)
        state("lastByteAtInstruction", &lastByteAtInstruction)
    }
}
