@testable import XIRI

extension LightEntryGraphics {
    /// Reads one byte from the device behind a configuration port the way
    /// the boot PROM does: a go-window read starts the fetch, the set
    /// window (0x800 below) then returns the fetched byte.
    func fetchPort(_ goWindowOffset: UInt32) -> UInt64? {
        _ = readRegister(offset: goWindowOffset, byteCount: 4)
        return readRegister(offset: goWindowOffset - 0x800, byteCount: 4)
    }
}
