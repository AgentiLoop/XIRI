// EmptyGraphicsSlot.swift
// The graphics slot of an Indigo without a graphics board, as SGI sold it as
// a server. Accesses complete: the boot PROM looks for a board (0xbfc037ac in
// revision 005: 2 GR2, 1 LG1, 0 none) by reading the slot with no handler for
// a bus error, so "none" can only be found if nothing faults. That reads give
// zero is a model choice.

final class EmptyGraphicsSlot: MemoryMappedDevice {
    func readRegister(offset: UInt32, byteCount: Int) -> UInt64? { 0 }
    func writeRegister(offset: UInt32, byteCount: Int, value: UInt64) -> Bool { true }
}
