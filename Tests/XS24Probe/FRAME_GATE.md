# Post-flush acknowledgment gate (cycle 5)

## Status

**Cycle 7: depth-24 post-flush blocking/resume verified; GPU completion and ordered animation NOT verified.**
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

## Cycle 7 — depth-24 gate execution verified

Guest viewer PID 631 was launched with the verified temporary library and
`/tmp/xiri-stepped.iv`. LD_LIBRARY_PATH was unset immediately afterward. The
existing FIFO was confirmed to be a named pipe. Older viewers, installed library,
original images and headless emulator PID 51424 were preserved.

Drawable 0x3c00078 was depth 24 TrueColor visual 0x2e, IsViewable, 460x450 at
(30,30) before and after the experiment. The viewer emitted one flush marker.
Two captures separated by 4,000 million instructions were identical within the
drawable; the marker count remained one. Each of two single-byte A FIFO writes
returned status zero and was followed by exactly one additional marker. Each
new block was captured twice across another 4,000 million instructions with no
additional marker or gate error.

`check_frame_gate.py` (465249e) passed the complete six-capture evidence set.
Blocks 0, 1, 2 had marker counts 1, 2, 3 and analytic poses 0, 3, 0 respectively.
Every pair was identical, with zero mismatches across 203,634 checked pixels,
14,580 red pixels and 3,240 green pixels. The fixed-pose two-pixel edge exclusion
applies. No captures were discarded. The checker requires unchanged drawable
properties, exact marker counts, no error, successful acknowledgment transcripts,
stable analytic pairs and a changed pose. Acceptance and 12 rejection self-tests
passed.

**Post-flush blocking/resume is verified, not ordered animation.** The observed
0→3→0 progression skips poses. Guest time continues while the viewer is blocked.
Instruction delays measure observed blocked stability, not GPU completion.
Neither glFlush nor stable samples establishes a hardware completion boundary.

Evidence in the existing session directory:

* `cycle7-launch.txt`, `gate7-process.txt`: launch and process observation.
* `gate7-before.txt`, `gate7-after.txt`: drawable queries.
* `gate7-{0,1,2}-{before,after}-log.txt`: six marker snapshots.
* `gate7-ack0.txt`, `gate7-ack1.txt`: successful acknowledgments.
* `gate7-{0,1,2}-{0,1}.png`: all six captures.
* `cycle7-gate-result.json`: passing gate-only result.
* `run.log`, `control.txt`: command chronology.

The viewer is left blocked at marker three on the shared FIFO; inspect it before
reusing the FIFO or launching another gated viewer. Release build and all 224
package tests passed (host-local December 21, 2026 21:42:18). Logs:
`/tmp/xiri-cycle7-build.log`, `/tmp/xiri-cycle7-tests.log`.
No renderer edits staged. No parity folders supplied or known; none mirrored.
Assumption: an additional temporary diagnostic viewer was permitted.

## Next

Control the scene clock or step explicitly so acknowledgment advances exactly
one expected pose rather than sampling elapsed guest time. Preserve the cycle-4
failure and this 0→3→0 result without calling either ordered animation. GPU
completion, continuous animation, broader OpenGL, System Tour and buttonfly
remain unverified. Overall goal not reached.
