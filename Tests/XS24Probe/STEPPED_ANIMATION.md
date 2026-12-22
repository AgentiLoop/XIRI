# Single-drawable stepped animation diagnostic

## Cycle 4 result — December 21, 2026 (host local)

**The complete sequence failed. Do not treat it as passing animation validation.**

`stepped_animation.iv` (commit 7223baf) drives the existing orthographic cube/cone
scene with a TimeCounter, Calculator and ComposeRotation in one ivview process.
The declared frequency is 0.00625 cycles/second, four equally weighted steps per
cycle (nominally 40 guest seconds per pose). Unlike the earlier four static
viewers, the scene changes its own rotation without reopening the viewer.

`check_stepped_animation.py` (commit 6bd6532) requires exactly nine paired samples.
It establishes phase once from the first pair, then requires successive quarter
turns over two complete cycles. It reuses the fixed-pose analytic silhouette,
checks equality within every pair, and requires the same drawable ID, geometry,
depth, visual and mapping before/after. It never drops or reorders captures.
It checks all PNG dimensions and requires 1280x1024 screen captures containing
a 460x450 drawable. X window identity alone cannot establish the generating
process or absence of occlusion; the launch log and analytic comparison are
additional evidence, not an application-completion handshake.

## Live experiment

The existing headless emulator PID 51424 remained running. One additional viewer
was launched with the existing temporary single-buffer Inventor library; the
installed library, old viewers, original disk images and renderer sources were
not changed. The guest has no cc/gcc or GL/Inventor development headers at the
queried paths. The new scene parsed without an error in the captured viewer log.

Drawable 0x3400078 was depth 24 TrueColor, visual 0x2e, IsViewable, 460x450 at
(30,30), both before and after the sequence. The capture plan was written before
sampling: nine pairs, 200 million instructions between captures in each pair,
and 3800 million instructions from the second capture to the next pair's first
capture. First-capture spacing was therefore 4000 million instructions.
These are instruction delays, NOT guest-time or frame-completion acknowledgments.

All 18 individual screenshots matched exactly one analytic pose, with zero
interior/background mismatches under the existing two-pixel edge tolerance.
However, the complete strict sequence returned nonzero:

```text
FAIL: Pose 2: captures are not stable
```

| Pair | First pose | Second pose | Identical pair |
| --- | --- | --- | --- |
| 0 | 0 | 0 | yes |
| 1 | 1 | 1 | yes |
| 2 | 2 | 2 | yes |
| 3 | 3 | 3 | yes |
| 4 | 0 | 0 | yes |
| 5 | 1 | 1 | yes |
| 6 | 2 | 3 | no |
| 7 | 0 | 0 | yes |
| 8 | 1 | 1 | yes |

The protocol failed to keep every pair on one plateau and to sample every
successive plateau at its intended index. This does not diagnose the timing
cause or establish rendering correctness between captures. No reduced passing
subset or adjusted phase after pair zero is claimed. It establishes that the
same drawable displayed all four correct poses while its scene was time-driven;
it does not validate continuous animation, completion boundaries or full GL.

## Evidence and tests

Temporary evidence directory:
`/var/folders/9j/56n25wvx4ll3yq5s58tj83_80000gn/T/xiri-fragment-fixed.i2u_pzc2`.

- `stepped-capture-plan.json`: plan written before sampling.
- `step0-0.png` through `step8-1.png`: all 18 captures, including the failure.
- `stepped-before.txt`, `stepped-after.txt`: drawable queries.
- `stepped-result.txt`: full strict validation failure.
- `control.txt`, `run.log`: transfer, launch, capture and query history.
- `stepped-initial.png`: initial diagnostic capture, excluded from the sequence.

```sh
python3 Tests/XS24Probe/check_stepped_animation.py --self-test
python3 Tests/XS24Probe/check_stepped_animation.py /path/to/evidence-directory
```

Self-test passed an ordered sequence starting at nonzero phase and rejected
14 invalid-evidence cases: wrong counts, frozen/repeated/skipped poses, unstable
pair, missing geometry, stray color, changed drawable ID/geometry/depth/visual/
mapping and ambiguous queries. Release build succeeded and all 224 package tests
passed at host-local 2026-12-21 20:49:05. Logs:
`/tmp/xiri-animation4-build.log`, `/tmp/xiri-animation4-tests.log`.
These test successes do not override the failed live sequence.

Next: replace instruction-delay sampling with a guest-controlled step/acknowledge
protocol or an actual frame-completion signal. Preserve this failure as a timing
regression. Earlier continuous-animation captures still fail; System Tour,
buttonfly and broader GL conformance remain open. No parity folders were supplied;
a search of .agent JSON metadata for parity returned no matches. Nothing mirrored.
