// MIPSProcessor.swift
// A MIPS R4000 processor (the CPU of the SGI Indigo IP20), running in the
// 32-bit addressing mode used by IRIX 4/5 and NetBSD on that machine.
// Registers are 64 bits wide, as the MIPS III instruction set requires.
//
// Written from the public MIPS R4000 Microprocessor User's Manual (Heinrich,
// MIPS Technologies, 2nd edition 1994): chapter 4 (memory management and the
// TLB), chapter 5 (CP0 and the exception model) and appendix A (instructions).

import Foundation

public enum MIPSExceptionCode: UInt32, Sendable {
    case interrupt = 0
    case translationModified = 1
    case translationMissOnLoad = 2
    case translationMissOnStore = 3
    case addressErrorOnLoad = 4
    case addressErrorOnStore = 5
    case instructionBusError = 6
    case dataBusError = 7
    case systemCall = 8
    case breakpoint = 9
    case reservedInstruction = 10
    case coprocessorUnusable = 11
    case arithmeticOverflow = 12
    case trap = 13
    case floatingPoint = 15
    case watch = 23
}

public struct MIPSException: Error {
    public var code: MIPSExceptionCode
    public var faultingVirtualAddress: UInt32? = nil
    /// True when no TLB entry matched; such misses use the refill vector.
    public var usesTranslationRefillVector: Bool = false
    public var coprocessorNumber: UInt32 = 0
}

/// One entry of the 48-entry joint TLB.
public struct TranslationLookasideEntry {
    public var pageMask: UInt32 = 0
    public var virtualPageNumberPairAndAddressSpace: UInt64 = 0  // EntryHi
    public var evenPageEntryLow: UInt64 = 0                       // EntryLo0
    public var oddPageEntryLow: UInt64 = 0                        // EntryLo1
    public var isGlobal: Bool = false
}

public final class MIPSProcessor {
    // MARK: Architectural state

    public let generalRegisters: UnsafeMutablePointer<UInt64>
    public var multiplyDivideHigh: UInt64 = 0
    public var multiplyDivideLow: UInt64 = 0
    public var programCounter: UInt32 = 0xbfc0_0000
    var nextProgramCounter: UInt32 = 0xbfc0_0004
    var nextInstructionIsInDelaySlot = false
    public internal(set) var currentInstructionAddress: UInt32 = 0
    var currentInstructionIsInDelaySlot = false
    var loadLinkedBit = false

    // CP0 (system control coprocessor)
    public var cp0Index: UInt32 = 0
    public var cp0EntryLow0: UInt64 = 0
    public var cp0EntryLow1: UInt64 = 0
    public var cp0Context: UInt64 = 0
    public var cp0PageMask: UInt32 = 0
    public var cp0Wired: UInt32 = 0
    public var cp0BadVirtualAddress: UInt64 = 0
    public var cp0Count: UInt32 = 0
    public var cp0EntryHigh: UInt64 = 0
    public var cp0Compare: UInt32 = 0
    public var cp0Status: UInt32 = 0x0040_0004   // BEV and ERL set at reset
    public var cp0Cause: UInt32 = 0
    public var cp0ExceptionProgramCounter: UInt64 = 0
    public var cp0ProcessorIdentification: UInt32 = 0x0000_0422  // R4000, revision 2.2
    public var cp0Configuration: UInt32
    public var cp0LoadLinkedAddress: UInt32 = 0
    public var cp0WatchLow: UInt32 = 0
    public var cp0WatchHigh: UInt32 = 0
    public var cp0ExtendedContext: UInt64 = 0
    public var cp0ErrorCorrection: UInt32 = 0
    public var cp0CacheError: UInt32 = 0
    public var cp0TagLow: UInt32 = 0
    public var cp0TagHigh: UInt32 = 0
    public var cp0ErrorExceptionProgramCounter: UInt64 = 0

    /// Secondary cache geometry, used only to answer cache tag probes.
    public static let secondaryCacheSizeInBytes: UInt32 = 1 << 20
    public static let secondaryCacheLineSizeInBytes: UInt32 = 128
    /// Tags explicitly written with Index Store Tag (cache line index -> TagLo).
    /// Lines never written report a valid tag, as if filled by earlier accesses.
    var secondaryCacheStoredTags: [UInt32: UInt32] = [:]

    public static let translationEntryCount = 48
    public var translationEntries = [TranslationLookasideEntry](repeating: TranslationLookasideEntry(), count: 48)

    // CP1 (floating point unit)
    public let floatingPointRegisters: UnsafeMutablePointer<UInt64>
    public var floatingPointControlStatus: UInt32 = 0
    public let floatingPointImplementationRevision: UInt32 = 0x0000_0500
    /// Where operands and results of one floating-point operation pass through
    /// memory, so that the Mac carries it out between clearing and reading its
    /// own exception flags (MIPSFloatingPointUnit.swift).
    let floatingPointHostDoubles: UnsafeMutablePointer<Double>
    let floatingPointHostSingles: UnsafeMutablePointer<Float>
    let floatingPointHostInteger: UnsafeMutablePointer<Int64>

    // MARK: Machine connections

    public let physicalAddressSpace: PhysicalAddressSpace
    /// Called for the reserved opcode 0x1F that the built-in firmware uses
    /// as its service-call instruction. Returns true when it handled the call.
    public var firmwareServiceCallHandler: ((MIPSProcessor, UInt32) -> Bool)?
    /// Total executed instructions; the machine's emulated time base.
    public internal(set) var executedInstructionCount: UInt64 = 0
    var countRegisterHalfCycleToggle = false

    // Translation cache: direct-mapped, keyed by virtual page, flushed on TLB writes.
    static let translationCacheSlotCount = 1024
    var translationCacheVirtualPageTags: UnsafeMutablePointer<UInt32>
    var translationCachePhysicalPageBases: UnsafeMutablePointer<UInt32>
    var translationCacheWritableFlags: UnsafeMutablePointer<Bool>
    /// The same for the fast loop (MIPSFastExecution.swift), with addresses of the host.
    let hostPages: UnsafeMutablePointer<HostPage>
    var idleLoop = IdleLoopDetector()
    /// Of the executed instructions, those the guest only waited with.
    public internal(set) var idleInstructionCount: UInt64 = 0
    /// Leaves out the fast loop, to compare it with.
    public var executesExactly = false

    public init(physicalAddressSpace: PhysicalAddressSpace) {
        self.physicalAddressSpace = physicalAddressSpace
        generalRegisters = UnsafeMutablePointer<UInt64>.allocate(capacity: 32)
        generalRegisters.initialize(repeating: 0, count: 32)
        floatingPointRegisters = UnsafeMutablePointer<UInt64>.allocate(capacity: 32)
        floatingPointRegisters.initialize(repeating: 0, count: 32)
        floatingPointHostDoubles = .allocate(capacity: 3)
        floatingPointHostDoubles.initialize(repeating: 0, count: 3)
        floatingPointHostSingles = .allocate(capacity: 3)
        floatingPointHostSingles.initialize(repeating: 0, count: 3)
        floatingPointHostInteger = .allocate(capacity: 1)
        floatingPointHostInteger.initialize(to: 0)
        translationCacheVirtualPageTags = .allocate(capacity: MIPSProcessor.translationCacheSlotCount)
        translationCacheVirtualPageTags.initialize(repeating: 0, count: MIPSProcessor.translationCacheSlotCount)
        translationCachePhysicalPageBases = .allocate(capacity: MIPSProcessor.translationCacheSlotCount)
        translationCachePhysicalPageBases.initialize(repeating: 0, count: MIPSProcessor.translationCacheSlotCount)
        translationCacheWritableFlags = .allocate(capacity: MIPSProcessor.translationCacheSlotCount)
        translationCacheWritableFlags.initialize(repeating: false, count: MIPSProcessor.translationCacheSlotCount)
        hostPages = .allocate(capacity: MIPSProcessor.hostPageCount)
        hostPages.initialize(repeating: HostPage(), count: MIPSProcessor.hostPageCount)
        // Config: K0 cacheable noncoherent, 16-byte lines, 8 KB I and D caches,
        // big-endian, system clock ratio 2.
        let kseg0Coherency: UInt32 = 3
        let dataCacheSizeCode: UInt32 = 1 << 6
        let instructionCacheSizeCode: UInt32 = 1 << 9
        let bigEndianFlag: UInt32 = 1 << 15
        // The Indigo's R4000SC has a 1 MB unified secondary cache with 128-byte
        // lines (SB = 3, SC = 0). IRIX for IP20 relies on finding it.
        let secondaryLineSize128: UInt32 = 3 << 22
        cp0Configuration = kseg0Coherency | dataCacheSizeCode | instructionCacheSizeCode | bigEndianFlag | secondaryLineSize128
        // Not weak: that would slow down every use of the processor. Its deinit ends this.
        physicalAddressSpace.memoryLayoutChangedHandler = { [unowned(unsafe) self] in flushTranslationCache() }
    }

    deinit {
        generalRegisters.deallocate()
        floatingPointRegisters.deallocate()
        floatingPointHostDoubles.deallocate()
        floatingPointHostSingles.deallocate()
        floatingPointHostInteger.deallocate()
        translationCacheVirtualPageTags.deallocate()
        translationCachePhysicalPageBases.deallocate()
        translationCacheWritableFlags.deallocate()
        hostPages.deallocate()
        physicalAddressSpace.memoryLayoutChangedHandler = nil
    }

    public func resetProcessor() {
        for registerIndex in 0..<32 { generalRegisters[registerIndex] = 0; floatingPointRegisters[registerIndex] = 0 }
        cp0Status = 0x0040_0004
        cp0Cause = 0
        cp0Wired = 0
        programCounter = 0xbfc0_0000
        nextProgramCounter = 0xbfc0_0004
        nextInstructionIsInDelaySlot = false
        flushTranslationCache()
    }

    /// Starts execution at `address` as if a jump had just completed.
    public func jump(to address: UInt32) {
        programCounter = address
        nextProgramCounter = address &+ 4
        nextInstructionIsInDelaySlot = false
    }

    // MARK: Helpers

    @inline(__always) static func signExtendWord(_ value: UInt32) -> UInt64 {
        UInt64(bitPattern: Int64(Int32(bitPattern: value)))
    }
    @inline(__always) static func signExtendLowWord(_ value: UInt64) -> UInt64 {
        UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: value)))
    }

    public func readGeneralRegister(_ index: Int) -> UInt64 { generalRegisters[index] }
    public func writeGeneralRegister(_ index: Int, _ value: UInt64) {
        if index != 0 { generalRegisters[index] = value }
    }

    // MARK: Interrupt lines

    /// Hardware interrupt lines 0...4 map to Cause.IP2...IP6. IP7 is the timer.
    public func setHardwareInterruptLine(_ lineIndex: Int, asserted: Bool) {
        let causeBit: UInt32 = 1 << UInt32(10 + lineIndex)
        if asserted { cp0Cause |= causeBit } else { cp0Cause &= ~causeBit }
    }

    var isInKernelMode: Bool {
        (cp0Status & 0x6) != 0 || (cp0Status & 0x18) == 0
    }
    var isInUserMode: Bool {
        (cp0Status & 0x6) == 0 && (cp0Status & 0x18) == 0x10
    }

    // MARK: Execution loop

    func executeSingleInstruction() {
        executedInstructionCount &+= 1
        countRegisterHalfCycleToggle.toggle()
        if countRegisterHalfCycleToggle {
            cp0Count &+= 1
            if cp0Count == cp0Compare { cp0Cause |= 0x8000 }
        }
        currentInstructionAddress = programCounter
        if recordsInstructionHistory { recordInstructionHistory() }
        currentInstructionIsInDelaySlot = nextInstructionIsInDelaySlot
        if (cp0Status & 0x7) == 1 && (cp0Status & cp0Cause & 0xff00) != 0 {
            enterException(MIPSException(code: .interrupt))
            return
        }
        do {
            let instructionWord = try fetchInstructionWord(programCounter)
            programCounter = nextProgramCounter
            nextProgramCounter = programCounter &+ 4
            nextInstructionIsInDelaySlot = false
            try executeInstruction(instructionWord)
        } catch {
            enterException(error)
        }
        generalRegisters[0] = 0
    }

    // MARK: Debug history

    /// When set, the last `instructionHistoryCapacity` program counters (and
    /// the stack pointer at each) are kept for post-mortem dumps.
    public var recordsInstructionHistory = false
    public static let instructionHistoryCapacity = 4096
    var instructionHistory = [(programCounter: UInt32, stackPointer: UInt32)](repeating: (0, 0), count: MIPSProcessor.instructionHistoryCapacity)
    var instructionHistoryNext = 0

    func recordInstructionHistory() {
        instructionHistory[instructionHistoryNext] = (currentInstructionAddress, UInt32(truncatingIfNeeded: generalRegisters[29]))
        instructionHistoryNext = (instructionHistoryNext + 1) % MIPSProcessor.instructionHistoryCapacity
    }

    /// Oldest first.
    public var recentInstructionHistory: [(programCounter: UInt32, stackPointer: UInt32)] {
        Array(instructionHistory[instructionHistoryNext...] + instructionHistory[..<instructionHistoryNext])
    }

    /// Called on every exception when set (debugging).
    public var exceptionObserver: ((MIPSProcessor, MIPSException) -> Void)?

    // MARK: Exceptions

    func enterException(_ exception: MIPSException) {
        exceptionObserver?(self, exception)
        let statusExceptionLevel: UInt32 = 0x2
        var vectorOffset: UInt32 = 0x180
        if (cp0Status & statusExceptionLevel) == 0 {
            if currentInstructionIsInDelaySlot {
                cp0ExceptionProgramCounter = MIPSProcessor.signExtendWord(currentInstructionAddress &- 4)
                cp0Cause |= 0x8000_0000
            } else {
                cp0ExceptionProgramCounter = MIPSProcessor.signExtendWord(currentInstructionAddress)
                cp0Cause &= ~0x8000_0000
            }
            if exception.usesTranslationRefillVector { vectorOffset = 0 }
        }
        cp0Cause = (cp0Cause & ~0x3000_007c) | (exception.code.rawValue << 2) | ((exception.coprocessorNumber & 3) << 28)
        if let faultingAddress = exception.faultingVirtualAddress {
            cp0BadVirtualAddress = MIPSProcessor.signExtendWord(faultingAddress)
            switch exception.code {
            case .translationMissOnLoad, .translationMissOnStore, .translationModified:
                let virtualPageNumberPair = UInt64(faultingAddress >> 13)
                cp0Context = (cp0Context & ~0x7f_fff0) | (virtualPageNumberPair << 4)
                cp0ExtendedContext = (cp0ExtendedContext & ~0x1_ffff_fff0) | (virtualPageNumberPair << 4)
                cp0EntryHigh = MIPSProcessor.signExtendWord(faultingAddress & 0xffff_e000) | (cp0EntryHigh & 0xff)
            default:
                break
            }
        }
        cp0Status |= statusExceptionLevel
        loadLinkedBit = false
        let vectorBase: UInt32 = (cp0Status & 0x0040_0000) != 0 ? 0xbfc0_0200 : 0x8000_0000
        jump(to: vectorBase &+ vectorOffset)
    }

    // MARK: Address translation

    func flushTranslationCache() {
        translationCacheVirtualPageTags.update(repeating: 0, count: MIPSProcessor.translationCacheSlotCount)
        flushHostPages()
    }

    /// Translates a virtual address to a physical one, raising the exceptions
    /// chapter 4 of the R4000 manual specifies.
    @inline(__always)
    func translateVirtualAddress(_ virtualAddress: UInt32, isStore: Bool, isInstructionFetch: Bool = false) throws(MIPSException) -> UInt32 {
        if virtualAddress >= 0x8000_0000 && virtualAddress < 0xc000_0000 {
            if isInUserMode || ((cp0Status & 0x18) == 0x08 && (cp0Status & 0x6) == 0) {
                throw MIPSException(code: isStore ? .addressErrorOnStore : .addressErrorOnLoad, faultingVirtualAddress: virtualAddress)
            }
            return virtualAddress & 0x1fff_ffff
        }
        let cacheSlot = Int((virtualAddress >> 12) & UInt32(MIPSProcessor.translationCacheSlotCount - 1))
        let cacheTag = (virtualAddress >> 12) &+ 1
        let mayUseTranslationCache = virtualAddress < 0x8000_0000 ? (cp0Status & 0x4) == 0 : isInKernelMode
        if mayUseTranslationCache && translationCacheVirtualPageTags[cacheSlot] == cacheTag && (!isStore || translationCacheWritableFlags[cacheSlot]) {
            return translationCachePhysicalPageBases[cacheSlot] | (virtualAddress & 0xfff)
        }
        return try translateThroughSegmentsAndTLB(virtualAddress, isStore: isStore, cacheSlot: cacheSlot, cacheTag: cacheTag)
    }

    func translateThroughSegmentsAndTLB(_ virtualAddress: UInt32, isStore: Bool, cacheSlot: Int, cacheTag: UInt32) throws(MIPSException) -> UInt32 {
        let addressErrorCode: MIPSExceptionCode = isStore ? .addressErrorOnStore : .addressErrorOnLoad
        if virtualAddress < 0x8000_0000 {
            if (cp0Status & 0x4) != 0 { return virtualAddress } // ERL: kuseg is unmapped
        } else if isInUserMode {
            throw MIPSException(code: addressErrorCode, faultingVirtualAddress: virtualAddress)
        } else if (cp0Status & 0x6) == 0 && (cp0Status & 0x18) == 0x08 {
            // Supervisor mode may only use suseg and sseg.
            if virtualAddress < 0xc000_0000 || virtualAddress >= 0xe000_0000 {
                throw MIPSException(code: addressErrorCode, faultingVirtualAddress: virtualAddress)
            }
        }
        let currentAddressSpaceIdentifier = UInt64(cp0EntryHigh & 0xff)
        for entryIndex in 0..<MIPSProcessor.translationEntryCount {
            let entry = translationEntries[entryIndex]
            let pageOffsetMask = UInt32(entry.pageMask) | 0x1fff
            let entryVirtualPair = UInt32(truncatingIfNeeded: entry.virtualPageNumberPairAndAddressSpace) & 0xffff_e000
            if (entryVirtualPair & ~pageOffsetMask) != (virtualAddress & ~pageOffsetMask) { continue }
            if !entry.isGlobal && (entry.virtualPageNumberPairAndAddressSpace & 0xff) != currentAddressSpaceIdentifier { continue }
            let pageSize = (pageOffsetMask + 1) >> 1
            let selectedEntryLow = (virtualAddress & pageSize) != 0 ? entry.oddPageEntryLow : entry.evenPageEntryLow
            if (selectedEntryLow & 0x2) == 0 {
                throw MIPSException(code: isStore ? .translationMissOnStore : .translationMissOnLoad, faultingVirtualAddress: virtualAddress)
            }
            let isDirty = (selectedEntryLow & 0x4) != 0
            if isStore && !isDirty {
                throw MIPSException(code: .translationModified, faultingVirtualAddress: virtualAddress)
            }
            let pageFrameNumber = UInt32(truncatingIfNeeded: (selectedEntryLow >> 6) & 0xff_ffff)
            let physicalAddress = (pageFrameNumber << 12) &+ (virtualAddress & (pageSize - 1))
            translationCacheVirtualPageTags[cacheSlot] = cacheTag
            translationCachePhysicalPageBases[cacheSlot] = physicalAddress & ~0xfff
            translationCacheWritableFlags[cacheSlot] = isDirty
            return physicalAddress
        }
        throw MIPSException(code: isStore ? .translationMissOnStore : .translationMissOnLoad, faultingVirtualAddress: virtualAddress, usesTranslationRefillVector: true)
    }

    // MARK: Memory access

    @inline(__always)
    func fetchInstructionWord(_ virtualAddress: UInt32) throws(MIPSException) -> UInt32 {
        if (virtualAddress & 3) != 0 {
            throw MIPSException(code: .addressErrorOnLoad, faultingVirtualAddress: virtualAddress)
        }
        let physicalAddress = try translateVirtualAddress(virtualAddress, isStore: false, isInstructionFetch: true)
        do {
            return try physicalAddressSpace.readWord(physicalAddress)
        } catch {
            throw MIPSException(code: .instructionBusError)
        }
    }

    @inline(__always)
    func loadWord(_ virtualAddress: UInt32) throws(MIPSException) -> UInt32 {
        if (virtualAddress & 3) != 0 { throw MIPSException(code: .addressErrorOnLoad, faultingVirtualAddress: virtualAddress) }
        let physicalAddress = try translateVirtualAddress(virtualAddress, isStore: false)
        do { return try physicalAddressSpace.readWord(physicalAddress) } catch { throw MIPSException(code: .dataBusError) }
    }

    @inline(__always)
    func loadHalfword(_ virtualAddress: UInt32) throws(MIPSException) -> UInt16 {
        if (virtualAddress & 1) != 0 { throw MIPSException(code: .addressErrorOnLoad, faultingVirtualAddress: virtualAddress) }
        let physicalAddress = try translateVirtualAddress(virtualAddress, isStore: false)
        do { return try physicalAddressSpace.readHalfword(physicalAddress) } catch { throw MIPSException(code: .dataBusError) }
    }

    @inline(__always)
    func loadByte(_ virtualAddress: UInt32) throws(MIPSException) -> UInt8 {
        let physicalAddress = try translateVirtualAddress(virtualAddress, isStore: false)
        do { return try physicalAddressSpace.readByte(physicalAddress) } catch { throw MIPSException(code: .dataBusError) }
    }

    @inline(__always)
    func loadDoubleword(_ virtualAddress: UInt32) throws(MIPSException) -> UInt64 {
        if (virtualAddress & 7) != 0 { throw MIPSException(code: .addressErrorOnLoad, faultingVirtualAddress: virtualAddress) }
        let physicalAddress = try translateVirtualAddress(virtualAddress, isStore: false)
        do { return try physicalAddressSpace.readDoubleword(physicalAddress) } catch { throw MIPSException(code: .dataBusError) }
    }

    @inline(__always)
    func storeWord(_ virtualAddress: UInt32, _ value: UInt32) throws(MIPSException) {
        if (virtualAddress & 3) != 0 { throw MIPSException(code: .addressErrorOnStore, faultingVirtualAddress: virtualAddress) }
        let physicalAddress = try translateVirtualAddress(virtualAddress, isStore: true)
        do { try physicalAddressSpace.writeWord(physicalAddress, value) } catch { throw MIPSException(code: .dataBusError) }
    }

    @inline(__always)
    func storeHalfword(_ virtualAddress: UInt32, _ value: UInt16) throws(MIPSException) {
        if (virtualAddress & 1) != 0 { throw MIPSException(code: .addressErrorOnStore, faultingVirtualAddress: virtualAddress) }
        let physicalAddress = try translateVirtualAddress(virtualAddress, isStore: true)
        do { try physicalAddressSpace.writeHalfword(physicalAddress, value) } catch { throw MIPSException(code: .dataBusError) }
    }

    @inline(__always)
    func storeByte(_ virtualAddress: UInt32, _ value: UInt8) throws(MIPSException) {
        let physicalAddress = try translateVirtualAddress(virtualAddress, isStore: true)
        do { try physicalAddressSpace.writeByte(physicalAddress, value) } catch { throw MIPSException(code: .dataBusError) }
    }

    @inline(__always)
    func storeDoubleword(_ virtualAddress: UInt32, _ value: UInt64) throws(MIPSException) {
        if (virtualAddress & 7) != 0 { throw MIPSException(code: .addressErrorOnStore, faultingVirtualAddress: virtualAddress) }
        let physicalAddress = try translateVirtualAddress(virtualAddress, isStore: true)
        do { try physicalAddressSpace.writeDoubleword(physicalAddress, value) } catch { throw MIPSException(code: .dataBusError) }
    }

    // MARK: Debugger-style access (no exceptions, used by firmware services)

    public func physicalAddressForDebugger(_ virtualAddress: UInt32) -> UInt32? {
        if virtualAddress >= 0x8000_0000 && virtualAddress < 0xc000_0000 { return virtualAddress & 0x1fff_ffff }
        let savedStatus = cp0Status
        cp0Status = (cp0Status & ~0x18) | 0x2  // look up as kernel
        defer { cp0Status = savedStatus }
        let cacheSlot = Int((virtualAddress >> 12) & UInt32(MIPSProcessor.translationCacheSlotCount - 1))
        return try? translateThroughSegmentsAndTLB(virtualAddress, isStore: false, cacheSlot: cacheSlot, cacheTag: (virtualAddress >> 12) &+ 1)
    }
}

// MARK: Saved states

extension MIPSProcessor {
    func transferState(_ state: MachineState) {
        state.memory("generalRegisters", generalRegisters, count: 32)
        state.memory("floatingPointRegisters", floatingPointRegisters, count: 32)
        for index in translationEntries.indices {
            state.group("translationEntries\(index)") { translationEntries[index].transferState(state) }
        }
        state("multiplyDivideHigh", &multiplyDivideHigh)
        state("multiplyDivideLow", &multiplyDivideLow)
        state("programCounter", &programCounter)
        state("nextProgramCounter", &nextProgramCounter)
        state("nextInstructionIsInDelaySlot", &nextInstructionIsInDelaySlot)
        state("currentInstructionIsInDelaySlot", &currentInstructionIsInDelaySlot)
        state("loadLinkedBit", &loadLinkedBit)
        state("currentInstructionAddress", &currentInstructionAddress)
        state("cp0Index", &cp0Index)
        state("cp0EntryLow0", &cp0EntryLow0)
        state("cp0EntryLow1", &cp0EntryLow1)
        state("cp0Context", &cp0Context)
        state("cp0PageMask", &cp0PageMask)
        state("cp0Wired", &cp0Wired)
        state("cp0BadVirtualAddress", &cp0BadVirtualAddress)
        state("cp0Count", &cp0Count)
        state("cp0EntryHigh", &cp0EntryHigh)
        state("cp0Compare", &cp0Compare)
        state("cp0Status", &cp0Status)
        state("cp0Cause", &cp0Cause)
        state("cp0ExceptionProgramCounter", &cp0ExceptionProgramCounter)
        state("cp0ProcessorIdentification", &cp0ProcessorIdentification)
        state("cp0Configuration", &cp0Configuration)
        state("cp0LoadLinkedAddress", &cp0LoadLinkedAddress)
        state("cp0WatchLow", &cp0WatchLow)
        state("cp0WatchHigh", &cp0WatchHigh)
        state("cp0ExtendedContext", &cp0ExtendedContext)
        state("cp0ErrorCorrection", &cp0ErrorCorrection)
        state("cp0CacheError", &cp0CacheError)
        state("cp0TagLow", &cp0TagLow)
        state("cp0TagHigh", &cp0TagHigh)
        state("cp0ErrorExceptionProgramCounter", &cp0ErrorExceptionProgramCounter)
        state("secondaryCacheStoredTags", &secondaryCacheStoredTags)
        state("floatingPointControlStatus", &floatingPointControlStatus)
        state("executedInstructionCount", &executedInstructionCount)
        state("countRegisterHalfCycleToggle", &countRegisterHalfCycleToggle)
        if state.isLoading { flushTranslationCache() }
    }
}

extension TranslationLookasideEntry {
    mutating func transferState(_ state: MachineState) {
        state("pageMask", &pageMask)
        state("virtualPageNumberPairAndAddressSpace", &virtualPageNumberPairAndAddressSpace)
        state("evenPageEntryLow", &evenPageEntryLow)
        state("oddPageEntryLow", &oddPageEntryLow)
        state("isGlobal", &isGlobal)
    }
}
