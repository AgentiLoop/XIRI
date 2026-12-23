// BootPROMSettings.swift — the setting of the IP20 boot PROM that says where
// its console is, in the 256 bytes of the NVRAM. Places as in
// DisklessFileTree.nonvolatileMemory.

import Foundation

public enum BootPROMSettings {
    private static let consolePlace = 0x02
    private static let graphicsScreen = UInt8(ascii: "g"), serialPort = UInt8(ascii: "d")

    /// Nil if the PROM would not accept the memory and set it up anew.
    public static func usesSerialConsole(_ memory: [UInt8]) -> Bool? {
        guard memory.count == 256, memory[0] == DisklessFileTree.checksum(ofNonvolatileMemory: memory) else { return nil }
        return memory[consolePlace] == serialPort
    }

    /// The same settings with the console on serial port 1 or the graphics screen.
    public static func settingConsole(toSerialPort: Bool, in memory: [UInt8]) -> [UInt8] {
        var memory = memory
        memory[consolePlace] = toSerialPort ? serialPort : graphicsScreen
        memory[0] = DisklessFileTree.checksum(ofNonvolatileMemory: memory)
        return memory
    }

    /// A new machine that starts from its disk, the console on serial port 1.
    /// By itself the PROM chooses the graphics screen even without a board,
    /// and then waits at its menu.
    public static var withSerialConsole: [UInt8] {
        var memory = DisklessFileTree.nonvolatileMemory(hasGraphics: false, guestAddress: IPv4Address(192, 0, 2, 1))
        memory.replaceSubrange(0x04..<0x74, with: [UInt8](repeating: 0, count: 0x70))
        memory[0x79] = UInt8(ascii: "0")
        return settingConsole(toSerialPort: true, in: memory)
    }
}
