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
| WD33C93A SCSI controller + HPC SCSI DMA | `WesternDigitalSCSIController.swift` | phase-by-phase and select-and-transfer, PIO and DMA |
| SCSI disk and CD-ROM targets on image files | `SCSIStorageDevice.swift` | SCSI-2 command set, 512/2048-byte CD blocks |

Not yet emulated: Seeq 8003 Ethernet, Hollywood audio and the LG1/LG2 (Entry) and GR2
(Express) graphics boards. The built-in firmware boots kernels straight from the host file
system; booting from disk or CD (IRIX `sash`) needs a real IP20 PROM image (`--prom`).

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
around 20 seconds on an Apple silicon Mac). Add `--disk disk.img` (created with
`mkfile -n 1g disk.img`) and the kernel finds `sd0` on the WD33C93 bus; `--cdrom
image.iso` attaches a CD-ROM at SCSI ID 4.

`--when '<console text>=<keys>'` types keys once the console has printed some text, for
unattended runs; `\n` stands for Return.

### Real boot PROM

A real IP20 boot PROM image runs its power-on diagnostics and reaches the System
Maintenance Menu on serial port 1:

```sh
.build/release/xiri --prom indigo_r4400/ip20prom.070-8116-005.bin --nvram images/nvram.bin --disk disk.img
```

Dumps with byte-reversed 32-bit words are detected and corrected. `--nvram` keeps the
PROM's settings (93CS56 EEPROM) between runs. PROM images are not part of this repository.
Options: `--memory <MB>`, `--arg <text>`, `--env NAME=VALUE`, `--instructions <n>`,
`--input <text>`, `--trace-bus`, `--trace-firmware`. See `xiri --help`.

`--nvram` preserves existing EEPROM bytes, including the Ethernet identity.
New EEPROMs start with the emulated identity `08:00:69:12:34:56` at bytes
250–255; loaded images are not silently repaired. An older image with an
invalid identity can leave the PROM's `eaddr` environment variable absent.
In the tested IRIX 5.3 CD boot this caused a null-pointer exception at
`0x88006634`. Back up old NVRAM before repairing its identity. This removes
that boot blocker; a complete IRIX installation is not yet verified.

### Verified IRIX 5.3 installer checkpoint

On December 20, 2026, the real IP20 PROM and the local IRIX 5.3 CD image
reached the graphical miniroot setup prompt. At 12 billion instructions,
PC `0x8801daec` was an input wait, not evidence of a hung boot: typing `yes`
advanced to the filesystem confirmation prompt. On a copy of the test disk,
confirming `y` created an EFS filesystem, mounted it at `/root`, and reached
the **Inst Main Menu** and `Inst>` prompt by 24 billion instructions.
Screenshot text was checked using macOS Vision OCR.

The test used the existing labeled disk and repaired NVRAM, with keyboard
input scheduled at 2600 million instructions (space), 3200 (`2`), 4000 and
5000 (Return), 12000 (`yes` and Return), and 13000 (`y` and Return).
These timings are specific to that setup; inspect the prompts before sending
filesystem-creation responses. Formatting destroys the selected guest partition;
use a disposable copy of the disk image.

`--dump-state` reports CPU registers, active TLB entries, interrupt masks and
timer configuration at shutdown. Combine it with `--screenshot` to distinguish
an idle kernel waiting for input from a boot failure.

A full installation and installed-system boot remain unverified. The CPU-speed
warning persists, and the guest clock showed a 1920 date during this test.

## Time base

One emulated microsecond is 100 instructions (a 100 MHz R4000; Count ticks every
second instruction, the 8254 master clock is 1 MHz).

## Licence

MIT. See `NOTICE` for the documentation each part was written from.
