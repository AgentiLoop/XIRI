# Five-level screen-door coverage — cycle 15

## Result

The new live scene passed the predeclared screen-door coverage diagnostic in
verified depth-24 TrueColor drawable `0x6c00078`, visual `0x2e`, 460x450 at
(30,30). Before/after drawable identity and geometry agree. Both captures
match across all 207,000 drawable pixels. The region oracle checks 193,336
pixels with zero invalid colors; a two-pixel boundary band is excluded.

Each pane's central 32x96 sample contains 3,072 pixels:

| Transparency | Red foreground | Green background | Vertical 32-row repeat errors |
| --- | ---: | ---: | ---: |
| 0 | 3072 | 0 | 0 |
| 0.25 | 2304 | 768 | 0 |
| 0.5 | 1536 | 1536 | 0 |
| 0.75 | 768 | 2304 | 0 |
| 1 | 0 | 3072 | 0 |

All measured ratios are exact. The checker permits one 1/64 coverage step
(48 samples) for intermediate values only; endpoints require exact counts.
It also checks the green backing face, black background and a separate blue
opaque face following the transparent faces. This demonstrates the tested
coverage and subsequent opaque drawing, not arbitrary blending or GL state.

## Implementation and validation

`check_transparency.py` (e185cae) generates the scene and checks retained
source, depth transcripts and full-screen capture pairs. Its synthetic
self-test passes acceptance and eleven rejection cases covering incorrect
coverage, colors, missing opaque/background pixels, instability and broken
vertical repetition. No screenshot-derived camera fitting or stipple phase
is used. The oracle does not require an exact individual stipple pattern.

Release build passed. All 224 release package tests passed at host-local
December 21, 2026, 23:15:44; log: `/tmp/xiri-cycle15-tests.log`.
The preserved running emulator was not replaced by this build.

## Deployment and evidence

Existing headless host PID 51424 was reused. Acknowledged serial transfer
created `/tmp/xiri-transparency15.iv`; normalized complete source readback
matched before launch. New guest viewer 1239 uses process-local
`LD_LIBRARY_PATH=/tmp/xiri-single-lib` with `ivview -q`. This reuses the prior
single-buffer diagnostic library; it is not a stock-library or double-buffer
test. No new binary modification was made. The viewer remains running.

An initial window tree showed only the new client's 1x1 window; the later
ready-tree transcript shows its complete drawable. Captures followed 500
million instructions and were separated by 1,000 million instructions.
These delays and matching images are not GPU-completion acknowledgments.
The viewer log contains `Reading file(s)...`.

Evidence directory:
`/var/folders/9j/56n25wvx4ll3yq5s58tj83_80000gn/T/xiri-fragment-fixed.i2u_pzc2/cycle15-transparency/`

Retained files: scene.iv, transfer.txt, readback.txt, launch.txt, tree.txt,
ready-tree.txt, before.txt, after.txt, barrier.txt, final-processes.txt,
a.png, b.png and result.json. Recheck using `check_transparency.py` with this
directory; `--self-test` runs synthetic checks only.

## Limits and provenance

The viewer's default screen-door mode was an explicit test assumption, not
queried guest state. Actual output satisfies the two-color stipple oracle.
No external reference retrieval is evidenced in this cycle's retained tool
history. All three commentary claims of completed searches and their citation
markers are retracted; they must not be used as evidence of default behavior.

Goal NOT reached: continuous animation, explicit completion, double-buffering,
blended transparency, input/navigation and full OpenGL correctness remain
unverified. Next prioritize a completed-frame animation boundary or real
input transition, not repeated static identity or coverage captures.

Assumed an additional temporary scene/viewer in the disposable guest was
permitted. Existing viewers and FIFO gates were not signaled; original images,
installed files and unrelated renderer edits were preserved. No parity paths
were supplied, and the project .agent JSON parity search found none.
