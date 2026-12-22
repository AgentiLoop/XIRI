# Post-flush acknowledgment gate (cycle 5)

## Status

**Host generator tested; cycle-6 guest transfer verified; hook execution NOT verified.**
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

## Cycle 6 — binary transfer verified

The cycle-5 failure above is historical. **Guest library transfer is now
verified; hook execution remains unverified.** No gated viewer was launched.

`serial_transfer.py` uses binary log streams with byte offsets, unique
acknowledgment lines carrying csh `$status`, a bounded timeout, and serial lines
limited to 240 bytes. Echoed commands are not accepted as acknowledgment.
The guest must already be at a prompt with history expansion disabled.
The helper does not load libraries or independently verify transferred contents.
Timeouts leave potentially pending commands: stop and inspect before retrying.

The cycle-5 last command had completed. Its log prefix was 181,813 bytes but
only 178,148 characters after text-mode newline translation. Using a byte-size
offset to slice `read_text()` therefore skipped new output. The new self-test
covers byte offsets across CRLF/non-ASCII prefixes, acknowledgment boundaries
and nonzero status, all-byte uuencoding roundtrip, and command/path rejection.

Live transfer first sent a 336-byte probe containing every byte value plus 80
trailing zero bytes. Read-only EFS extraction after guest `sync` matched the
host input exactly. Four replacement fragments (20, 4, 4 and 596 bytes) were
then transferred with uudecode. Existing unchanged slices were checked against
the original library; a missing tail was recreated with two acknowledged dd
commands. All slices were checked before concatenation.

The complete guest `/tmp/xiri-gate-lib/libInventorXt.so.2` was read back after
`sync` and compared byte-for-byte with the guarded host output: **1,244,812
bytes**, SHA-256
`86e7f471685a79ec6fb7341912cee89352f832a8127b0132128552f2ef89764c`.
This supersedes the cycle-5 invalid-fragment state for this specific session.
No gate marker, blocking or resume was tested.

Evidence is in the session's `run.log`, `control.txt` and
`cycle6-transfer-result.txt`. The helper self-test and release build passed;
all 224 package tests passed at tool-local December 21, 2026 21:32:30.
Logs: `/tmp/xiri-cycle6-build.log`, `/tmp/xiri-cycle6-tests.log`.
Transfer helper commit: 32eadeb. Existing emulator sessions, installed library,
original images and unrelated renderer edits were preserved. No parity folders
were supplied or known; none were mirrored. Assumption: diagnostic temporary
files in the existing disposable guest remain permitted.

## Next

Verify markers, stable captures during a blocked gate, and resumed redraw after
one acknowledgment, confirming actual drawable depth. A post-flush gate
alone cannot satisfy the stricter completion criterion or deterministic pose
ordering. Continuous animation, broader OpenGL, System Tour and buttonfly remain
unverified; the cycle-4 failed sequence remains unchanged.
