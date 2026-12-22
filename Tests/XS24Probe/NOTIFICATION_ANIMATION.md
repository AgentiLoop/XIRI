# Notification-counted depth-24 animation — cycle 8

## Result

**The complete nine-pair, two-cycle sampled animation test passed.** This is
one gated diagnostic scene, not continuous animation, GPU-completion proof or
100% OpenGL conformance. No production renderer fix is claimed.

`notification_animation.iv` (dce886a) replaces elapsed-time pose selection with
Counter notifications from ElapsedTime, keeping the fixed orthographic camera,
cube/cone geometry and colors. One new viewer displayed the sequence
**1, 2, 3, 0, 1, 2, 3, 0, 1** across eight gate acknowledgments. This result
establishes the observed sequence, not a general guarantee about notification
coalescing under every workload.

## Isolation and deployment

The existing headless emulator PID 51424 and cycle-7 viewer 631 were preserved.
Viewer 631 remains blocked on `/tmp/xiri-frame-ack` at marker three. A separate
FIFO `/tmp/xiri-frame-ac8` and directory `/tmp/xiri-gate8-lib` were used for the
new viewer, guest PID 695. Its drawable was **0x4000078**, depth **24**, TrueColor
visual **0x2e**, IsViewable, 460x450 at (30,30), before and after capture.
LD_LIBRARY_PATH was set only for launch and then unset in the shell.

The temporary InventorXt library was reconstructed from the previously verified
slices. Starting with `make_frame_gate.patch(original)`, its unique NUL-terminated
FIFO path was replaced by the equal-length `/tmp/xiri-frame-ac8` path; no other
bytes changed. Both the scene and full library passed exact guest readback after
sync before loading. The isolated library SHA-256 is
`f4b7f94a9da92bc327cd68a78c9c8d83f72c79649809c64fc63e1949bba0e772`.
Installed libraries and original images were not modified. The extracted
`/tmp/xiri-cycle8-libInventor.so.2` was inspected for symbols but not patched,
transferred or used by this experiment.

## Capture protocol and checks

The plan was saved before sampling. Nine pairs were captured in chronological
order, each pair separated by 4,000 million emulated instructions while blocked.
Every pair had the same marker count before and after; counts advanced from one
to nine. Each of eight single-byte A writes to the isolated FIFO returned status
zero. All 18 marker snapshots and eight acknowledgment transcripts were checked.
No gate-error marker occurred. No images were discarded, reordered or replaced.

The unchanged `check_stepped_animation.py` accepted all 18 images. Each pair was
identical and had zero mismatches across 203,634 analytic interior/background
samples, with 14,580 red and 3,240 green pixels. The existing two-pixel silhouette
edge exclusion applies. Each successive first capture changed 29,808 pixels.
The initial phase was established once; all subsequent quarter turns and two
wraps passed the strict sequence test.

The host capture command hit its 600-second timeout during the final pair's
queued wait. The emulator continued and produced the already-queued second
capture. Recovery did not resend the acknowledgment or recreate captures. A
first recovery query included both the pending old response and its own response,
so its combined marker count was rejected. A subsequent clean snapshot contained
exactly nine markers. The final pair and unchanged drawable query then completed
validation. This was a host polling interruption, preserved in run.log/control.txt,
not a failed image silently removed from the sequence.

## Evidence

Session:
`/var/folders/9j/56n25wvx4ll3yq5s58tj83_80000gn/T/xiri-fragment-fixed.i2u_pzc2`.

Within `cycle8-notification/`:

* `capture-plan.json`: prespecified nine-pair protocol.
* `stepped-before.txt`, `stepped-after.txt`: actual drawable properties.
* `step0-0.png` through `step8-1.png`: all 18 captures.
* `block0-before.txt` through `block8-after.txt`: marker snapshots.
* `ack0.txt` through `ack7.txt`: isolated-FIFO acknowledgments.
* `ordered-result.json`: complete passing strict sequence result.

Session-level `cycle8-launch.txt`, `cycle8-initial-log.txt`, `cycle8-tree.txt`,
`control.txt` and `run.log` record deployment, launch and command chronology.
Viewer 695 is left blocked at marker nine on `/tmp/xiri-frame-ac8`; inspect before
reusing that FIFO. Viewer 631's separate FIFO was not acknowledged in this cycle.

The scene release build passed. The existing sequence checker's acceptance and
14 rejection cases passed, and all 224 package tests passed at host-local
December 21, 2026 21:59:23. Logs: `/tmp/xiri-cycle8-scene-build.log` and
`/tmp/xiri-cycle8-tests.log`. Temporary evidence is not a durable committed image
archive. No parity folders were supplied or known; none were mirrored. Assumption:
additional diagnostic temporary files and one viewer were permitted.

## Remaining scope

Ordered sampled depth-24 animation now has passing evidence for this scene.
Earlier time-driven and continuous-animation failures remain valid records.
The post-glFlush gate is not glFinish or a hardware completion boundary.
Continuous animation, depth buffering, blending, broader GL behavior, System Tour
and buttonfly are not validated by this test. Next broaden actual application
coverage rather than repeating this passing nine-pair experiment. Existing
uncommitted renderer modifications were not edited or staged. Overall goal not
reached.
