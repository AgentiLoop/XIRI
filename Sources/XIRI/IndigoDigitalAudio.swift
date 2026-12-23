// IndigoDigitalAudio.swift
// The Indigo's serial digital audio jacks: an AES3/IEC 958 receiver and a
// transmitter beside the converters on the audio DSP's port B. Samples share
// the DSP's serial port with the converters; what is here is the channel
// status, a block of 192 bits each way that names the format and the rate,
// and the four requests by which the chips ask the DSP for service on IRQB.
//
// Registers, as IRIX 5.3's hdsp.lod uses them (P:$D5EA, $E5ED, $EC5C):
//   3  the channel status byte just received
//   7  one bit for each request held back from IRQB; still seen in 8
//   8  read: requests, low while asserted; write $10 and bits: they are served
//      bit 0 a received block starts, 1 a received status byte is ready,
//      2 the transmitter takes four status bytes, 3 a sent block starts
//   11 the next status byte to send, 12 where it goes: 0 the status itself
// Four bytes are written after 12 is set; after 1 and 2 the program writes
// values to 11 at its start whose meaning is unknown; they are ignored.
//
// Model choices: a sent block takes the status written during the one before;
// request 2 comes every 32 frames; a byte not fetched before a block ends is
// lost. Parity, validity and user bits are not modelled. Not compared with a
// real Indigo.

/// A digital source connected to the input jack. Samples are 24 bits, signed.
public struct DigitalAudioSignal {
    public var sampleRate: Double
    /// The first four bytes of the channel status, bit 0 of each sent first.
    public var channelStatus: [UInt8]
    /// Called once a frame on the emulation thread.
    public var nextFrame: () -> SIMD2<Int32>

    public init(sampleRate: Double, channelStatus: [UInt8]? = nil, nextFrame: @escaping () -> SIMD2<Int32>) {
        self.sampleRate = sampleRate
        self.channelStatus = channelStatus ?? Self.consumerChannelStatus(sampleRate: sampleRate)
        self.nextFrame = nextFrame
    }

    /// IEC 958 for consumers: sound, copying permitted, and the rate.
    public static func consumerChannelStatus(sampleRate: Double) -> [UInt8] {
        [0x04, 0, 0, sampleRate == 44100 ? 0 : sampleRate == 48000 ? 2 : sampleRate == 32000 ? 3 : 1]
    }
}

struct DigitalAudioInterface: Codable {
    static let blockFrameCount = 192, framesPerStatusByte = 8

    private enum Request {
        static let receivedBlock: UInt32 = 1, receivedByte: UInt32 = 2, statusWanted: UInt32 = 4, sentBlock: UInt32 = 8
    }
    private var requests: UInt32 = 0
    private var heldBack: UInt32 = 0xf

    var interruptsProcessor: Bool { requests & ~heldBack != 0 }

    // Receiver.
    private var receivedByte: UInt8 = 0, receivedByteCount = 0
    // Transmitter.
    private var sentFrameCount = 0
    private var statusTarget: UInt32 = 0, statusWriteIndex = 0
    private var writtenStatus = [UInt8](repeating: 0, count: 4)
    private(set) var sentStatus = [UInt8](repeating: 0, count: 4)

    func read(register: Int) -> UInt32? {
        switch register {
        case 3: return UInt32(receivedByte)
        case 8: return ~requests & 0xf
        default: return nil
        }
    }

    mutating func write(register: Int, value: UInt32) {
        switch register {
        case 7: heldBack = value & 0xf
        case 8: if value & 0x10 != 0 { requests &= ~value }
        case 11:
            if statusTarget == 0, statusWriteIndex < 4 { writtenStatus[statusWriteIndex] = UInt8(value & 0xff) }
            statusWriteIndex += 1
        case 12: (statusTarget, statusWriteIndex) = (value & 0xff, 0)
        default: break
        }
    }

    mutating func startReceiver() { (receivedByteCount, receivedByte) = (0, 0) }

    /// The end of eight received frames. The last byte of a block gives way
    /// to the start of the next.
    mutating func receiveStatusByte(of status: [UInt8]) {
        receivedByteCount += 1
        if receivedByteCount == Self.blockFrameCount / Self.framesPerStatusByte {
            receivedByteCount = 0
            requests = requests & ~Request.receivedByte | Request.receivedBlock
        } else {
            receivedByte = receivedByteCount <= status.count ? status[receivedByteCount - 1] : 0
            requests |= Request.receivedByte
        }
    }

    mutating func transmitFrame() {
        if sentFrameCount == 0 { sentStatus = writtenStatus; requests |= Request.sentBlock }
        if sentFrameCount % 32 == 0 { requests |= Request.statusWanted }
        sentFrameCount = (sentFrameCount + 1) % Self.blockFrameCount
    }
}
