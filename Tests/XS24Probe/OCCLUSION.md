# Intersecting-face occlusion — cycle 12

## Result

Both draw orders passed the analytic visibility check in the existing headless
XS24 guest. Each order has two identical captures, with **203,416 checked
interior/background pixels and zero oracle mismatches**. The two orders also
match across all 207,000 drawable pixels, including the excluded oracle edge
band. Four full-screen PNGs are retained. This adds static hidden-surface
coverage, not continuous animation or full OpenGL conformance.

Checker/generator: `check_occlusion.py`, commit 362ae2a. It generates two
Inventor scenes with the same intersecting opaque faces in opposite traversal
orders, validates scene text, before/after drawable identity and geometry,
compares each capture pair and checks draw-order independence. Its self-test
rejects whole-face painter-order output, missing faces, unstable captures,
stray pixels and invalid drawable depth/geometry/map state.

## Analytic expectation

The red face occupies -1 <= x,y <= 1 on z=x/2; the green face occupies the same
projected square on z=-x/2. The orthographic camera is at (0,0,8), height 5,
near distance 1, far distance 20, focal distance 8. BASE_COLOR disables lighting
in the scene. The closer surface is green for x<0 and red for x>0. Neither
whole-face drawing order alone produces this result.

At drawable height 450 the scale is 90 pixels per world unit. The oracle uses
pixel centers and excludes a two-pixel band around the square boundary and
intersection. This excludes 3,584 samples per order; the remaining 203,416
samples must match exactly. Expected RGB values (255,83,42) and (42,255,99)
are the previously measured guest gamma-ramped colors, not an independent
DAC/color-calibration test. Background is black. No camera fitting to the
captured images is performed.

This result does **not** identify the mechanism implementing hidden surfaces.
No FIFO trace, guest GL capability query, software-rasterizer attribution or
hardware depth-buffer claim was established by this experiment. Do not infer
native GR2 depth support from these application screenshots.

## Deployment and evidence

The existing headless host PID 51424 was reused, not restarted with the new
build. Each generated scene was transferred through the acknowledged serial
helper and read back with `cat`; normalized serial CRLF output matched the
complete source bytes before launch. Guest paths:
`/tmp/xiri-occlusion12-0.iv` and `/tmp/xiri-occlusion12-1.iv`.

Each `/usr/sbin/ivview -q` launch selected the existing diagnostic library in
`/tmp/xiri-single-lib` with a process-local LD_LIBRARY_PATH. This retains the
previous temporary single-buffer constructor modification; it is not an
unmodified-library or double-buffer test. Installed libraries were untouched.

Measured before/after each capture pair:

| Order | Guest PID | Drawable | Depth/visual | Bounds |
| --- | --- | --- | --- | --- |
| red then green | 1086 | 0x5c00078 | 24 / TrueColor 0x2e | 460x450 at (30,30) |
| green then red | 1091 | 0x6000078 | 24 / TrueColor 0x2e | 460x450 at (30,30) |

Both were IsViewable. Order zero was captured before opening order one, which
covers it. Captures were separated by 1,000 million emulated instructions;
observed equality is not a GPU-completion signal. Both viewers remain running.
Their logs contained only `Reading file(s)...`. The final process transcript
also lists Showcase 1034 and earlier gated viewers 631, 695 and 845; no old
FIFO was acknowledged and no process was signaled during this cycle.

Evidence directory:
`/var/folders/9j/56n25wvx4ll3yq5s58tj83_80000gn/T/xiri-fragment-fixed.i2u_pzc2/cycle12-occlusion/`

Retained: both generated `.iv` files, transfer/readback and launch transcripts,
window trees, four depth transcripts, four `order*-*.png` captures, capture
barriers, `final-processes.txt`, and `result.json`. Recheck with
`python3 Tests/XS24Probe/check_occlusion.py <evidence-directory>`.
Use `--self-test` for synthetic checks; `--write-scenes <directory>` creates
new scene files and refuses to overwrite them.

Release build, checker self-test and all 224 package tests passed at host-local
December 21, 2026, 22:38:29. These builds do not change the executable already
running in the preserved headless process.

## Limits and next step

Goal **not reached**. Continuous animation, explicit GPU completion,
double-buffer correctness, input/navigation and full OpenGL coverage remain
unverified. This isolated intersecting-face case passes, so do not change the
renderer merely because a source comment says depth is unmodelled. A useful
next step is identifying the guest rendering path/capabilities or testing an
independent feature such as transparency with its own analytic expectation,
not repeating these two static captures as animation proof.

Assumption: additional temporary diagnostic scenes/viewers in the disposable
guest are permitted. Original images, installed files and unrelated renderer
edits were preserved. No parity folders were supplied or known; none mirrored.
