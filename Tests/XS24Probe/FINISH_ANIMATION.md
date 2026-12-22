# Guest glFinish-return animation — cycle 16

## Result

Nine paired depth-24 animation states passed in chronological order:
**1, 2, 3, 0, 1, 2, 3, 0, 1**. Every pair was stable and had zero
mismatches across 203,634 analytic samples; consecutive states differed at
29,808 pixels. Each state contained 14,580 red and 3,240 green pixels.
The existing silhouette exclusion remains in effect.

Unlike cycle 8's post-glFlush gate, this diagnostic calls the guest's glFinish
dispatch entry before emitting each marker. All 18 log snapshots contained the
expected finish-return counts (1 through 9), and all eight isolated FIFO
acknowledgments succeeded. This establishes observed return from guest glFinish,
not independent proof that the emulator implements completion correctly.

Drawable `0x7000078` was depth 24, TrueColor visual `0x2e`, IsViewable,
460x450 at (30,30), unchanged before and after sampling. Eighteen full-screen
captures were retained; none were discarded, replaced or reordered. Pair
captures were separated by 1,000 million emulated instructions while gated.

## Implementation

`finish_gate.py` (6226e49), lines 19–45, preserves the existing glFlush call,
adds the glFinish call and uses an isolated FIFO `/tmp/xiri-finish16`.
Lines 48–74 validate markers, acknowledgments and the existing ordered-image
oracle. Lines 77–116 test bounded patch regions, exact finish-call instructions,
relative branches, three invalid-library guards and nine evidence rejection cases.
The existing ordered sequence checker's fourteen rejection cases also passed.

Direct llvm-objdump inspection of the exact local libGLcore showed glFinish at
0x0dbdea08 loading t9 from 0x114c(zero), then nop/jr t9/nop. glFlush at
0x0dbdea18 uses 0x1150(zero). The core's SHA-256 is
`0148b9b01abb053d97a092acca01494549a1c675e4e924dc7b3b0a1fa11e9f88`.
No web references were retrieved or used in this cycle.

## Isolation and verification

Existing host PID 51424 was reused without replacement or restart. New guest
viewer 1294 uses `/tmp/xiri-f16-lib/libInventorXt.so.2` process-locally and
`/tmp/xiri-f16.iv`, a byte-identical copy of notification_animation.iv.
Full library, scene and installed core readback matched before launch.
Diagnostic library SHA-256:
`662b2ea03084657bc1aeb4b27800d9e1ac6184922d546437d64c90d822e27e2f`.

The read-only EFS helper refused two intermediate symlinks; following the
reported targets reached `/usr/gfx/arch/IP12GR2/libGLcore.so` for comparison.
No launch occurred until verification succeeded. An exploratory ls returned
status 1 for an unmatched patch-file glob. The initial new X client was 1x1;
the subsequent ready-tree showed its complete drawable and first finish marker.

Viewer 1294 remains gated at marker nine. Previous viewers and their separate
FIFOs were not acknowledged or terminated. Installed libraries, original images
and unrelated renderer edits were not changed. Assumption: an additional
temporary diagnostic viewer and library in the existing guest were permitted.
No parity folders were supplied or identified by the .agent JSON parity search.

Release build and all 224 package tests passed; tests completed at host-local
December 21, 2026, 23:26:23. Log: `/tmp/xiri-cycle16-tests.log`.

## Retained evidence and remaining scope

Evidence directory:
`/var/folders/9j/56n25wvx4ll3yq5s58tj83_80000gn/T/xiri-fragment-fixed.i2u_pzc2/cycle16-finish/`.
It contains capture-plan.json, scene.iv, probe.so, transfer/readback/launch
transcripts, initial/ready trees, before/after drawable queries, eighteen PNGs,
eighteen marker snapshots, eight acknowledgment transcripts and result.json.
Recheck with finish_gate.py --check and that directory. Temporary evidence is
not a committed, durable image archive.

Goal NOT reached. This is single-buffer, gated sampled animation, not continuous
animation. Double-buffering, blended transparency, input/navigation, independent
completion semantics and full OpenGL correctness remain unverified. No production
renderer fix is claimed. Next investigate the completion dispatch's actual
synchronization behavior or perform a real input transition; do not repeat this
already passing gated sequence as a substitute for continuous-animation testing.
