# Buttonfly depth-24 diagnostic — cycle 9

## Result and limits

The installed buttonfly initially selected a **depth-12 TrueColor** drawable,
visual 0x2c. A temporary copy with its RGB-branch `doublebuffer()` call suppressed
selected **depth-24 TrueColor**, visual 0x2e, verified by xwininfo before and after
two captures. Both captures of each version had identical 100x100 drawable crops
and six colors, including non-gray pixels. This establishes a stable colored
initial display, not correct labels, interactive animation or OpenGL conformance.

The executable's dynamic dependencies are `libgl.so` and `libc.so.1`; imports
include RGBmode, doublebuffer, gconfig and swapbuffers. Treat this as legacy GL
application coverage, not a direct OpenGL API conformance test. System Tour was
not launched. There is no production renderer change in this cycle.

## Reproduction and exact-build guard

Launching `/usr/demos/bin/buttonfly` from the serial shell failed with
`can't find default file .menu`. The installed `/usr/demos/buttonfly` shell wrapper
changes directory to `/usr/demos` when no argument is supplied. Passing the
existing `/usr/demos/.menu` explicitly started the application. The launcher
parent exits while a child remains; the shell's `Done` message alone is not
an application-failure test.

`make_buttonfly_single.py` (891d880) accepts only the extracted 116840-byte build
with SHA-256
`81cd2aa6931489ef2d1edb42b0f1c2a928642e98578938c3c0eb96011e4c707d`.
It replaces the four-byte `jalr t9` at file offset 0x4d30 with NOP. The load
at 0x404d28 selects GOT displacement -0x7e10; with GP 0x10010920,
GOT base 0x10008930, 24 local entries and first global symbol 69, this is
dynamic symbol 165, `doublebuffer`. Its delay slot is already NOP. The color-index
branch's other doublebuffer call and all swapbuffers calls remain unchanged.
The first executable LOAD maps file offset zero to virtual address 0x400000.
These addresses were inspected with the local LLVM disassembler/readelf.

The generator checks the whole original hash and surrounding instructions,
refuses unsupported or already-patched inputs, preserves every byte outside the
call, and exclusively creates its host output. The exact-build self-test passed
against the extracted original, including corruption/repeat rejection. It is a
diagnostic patch, not a supported application option or general buffer fix.

The guest copy was reconstructed from read-only original slices: first 19760
bytes, four transferred zero bytes, then the tail from offset 19764. Full uuencoded
guest readback matched the generated host bytes before execution. Result SHA-256:
`09e9e9dc87d09b8b30ddc2e66bc6777ff2ee44fe749e03d3c02c62e8493d0252`.
The temporary executable is `/tmp/xiri-buttonfly9-single`; installed files were
not replaced and no LD_LIBRARY_PATH override was used.

IRIX uuencode's final partial line had nonzero unused padding bits, which Python's
strict binascii decoder rejected as trailing garbage. Recovery decoded sextets
and retained exactly the count declared by each line, checked encoded line
lengths and total size, then compared the complete reconstructed temporary binary
against the guarded host output. The original and readback transcripts are retained.
No change to the committed serial-transfer helper was required.

## Observations

Both versions were 100x100 at absolute (500,500), IsViewable:

| Version | Guest child PID | Drawable | Depth / visual |
| --- | --- | --- | --- |
| Installed | 748 | 0x4400008 | 12 / 0x2c |
| Temporary single-buffer | 771 | 0x4c00008 | 24 / 0x2e |

Two captures per version were separated by 1000 million emulated instructions.
That interval is not a GPU-completion boundary. The six RGB/count observations:

| Installed RGB | Temporary RGB | Pixels in each corresponding count |
| --- | --- | --- |
| 52,52,52 | 65,65,65 | 8556 |
| 99,78,99 | 109,78,109 | 760 |
| 52,0,52 | 62,42,62 | 272 |
| 234,176,234 | 229,174,229 | 170 |
| 189,134,189 | 186,133,186 | 132 |
| 224,224,224 | 221,221,221 | 110 |

These are measurements, not independently expected colors or a reference image.
No text-recognition or pixel-geometry oracle was applied. No mouse/menu action
was sent, so fly-in/fly-out behavior remains unverified. The temporary window
covers the installed window at the same coordinates; the installed captures
were taken before the temporary launch.

## Evidence and preservation

Session:
`/var/folders/9j/56n25wvx4ll3yq5s58tj83_80000gn/T/xiri-fragment-fixed.i2u_pzc2`.
Evidence is in `cycle9-applications/`:

* `launcher.txt`, `launch-log.txt`, `launch-menu.txt`, `menu-log.txt` record startup.
* `drawable-before.txt`, `drawable-after.txt`, `single-before.txt`, `single-after.txt`
  record actual drawable properties.
* `buttonfly-0.png`, `buttonfly-1.png`, `single-0.png`, `single-1.png` retain all captures.
* `observations.json` records crop stability and all color counts.
* `buttonfly-uu.txt`, `single-deployment.txt`, extracted `buttonfly` and
  generated `buttonfly-single` retain transfer/patch evidence locally only.
* `final-processes.txt` lists both application children and old viewers 631/695.
* `old-gate8.txt` contains exactly nine flush markers. No FIFO was acknowledged.

The guessed cycle-7 log path `/tmp/xiri-gate.log` did not exist; no fresh cycle-7
marker count was established. Both old viewer processes remain present; neither
was signaled. Headless host PID51424 was reused, not restarted. Original disk
images, installed libraries and unrelated uncommitted renderer edits were not
changed. New temporary files were written only to the existing disposable guest
and its host evidence directory. Assumption: two additional diagnostic application
launches and temporary binary copies were permitted. No parity folders were
supplied or known; none were mirrored.

## Next

Test buttonfly's menu transition with an element/semantic-aware guest input path
and retained ordered frame evidence, or investigate actual System Tour behavior.
Do not repeat the passing initial-window depth check as a substitute for animation.
Continuous animation, GPU completion, independently correct application rendering
and full OpenGL support remain unverified. Overall goal is **not reached**.
