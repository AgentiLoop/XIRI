# Buttonfly sampled fly-in — cycle 10

## Result

A temporary diagnostic completed one semantic fly-in of the first button in
`/usr/demos/.menu`. The actual drawable `0x5000008` was depth 24, TrueColor visual
`0x2e`, IsViewable, 100x100 at (500,500), verified before and after capture.

All 52 state samples have two retained images: **104 PNGs, 520,000 compared crop
pixels, zero within-pair mismatches, 51 distinct crops and 51 acknowledged FIFO
releases**. Every intermediate image differs from its predecessor; the final
settled image equals the immediately preceding near-zero-phase image. This is
sampled application-transition evidence, not an independent geometry/color/text
oracle, mouse-input validation, continuous animation or OpenGL conformance.
Buttonfly is the legacy-GL application described in `BUTTONFLY.md`; no production
renderer change was made. The overall goal is **not reached**.

## Diagnostic and evidence checks

Generator `make_buttonfly_gate.py` (f7bb3e5) accepts the same exact original as
`make_buttonfly_single.py`, retains the single-buffer diagnostic change, and
adds two hooks in a temporary executable:

* File offset 0x5314: preserve the initial swap, emit state, wait for the private
  FIFO, then select the first current button with the application's
  `push_button` and `add_button_to_path` routines and set `flyinflag`.
* File offset 0x64b8: preserve `flyindraw`'s swap, emit state and wait.
* Payload occupies previously zero executable padding at file offset 0x11890,
  below the executable LOAD boundary 0x12000. No installed file is replaced.

Local LLVM disassembly identified the calls and phase update. `flyindraw` at
0x406380 subtracts double 0.02 from its single-precision phase, rounds back to
float, and resets the phase to 1.0 and the flag to zero when the result is <= 0.
The constant was read from the original at file offset 0x19fa8. The observed
sequence exactly matches an independent host recurrence: initial (flag=0,
phase=1), 50 active samples from approximately 0.98 to 3.646314e-7, then settled
(flag=0, phase=1). Floating-point rounding produces 51 updates, not 50.

Each marker is `XIRI_BF10_FRAME\n` followed by big-endian flag and float-phase
words. Each frame blocks on `/tmp/xiri-bf10-ack`; only byte `A` releases it.
Swap return and subsequent instruction waits are **not GPU-completion proof**.
Captures are separated by 100 million emulated instructions, with no release
between them. State snapshots before/after each pair must be identical and
must contain exactly the expected history prefix.

The complete 116840-byte guest executable was uuencoded back and compared with
the generated host bytes before launch. Verified SHA-256:
`e1fb25b5e0095d54bcc0396b956366b0f81518c84110e02ce7de97bf02a2c4e8`.

Checker `check_buttonfly_gate.py` (011df49) recomputes the phase history, checks
all 104 state snapshots and images, checks drawable identity/depth/geometry,
checks all 51 serial acknowledgment transcripts and rejects missing/extra
captures. Its synthetic acceptance and 12 rejection cases passed. The generator
passed exact-build/bounded-change checks, three GOT identities and nine input
rejection cases. These checks do not supply a pixel-correctness oracle.

## Recovery and preserved session

The first capture runner had a 32-frame bound. It captured samples 0–31 and
acknowledged sample 31 before reporting that the transition had not finished.
It was resumed at sample 32 with the existing observations and previous image;
no capture or acknowledgment was resent or discarded. The resumed run reached
sample 51 and did not acknowledge the terminal frame.

Evidence directory:
`/var/folders/9j/56n25wvx4ll3yq5s58tj83_80000gn/T/xiri-fragment-fixed.i2u_pzc2/cycle10-buttonfly/`

Retained locally: `deploy.py`, `deployment.txt`, generated `buttonfly-gated`,
`verified-readback.bin`, `readback.txt`, `capture.py`, `resume-output.txt`,
`frame-00-a.png` through `frame-51-b.png`, all `state-*-before.txt` and
`state-*-after.txt`, `ack-00.txt` through `ack-50.txt`, capture barriers,
`observations.json`, depth transcripts and process lists. Vendor binaries are
not committed. The resumable local runner is evidence, not a general harness.

Host headless PID 51424 was reused. New guest child 845 runs
`/tmp/xiri-buttonfly10-gate /usr/demos/.menu` and remains blocked at the terminal
frame. Final process evidence also lists old viewers 631/695 and buttonfly
children 748/771. Their FIFOs were not released or processes signaled by this
cycle. Original disk images, installed applications/libraries and unrelated
renderer edits were left untouched. Assumption: an additional temporary
application diagnostic in the existing disposable guest was permitted. No
parity folders were supplied or known; none were mirrored.

Release build and all 224 tests passed on host-local December 21, 2026 at
22:15:32. The checker subsequently passed on the retained guest evidence and a
release rebuild passed. Xcode's build tool rejected the SwiftPM directory;
`swift build -c release` and `swift test -c release` were used instead.

## Next

Investigate independently correct application rendering or actual System Tour;
do not repeat this passing gated fly-in as continuous-animation proof. Fly-out,
real input delivery, ungated timing, GPU completion, double-buffer behavior,
text/geometry correctness and full OpenGL support remain unverified.
