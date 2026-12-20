// SeeqEthernetController.swift
// The Seeq 8003 Ethernet data link controller on the Indigo's HPC1.5
// (registers 0-7 at HPC offset 0x100 + n*4 + 3). Register meanings follow
// the Seeq 8003 data sheet as summarised in NetBSD's seeq8003reg.h: 0-5
// station address (write) / collision counters (read), 6 receive command /
// status, 7 transmit command / status. No network is attached: the cable
// reports no carrier and nothing is ever received or sent.

import Foundation

public final class SeeqEthernetController {
    public private(set) var stationAddress = [UInt8](repeating: 0, count: 6)
    public private(set) var receiveCommand: UInt8 = 0
    public private(set) var transmitCommand: UInt8 = 0
    static let statusOldNewFlag: UInt8 = 0x80
    static let noCarrierFlag: UInt8 = 0x02

    public init() {}

    func readRegister(index: Int) -> UInt8 {
        switch index {
        case 5: return SeeqEthernetController.noCarrierFlag
        case 6, 7: return SeeqEthernetController.statusOldNewFlag
        default: return 0 // collision counters
        }
    }

    func writeRegister(index: Int, value: UInt8) {
        switch index {
        case 0...5: stationAddress[index] = value
        case 6: receiveCommand = value
        case 7: transmitCommand = value
        default: break
        }
    }
}
