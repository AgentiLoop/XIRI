// SiliconGraphicsKeyboard.swift
// The SGI serial keyboard on the Indigo's keyboard/mouse SCC (0x1fb80d00,
// channel A, 600 baud). Keys report their key number when pressed and the
// number with bit 7 set when released. Asked for its configuration (control
// byte bit 4, "request config byte") it answers 0x6E followed by its DIP
// switch byte. Key numbers follow NetBSD's sgimips wskbdmap_sgi.c table.

import Foundation

public final class SiliconGraphicsKeyboard {
    public static let controlKeyNumber: UInt8 = 0x02
    public static let leftShiftKeyNumber: UInt8 = 0x05
    public static let releaseFlag: UInt8 = 0x80
    let serialChannel: SerialChannel
    public var dipSwitches: UInt8 = 0x00

    public init(serialChannel: SerialChannel) {
        self.serialChannel = serialChannel
    }

    /// Bytes the guest sends to the keyboard (beeps, lights, config requests).
    public func receiveControlByte(_ byte: UInt8) {
        let isControlByteA = (byte & 0x01) == 0
        let requestsConfiguration = (byte & 0x10) != 0
        if isControlByteA && requestsConfiguration {
            serialChannel.enqueueHostInput([0x6e, dipSwitches])
        }
    }

    public func pressAndRelease(keyNumber: UInt8, withShift: Bool = false, withControl: Bool = false) {
        var bytes: [UInt8] = []
        if withControl { bytes.append(SiliconGraphicsKeyboard.controlKeyNumber) }
        if withShift { bytes.append(SiliconGraphicsKeyboard.leftShiftKeyNumber) }
        bytes.append(keyNumber)
        bytes.append(keyNumber | SiliconGraphicsKeyboard.releaseFlag)
        if withShift { bytes.append(SiliconGraphicsKeyboard.leftShiftKeyNumber | SiliconGraphicsKeyboard.releaseFlag) }
        if withControl { bytes.append(SiliconGraphicsKeyboard.controlKeyNumber | SiliconGraphicsKeyboard.releaseFlag) }
        serialChannel.enqueueHostInput(bytes)
    }

    /// Whether the guest has taken every key so far.
    public var isIdle: Bool {
        serialChannel.hostInputLock.lock(); defer { serialChannel.hostInputLock.unlock() }
        return serialChannel.hostInputQueue.isEmpty
    }

    /// Types one ASCII character, using Shift or Control as needed. Returns false if unmappable.
    @discardableResult
    public func typeCharacter(_ character: UInt8) -> Bool {
        if character >= 1 && character <= 26 && character != 0x08 && character != 0x09 && character != 0x0a && character != 0x0d {
            guard let letter = SiliconGraphicsKeyboard.unshiftedKeyNumbers[character + 0x60] else { return false }
            pressAndRelease(keyNumber: letter, withControl: true)
            return true
        }
        if let keyNumber = SiliconGraphicsKeyboard.unshiftedKeyNumbers[character] {
            pressAndRelease(keyNumber: keyNumber)
            return true
        }
        if let keyNumber = SiliconGraphicsKeyboard.shiftedKeyNumbers[character] {
            pressAndRelease(keyNumber: keyNumber, withShift: true)
            return true
        }
        return false
    }

    public enum SpecialKey { case up, down, left, right, escape, functionKey(Int) }

    public func typeSpecialKey(_ key: SpecialKey) {
        switch key {
        case .up: pressAndRelease(keyNumber: 0x50)
        case .down: pressAndRelease(keyNumber: 0x49)
        case .left: pressAndRelease(keyNumber: 0x48)
        case .right: pressAndRelease(keyNumber: 0x4f)
        case .escape: pressAndRelease(keyNumber: 0x06)
        case .functionKey(let number) where (1...12).contains(number): pressAndRelease(keyNumber: UInt8(0x55 + number))
        case .functionKey: break
        }
    }

    static let unshiftedKeyNumbers: [UInt8: UInt8] = {
        var table: [UInt8: UInt8] = [:]
        let letters: [(Character, UInt8)] = [
            ("a", 0x0a), ("b", 0x23), ("c", 0x1b), ("d", 0x11), ("e", 0x10), ("f", 0x12), ("g", 0x19), ("h", 0x1a),
            ("i", 0x27), ("j", 0x21), ("k", 0x22), ("l", 0x29), ("m", 0x2b), ("n", 0x24), ("o", 0x28), ("p", 0x2f),
            ("q", 0x09), ("r", 0x17), ("s", 0x0b), ("t", 0x18), ("u", 0x20), ("v", 0x1c), ("w", 0x0f), ("x", 0x14),
            ("y", 0x1f), ("z", 0x13),
            ("1", 0x07), ("2", 0x0d), ("3", 0x0e), ("4", 0x15), ("5", 0x16), ("6", 0x1d), ("7", 0x1e), ("8", 0x25),
            ("9", 0x26), ("0", 0x2d), ("-", 0x2e), ("=", 0x35), ("[", 0x30), ("]", 0x37), (";", 0x2a), ("'", 0x31),
            (",", 0x2c), (".", 0x33), ("/", 0x34), ("`", 0x36), ("\\", 0x38), (" ", 0x52),
        ]
        for (character, keyNumber) in letters { table[character.asciiValue!] = keyNumber }
        table[0x0d] = 0x32; table[0x0a] = 0x32       // Return
        table[0x09] = 0x08                            // Tab
        table[0x08] = 0x3c; table[0x7f] = 0x3c        // Delete/backspace
        table[0x1b] = 0x06                            // Escape
        return table
    }()

    static let shiftedKeyNumbers: [UInt8: UInt8] = {
        var table: [UInt8: UInt8] = [:]
        let pairs: [(Character, Character)] = [
            ("!", "1"), ("@", "2"), ("#", "3"), ("$", "4"), ("%", "5"), ("^", "6"), ("&", "7"), ("*", "8"), ("(", "9"),
            (")", "0"), ("_", "-"), ("+", "="), ("{", "["), ("}", "]"), (":", ";"), ("\"", "'"), ("<", ","), (">", "."),
            ("?", "/"), ("~", "`"), ("|", "\\"),
        ]
        for (shifted, base) in pairs { table[shifted.asciiValue!] = unshiftedKeyNumbers[base.asciiValue!] }
        for letter in UInt8(ascii: "A")...UInt8(ascii: "Z") { table[letter] = unshiftedKeyNumbers[letter + 0x20] }
        return table
    }()
}

// MARK: Saved states

extension SiliconGraphicsKeyboard {
    func transferState(_ state: MachineState) {
        state("dipSwitches", &dipSwitches)
    }
}
