// SeeqEthernetController.swift
// The Indigo's Ethernet: a Seeq 80C03 data link controller (registers 0-7 at
// HPC offset 0x100 + n*4 + 3) and the HPC1.5's DMA channel for it (offsets
// 0x00-0x5f), which moves whole frames between descriptor rings and the chip.
//
// Chip registers: NetBSD's seeq8003reg.h. Channel registers: NetBSD's
// hpcreg.h and the BSD-3-Clause MAME src/mame/sgi/hpc1.cpp. Facts only. What
// the descriptor bits mean and when the channel stops was read from IRIX
// 5.3's driver, if_ec2.o. Not checked on Indigo hardware.
//
// A descriptor is three words: count and flags, buffer address, next one.
//   receive   word 0 bit 31: the channel may fill it; the count left over is
//             written back with the bit clear. Frames start two bytes into
//             the buffer; the chip's status byte follows the last one.
//             Word 1 bit 31: the last one, the channel stops after it.
//   transmit  word 0 bit 31: ends a frame; bit 15: interrupt after it.
//             Word 1 bit 31: the last one.
//
// Model choices: frames take their time at 10 Mbit/s and never collide; a
// frame that finds the receive channel stopped waits on the cable instead of
// overrunning the chip; the interrupt delay counter is not modelled.

import Foundation

/// What the Ethernet cable leads to. Frames have no preamble and no checksum.
public protocol EthernetLink: AnyObject {
    /// Called on the emulation thread, as is `receiveFrame`.
    func sendFrame(_ frame: [UInt8])
    /// The next frame that has arrived, if any.
    func receiveFrame() -> [UInt8]?
    /// What the other end of the cable remembers of the guest.
    func transferState(_ state: MachineState)
}
extension EthernetLink {
    public func transferState(_ state: MachineState) {}
}

public final class SeeqEthernetController: TimedDevice {
    /// Nil leaves the cable unplugged.
    public var link: EthernetLink?
    var interruptLineSetter: ((Bool) -> Void)?
    var mainMemoryReader: ((_ address: UInt32, _ byteCount: Int) -> [UInt8])?
    var mainMemoryWriter: ((_ bytes: [UInt8], _ address: UInt32) -> Void)?

    public private(set) var stationAddress = [UInt8](repeating: 0, count: 6)
    public private(set) var receiveCommand: UInt8 = 0
    public private(set) var transmitCommand: UInt8 = 0
    public private(set) var sentFrameCount: UInt64 = 0
    public private(set) var receivedFrameCount: UInt64 = 0

    static let statusOldNewFlag: UInt8 = 0x80
    static let noCarrierFlag: UInt8 = 0x02
    private static let goodTransmission: UInt8 = 0x08, goodReception: UInt8 = 0x30
    private var receiveStatus = statusOldNewFlag, transmitStatus = statusOldNewFlag
    private var multicastFilter = [UInt8](repeating: 0, count: 8)
    private var transmitControl: UInt8 = 0

    // MARK: Channel registers, by offset

    private var channelRegisters = [UInt32](repeating: 0, count: 0x60 / 4)
    private enum Channel {
        static let nextTransmit = 0x10, transmitCount = 0x14, currentTransmit = 0x20
        static let currentFrame = 0x24, previousFrame = 0x28
        static let transmitStatus = 0x34, receiveStatus = 0x38, control = 0x3c
        static let receiveCount = 0x48, nextReceive = 0x50, currentReceive = 0x54
        static let transmitActive: UInt32 = 0x40_0000, receiveActive: UInt32 = 0x4000
        static let reset: UInt32 = 1, interruptPending: UInt32 = 2, normalMode: UInt32 = 4, overflow: UInt32 = 8
    }
    /// Descriptors lie on any word: the boot PROM has them 20 bytes apart.
    private static let addressMask: UInt32 = 0x1fff_fffc, bufferMask: UInt32 = 0x0fff_ffff
    private static let largestFrame = 1518

    private subscript(_ offset: Int) -> UInt32 {
        get { channelRegisters[offset / 4] }
        set { channelRegisters[offset / 4] = newValue }
    }

    // MARK: Time

    private var currentInstructionCount: UInt64 = 0
    /// The frame on the cable, and the descriptor that ends it.
    private var transmission: (end: UInt64, lastDescriptor: UInt32)?
    private var cableBusyUntil: UInt64 = 0
    private var loopedBackFrames = [[UInt8]]()

    public init() {}

    /// Preamble, checksum and gap come on top; a byte takes 0.8 us.
    private static func duration(byteCount: Int) -> UInt64 {
        UInt64(max(byteCount, 60) + 24) * 8 * EmulatedTimeBase.processorInstructionsPerMicrosecond / 10
    }

    // MARK: Chip

    /// Bits 6...5 of the transmit command choose what registers 0-5 are when
    /// written.
    private var registerBank: Int { Int(transmitCommand >> 5) & 3 }

    func readRegister(index: Int) -> UInt8 {
        switch index {
        case 5: return link == nil ? Self.noCarrierFlag : 0
        case 6:
            defer { receiveStatus |= Self.statusOldNewFlag }
            return receiveStatus
        case 7:
            defer { transmitStatus |= Self.statusOldNewFlag }
            return transmitStatus
        default: return 0 // collision counters; reading 0 also tells an 80C03 from an 8003
        }
    }

    func writeRegister(index: Int, value: UInt8) {
        switch (index, registerBank) {
        case (6, _): receiveCommand = value
        case (7, _): transmitCommand = value
        case (0...5, 0): stationAddress[index] = value
        case (0...5, 1): multicastFilter[index] = value
        case (0...1, 2): multicastFilter[6 + index] = value
        case (3, 2): transmitControl = value
        default: break // frame gap and configuration
        }
    }

    private func accepts(_ frame: [UInt8]) -> Bool {
        switch receiveCommand >> 6 {
        case 0: return false
        case 1: return true
        case let mode:
            if frame[0] & 1 == 0 { return frame.starts(with: stationAddress) }
            if frame[0..<6].allSatisfy({ $0 == 0xff }) { return true }
            guard mode == 3 else { return false }
            guard transmitControl & 0x08 != 0 else { return true }
            let hash = Int(Self.addressHash(frame[0..<6]))
            return multicastFilter[hash >> 3] & (1 << (hash & 7)) != 0
        }
    }

    /// The upper six bits of the address' Ethernet checksum.
    static func addressHash(_ address: ArraySlice<UInt8>) -> UInt32 {
        var remainder = UInt32.max
        for byte in address {
            remainder ^= UInt32(byte)
            for _ in 0..<8 { remainder = remainder >> 1 ^ (remainder & 1 != 0 ? 0xedb8_8320 : 0) }
        }
        return remainder >> 26
    }

    // MARK: Channel

    func readChannelRegister(offset: UInt32) -> UInt32 { self[Int(offset & ~3)] }

    func writeChannelRegister(offset: UInt32, value: UInt32) {
        let offset = Int(offset & ~3)
        switch offset {
        case Channel.transmitStatus:
            self[offset] = self[offset] & 0xbf_0000 | value & Channel.transmitActive
            if value & Channel.transmitActive != 0 { startTransmission() } else { transmission = nil }
        case Channel.receiveStatus:
            self[offset] = self[offset] & 0xbf00 | value & Channel.receiveActive
        case Channel.control:
            var control = self[offset] & (Channel.interruptPending | Channel.overflow)
            // Both conditions are cleared by writing their bits.
            control &= ~(value & (Channel.interruptPending | Channel.overflow))
            self[offset] = control | value & (Channel.reset | Channel.normalMode)
            if value & Channel.reset != 0 { reset() }
            updateInterrupt()
        default:
            self[offset] = value
        }
    }

    private func reset() {
        receiveCommand = 0; transmitCommand = 0; transmitControl = 0
        receiveStatus = Self.statusOldNewFlag; transmitStatus = Self.statusOldNewFlag
        self[Channel.transmitStatus] = 0; self[Channel.receiveStatus] = 0
        transmission = nil
        loopedBackFrames.removeAll()
        self[Channel.control] &= ~Channel.interruptPending
    }

    private func updateInterrupt() {
        interruptLineSetter?(self[Channel.control] & Channel.interruptPending != 0)
    }

    private func requestInterrupt() {
        self[Channel.control] |= Channel.interruptPending
        updateInterrupt()
    }

    private func descriptor(at address: UInt32) -> (count: UInt32, buffer: UInt32, next: UInt32) {
        let bytes = mainMemoryReader?(address & Self.addressMask, 12) ?? []
        guard bytes.count == 12 else { return (0, 0x8000_0000, 0) }
        func word(_ index: Int) -> UInt32 { bytes[index * 4..<index * 4 + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        return (word(0), word(1), word(2))
    }

    // MARK: Transmitting

    private func startTransmission() {
        guard transmission == nil else { return }
        var address = self[Channel.nextTransmit], frame = [UInt8]()
        // Where the frame begins stays readable after its end: the boot PROM
        // frees what it has sent up to there.
        self[Channel.previousFrame] = self[Channel.currentFrame]
        self[Channel.currentFrame] = address
        self[Channel.currentTransmit] = address
        // A ring has 256 descriptors; more in one frame is a loop.
        for _ in 0..<256 {
            let entry = descriptor(at: address)
            frame += mainMemoryReader?(entry.buffer & Self.bufferMask, Int(entry.count & 0x1fff)) ?? []
            if entry.count & 0x8000_0000 != 0 || entry.buffer & 0x8000_0000 != 0 { break }
            address = entry.next
        }
        let end = max(cableBusyUntil, currentInstructionCount) + Self.duration(byteCount: frame.count)
        cableBusyUntil = end
        transmission = (end, address)
        guard frame.count >= 14, frame.count <= Self.largestFrame else { return }
        sentFrameCount += 1
        if self[Channel.control] & Channel.normalMode == 0 {
            loopedBackFrames.append(frame)
        } else {
            link?.sendFrame(frame)
        }
    }

    private func finishTransmission(lastDescriptor: UInt32) {
        transmission = nil
        // The driver may have added frames while this one was on its way, so
        // the flags are looked at now.
        let entry = descriptor(at: lastDescriptor)
        transmitStatus = Self.goodTransmission
        self[Channel.transmitStatus] = self[Channel.transmitStatus] & Channel.transmitActive | UInt32(transmitStatus) << 16
        self[Channel.transmitCount] = entry.count
        self[Channel.currentTransmit] = lastDescriptor
        // The channel starts again from here, stopped or not. IRIX's driver
        // sets the register before each start, the boot PROM's only once.
        self[Channel.nextTransmit] = entry.next
        let interrupts = entry.count & 0x8000 != 0 && transmitCommand & Self.goodTransmission != 0
        if interrupts || entry.buffer & 0x8000_0000 != 0 {
            self[Channel.transmitStatus] &= ~Channel.transmitActive
            if interrupts { requestInterrupt() }
            return
        }
        startTransmission()
    }

    // MARK: Receiving

    private func receiveNextFrame() {
        guard let frame = loopedBackFrames.isEmpty ? link?.receiveFrame() : loopedBackFrames.removeFirst() else { return }
        guard frame.count >= 14, frame.count <= Self.largestFrame, accepts(frame) else { return }
        let address = self[Channel.nextReceive]
        let entry = descriptor(at: address)
        self[Channel.currentReceive] = address
        self[Channel.nextReceive] = entry.next
        // A short frame is padded by its sender, which here is this side.
        let padded = frame + [UInt8](repeating: 0, count: max(0, 60 - frame.count))
        let room = Int(entry.count & 0x1fff)
        guard entry.count & 0x8000_0000 != 0, room >= padded.count + 3 else {
            self[Channel.receiveStatus] &= ~Channel.receiveActive
            self[Channel.control] |= Channel.overflow
            requestInterrupt()
            return
        }
        receivedFrameCount += 1
        receiveStatus = Self.goodReception
        mainMemoryWriter?(padded + [receiveStatus], entry.buffer & Self.bufferMask + 2)
        let left = entry.count & 0x7fff_e000 | UInt32(room - padded.count - 3)
        mainMemoryWriter?((0..<4).map { UInt8(truncatingIfNeeded: left >> (24 - 8 * $0)) }, address & Self.addressMask)
        self[Channel.receiveCount] = left
        var status = self[Channel.receiveStatus] & Channel.receiveActive | UInt32(receiveStatus) << 8
        if entry.buffer & 0x8000_0000 != 0 { status &= ~Channel.receiveActive }
        self[Channel.receiveStatus] = status
        cableBusyUntil = max(cableBusyUntil, currentInstructionCount) + Self.duration(byteCount: padded.count)
        if receiveCommand & Self.goodReception != 0 { requestInterrupt() }
    }

    // Board state for `--dump-state`.
    public var diagnosticSummary: String {
        let address = stationAddress.map { String(format: "%02x", $0) }.joined(separator: ":")
        return "ethernet: \(address) \(link == nil ? "unplugged" : "connected"), frames sent \(sentFrameCount) received \(receivedFrameCount)\n"
    }

    public func advanceEmulatedTime(toInstructionCount instructionCount: UInt64) {
        currentInstructionCount = instructionCount
        if let transmission, instructionCount >= transmission.end {
            finishTransmission(lastDescriptor: transmission.lastDescriptor)
        }
        if self[Channel.receiveStatus] & Channel.receiveActive != 0, instructionCount >= cableBusyUntil { receiveNextFrame() }
    }
}

// MARK: Saved states

extension SeeqEthernetController {
    func transferState(_ state: MachineState) {
        state("stationAddress", &stationAddress)
        state("receiveCommand", &receiveCommand)
        state("transmitCommand", &transmitCommand)
        state("sentFrameCount", &sentFrameCount)
        state("receivedFrameCount", &receivedFrameCount)
        state("receiveStatus", &receiveStatus)
        state("transmitStatus", &transmitStatus)
        state("multicastFilter", &multicastFilter)
        state("transmitControl", &transmitControl)
        state("channelRegisters", &channelRegisters)
        state("currentInstructionCount", &currentInstructionCount)
        state("cableBusyUntil", &cableBusyUntil)
        state("loopedBackFrames", &loopedBackFrames)
        var sending = transmission.map { [$0.end, UInt64($0.lastDescriptor)] } ?? []
        state("transmission", &sending)
        if state.isLoading { transmission = sending.count == 2 ? (sending[0], UInt32(truncatingIfNeeded: sending[1])) : nil }
    }
}
