# XIRI

An SGI IRIS Indigo (IP20, R4000) emulator for macOS, written from scratch in Swift.

## What is emulated

| Part | File | State |
|---|---|---|
| MIPS R4000 CPU: MIPS III integer set, 64-bit registers, CP0, 48-entry TLB, exceptions, Count/Compare timer | `MIPSProcessor.swift`, `MIPSInstructionExecution.swift` | complete for 32-bit kernels |
| R4000 FPU (CP1), FR=0 and FR=1 register files | `MIPSFloatingPointUnit.swift` | arithmetic, conversions, compares; no FP exceptions |
| Physical map, bus errors on unclaimed loads | `PhysicalAddressSpace.swift` | done |
| MC memory controller (0x1fa00000) | `MemoryController.swift` | id, control, memory config, error latch, RPSS counter |
| INT2 interrupt controller + 8254 timer (0x1fb801c0) | `InterruptControllerAndIntervalTimer.swift` | done |
| HPC1.5 (0x1fb80000) | `HighPerformancePeripheralController.swift` | id/revision, aux register, serial EEPROM, DMA register storage |
| Two Z85C30 SCCs: serial ports and keyboard/mouse | `SerialCommunicationsController.swift` | polled and interrupt-driven I/O |
| DP8573A clock (0x1fb80e00) | `RealTimeClock.swift` | host time, NVRAM |
| ARCS firmware (built-in replacement for the boot PROM) | `AdvancedRISCComputingFirmware.swift` | SPB, component tree, memory map, environment, console |
| ELF32 / ECOFF loader | `ExecutableImageLoader.swift` | done |

Not yet emulated: WD33C93 SCSI and its HPC DMA, Seeq 8003 Ethernet, Hollywood audio and
the LG1/LG2 (Entry) and GR2 (Express) graphics boards. Without SCSI, IRIX cannot be
installed yet; the built-in firmware boots kernels straight from the host file system.

## Build and test

```sh
swift build -c release
swift test
```

## Run

Serial port 1 (the console) is attached to the terminal. Press Ctrl-] to quit.

```sh
# NetBSD/sgimips 9.3 installer kernel (BSD licensed, public download):
curl -LO https://archive.netbsd.org/pub/NetBSD-archive/NetBSD-9.3/sgimips/binary/kernel/netbsd-INSTALL32_IP2x.gz
gunzip netbsd-INSTALL32_IP2x.gz
.build/release/xiri --kernel netbsd-INSTALL32_IP2x
```

This boots to the `sysinst` installer menu (about 3 billion emulated instructions,
around 20 seconds on an Apple silicon Mac).

A real Indigo boot PROM dump can be started instead with `--prom ip20prom.bin`.
Options: `--memory <MB>`, `--arg <text>`, `--env NAME=VALUE`, `--instructions <n>`,
`--input <text>`, `--trace-bus`, `--trace-firmware`. See `xiri --help`.

## Time base

One emulated microsecond is 100 instructions (a 100 MHz R4000; Count ticks every
second instruction, the 8254 master clock is 1 MHz).

## Licence

MIT. See `NOTICE` for the documentation each part was written from.
