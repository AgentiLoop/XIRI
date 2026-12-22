# Post-flush acknowledgment gate (cycle 5)

## Status

**Host generator tested; guest deployment and execution NOT verified.**
This is a diagnostic transfer/hook preparation step, not passing animation
validation, a production renderer fix, or proof of GPU completion.

`make_frame_gate.py` accepts only the local InventorXt library with SHA-256
`25840ec372649d92efabf01a2edddb79db19324a2b5e95c89729911aba3887fd`.
It creates a new output exclusively and never overwrites its input. No vendor
library is included in the repository. Use only a disposable guest, a temporary
library directory and per-launch LD_LIBRARY_PATH.

The hook replaces the single-buffer redraw glFlush call sequence at file offset
0x203e8. The original local disassembly showed a virtual actualRedraw call,
followed by the single/double-buffer branch and glFlush on the single-buffer
path. The hook calls that same glFlush, writes XIRI_FRAME_FLUSHED to stderr,
opens `/tmp/xiri-frame-ack` for reading, and requires one byte `A` before returning.
The FIFO must be created with mkfifo before launch. Open/read/write/close failure
prints XIRI_FRAME_GATE_ERROR and returns; any such marker invalidates a run.
The existing two constructor flags are changed from 15 to 13 for single buffering.
The code and strings occupy checked zero padding in the executable load segment.

Important: **glFlush is not glFinish**. The hook marks command submission return,
not completion of all hardware work. Stable repeated captures and a confirmed
actual depth-24 drawable would still be required. The initial intention was a
completion gate; the implemented boundary is narrower. No claim of actual GPU
completion is supported by this step. This also does not control the animation
clock or guarantee consecutive quarter-turn poses after acknowledgment.

## Host verification

Generator self-test passed bounded patch-region checks and six rejected inputs:
wrong source digest, truncated input, wrong call-site bytes, occupied padding,
and either wrong constructor flag sequence. Release build succeeded and all
224 package tests passed at tool-local December 21, 2026 21:08:22.
Logs: `/tmp/xiri-cycle5-build.log`, `/tmp/xiri-cycle5-tests.log`.
Implementation commit: 89b26ec.

The local source library was extracted read-only from the disposable guest disk.
Generated host copy `/tmp/xiri-cycle5-gated.so` has SHA-256
`86e7f471685a79ec6fb7341912cee89352f832a8127b0132128552f2ef89764c`.
Local disassembly and symbol inspection used Homebrew llvm tools. Apple clang
listed no MIPS target; Homebrew clang did. Guest as/ld/dbx/perl were unavailable
in the queried path. These are environment observations, not prerequisites of
the generator.

## Deployment failure — preserve this distinction

Guest temporary files were reconstructed from read-only dd slices and short
serial commands. The first printf-based transfer failed: reading back through
the EFS reader showed 16 bytes rather than 20 for the hook, 2 rather than 4 for
each constructor word, and only 40 bytes for the larger payload. Do not use
these fragments. The transcript also contains an unmatched quote. No complete
library was verified and **no gated viewer was launched**.

A subsequent attempt switched to uudecode and per-command shell-prompt waits.
Disabling csh history expansion changed its prompt from `IRIS <number>#` to
`IRIS !#`; the first prompt matcher timed out despite the command completing.
The corrected matcher then timed out awaiting the first encoded-file command.
After three bounded transfer attempts, deployment stopped. The last command
may still be pending: inspect the serial log before retrying; do not blindly
append another full transfer batch. No emulator restart or process kill was used.

Existing headless host PID 51424 and session directory:
`/var/folders/9j/56n25wvx4ll3yq5s58tj83_80000gn/T/xiri-fragment-fixed.i2u_pzc2`.
Its `control.txt` and `run.log` preserve the commands and failures. Temporary guest
paths include `/tmp/xg*`, `/tmp/xiri-gate-lib`, `/tmp/xiri-frame-ack`.
The installed library and original disk images were not written. Existing
renderer source edits were not staged. No parity folders were supplied; previous
cycle metadata search identified none; no mirroring was performed.

## Next

First establish a reliable binary transfer with exact byte-for-byte verification
before loading the temporary library. Then verify markers, stable captures during
a blocked gate, and resumed redraw after one acknowledgment. A post-flush gate
alone cannot satisfy the stricter completion criterion or deterministic pose
ordering. Continuous animation, broader OpenGL, System Tour and buttonfly remain
unverified; the cycle-4 failed sequence remains unchanged.
