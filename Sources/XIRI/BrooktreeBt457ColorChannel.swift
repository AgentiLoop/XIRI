// BrooktreeBt457ColorChannel.swift
// Register model of one Brooktree Bt457 single-channel RAMDAC. The GR2 board
// carries three: red, green and blue. Storage only; no analog output yet.
// Port and control-register layout: Brooktree Bt457/Bt458 datasheet, and the
// GR2 register notes in techomancer/gr2 GR2.h and techomancer/iris iris-gr2
// (both BSD-3-Clause). Facts only, no code copied.
// Rejecting reserved addresses and zeroed power-on contents are model choices.

struct BrooktreeBt457ColorChannel: Codable {
    enum Port: UInt32 {
        case addressRegister = 0x00
        case paletteMemory = 0x04
        case controlRegister = 0x08
        case overlayPalette = 0x0c
    }

    /// Palette or overlay index, or the control register selected (4...7).
    private(set) var addressRegister: UInt8 = 0
    /// Pixel bits that reach the palette lookup; zero blanks the channel.
    private(set) var readMask: UInt8 = 0
    private(set) var blinkMask: UInt8 = 0
    /// Bit 7 selects 5:1 multiplexing, bit 6 enables the palette memory,
    /// bit 0 enables overlay colour zero.
    private(set) var commandRegister: UInt8 = 0
    private(set) var testRegister: UInt8 = 0
    private(set) var paletteMemory = [UInt8](repeating: 0, count: 256)
    private(set) var overlayPalette = [UInt8](repeating: 0, count: 4)

    /// Palette and overlay accesses advance the address register.
    mutating func read(port: Port) -> UInt8? {
        switch port {
        case .addressRegister:
            return addressRegister
        case .paletteMemory:
            defer { addressRegister &+= 1 }
            return paletteMemory[Int(addressRegister)]
        case .controlRegister:
            switch addressRegister {
            case 4: return readMask
            case 5: return blinkMask
            case 6: return commandRegister
            case 7: return testRegister
            default: return nil
            }
        case .overlayPalette:
            guard addressRegister < 4 else { return nil }
            defer { addressRegister &+= 1 }
            return overlayPalette[Int(addressRegister)]
        }
    }

    mutating func write(port: Port, value: UInt8) -> Bool {
        switch port {
        case .addressRegister:
            addressRegister = value
        case .paletteMemory:
            paletteMemory[Int(addressRegister)] = value
            addressRegister &+= 1
        case .controlRegister:
            switch addressRegister {
            case 4: readMask = value
            case 5: blinkMask = value
            case 6: commandRegister = value
            case 7: testRegister = value
            default: return false
            }
        case .overlayPalette:
            guard addressRegister < 4 else { return false }
            overlayPalette[Int(addressRegister)] = value
            addressRegister &+= 1
        }
        return true
    }
}
