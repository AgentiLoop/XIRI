# System Tour main-menu evidence — cycle 11

## Scope and result

The installed `/usr/sbin/showcase -fbnv mainmenu.sc31` ran in the existing
headless XS24 guest, from `/usr/lib/tour/pages`, with `TOURDIR=/usr/lib/tour`
and `TOURBIN=/usr/lib/tour/bin`. No temporary library or executable patch was
used for this launch. Guest process 1034 remained running at the final check;
`/tmp/xiri-tour11.log` was empty. This checks the Tour's actual main-menu page,
not its full launcher, navigation, audio, animation or OpenGL conformance.

Before and after captures, `xwininfo` measured drawable **0x540004f** as:

* depth 24, TrueColor visual 0x2e, IsViewable;
* 1262x981 at absolute (14,39);
* parent 0x540003c is depth 8, while overlay child 0x540004e is depth 2 and
  IsUnMapped. The root/window title alone is not the depth evidence.

Two 1280x1024 PNGs, separated by 1,000 million emulated instructions, have
**zero mismatches across all 1,238,022 drawable pixels**, 78,762 distinct RGB
colors and 691,672 non-gray pixels. Crop SHA-256:
`8f4639e89157bc6245d69f3883b014f97d1dd3f66f3621ba5edc6cd47eaaacd7`.
These counts establish stability and color diversity, not correct color values,
image geometry or a completed GPU frame. No frame gate or input was used.

## Independent text expectations and an OCR limitation

The guest `strings /usr/lib/tour/pages/mainmenu.sc31` transcript supplies the
complete note, prompt and controls. `check_system_tour.py` (ecff826) checks
these source expectations against retained Vision OCR results for both images,
requiring confidence >= 0.8 and text boxes wholly inside the drawable. The
expected controls are STOP, AUDIO, RETURN, HELP, VOL, CONTROL PANEL and QUIT.
The complete source note and `Click the Introduction ball first.` are checked
as well. Text inside raster artwork is not an independently decoded oracle.

**The strict full-frame OCR check FAILED for both images:** `CONTROL PANEL`
was recognized as `CONTROL PANE`. The six other controls, complete note and
prompt passed. All images and the failing result are retained; the checker
exits 1 and was not relaxed to accept a partial label. Its self-test passes
missing/truncated-text, missing-source, low-confidence, outside-crop and wrong
window/depth/geometry/class/map-state rejection checks.

A targeted follow-up cropped (1090,770)-(1276,810) from each original PNG and
scaled it 4x with nearest-neighbor resampling. Vision recognized **CONTROL
PANEL** with confidence 1 in both crops. Thus the full-frame OCR failure alone
is not evidence of a missing rendered final letter. These follow-up results
are separate and do not turn the original checker run into a pass. OCR is
observational evidence, not a glyph/pixel oracle; the checker also cannot
authenticate that externally supplied OCR JSON was generated from its PNG.
No assertion of complete text/geometry correctness is made.

## Reproduction and retained evidence

Session directory:
`/var/folders/9j/56n25wvx4ll3yq5s58tj83_80000gn/T/xiri-fragment-fixed.i2u_pzc2`

Evidence subdirectory: `cycle11-tour/`.

* `launch-state.txt`, `final-process.txt`, `tree.txt`;
* `depth-540004f-before.txt`, `depth-540004f-after.txt`, and initial parent and
  overlay depth transcripts;
* `main-a.png`, `main-b.png`, their `.ocr.json` observations;
* `page-strings.txt`, `capture-barrier.txt`, `observations.json`;
* `text-validation.txt` preserving the exit-1 full-frame result;
* `control-panel-a-4x.png`, `control-panel-b-4x.png`, their `.ocr.json` files.

Local OCR extractor `/tmp/xiri-tour11-ocr.swift` uses Vision
`VNRecognizeTextRequest`, accurate recognition, language correction disabled,
and retains each top candidate's text/confidence/normalized box. Run the
checker with the evidence directory as its positional argument, or use
`--self-test` for synthetic checks. Vendor assets are not committed.

The stock `/usr/sbin/systemtour` script was read, not executed: it deletes
`/tmp/.end*`, changes desks, starts audio, and launches Showcase. Launching
just the page avoided those cleanup commands and desk changes. Assumption:
an additional installed application in the disposable guest was permitted.
The resulting page covers earlier windows; existing processes and blocked
FIFO states were not signaled, released or restarted. Headless host PID 51424
was reused. Original images, installed binaries/libraries and unrelated
renderer modifications were not edited by this cycle.

Release build and all 224 package tests passed at host-local December 21,
2026, 22:32:37. The live evidence was produced by the existing running emulator,
not a restart of the newly rebuilt binary. No parity folders were supplied or
known; none were mirrored.

## Remaining work

The overall goal is **not reached**. This adds actual unpatched depth-24
application-page and source-backed text observations, not animation validation
or 100% OpenGL support. Continuous animation, GPU completion, double-buffering,
real input/navigation and independent image/color/glyph correctness remain
unverified. Next prioritize a separate source-backed Tour page or a specific
rendering defect; do not repeat the main-menu stable pair as broader proof.
For interaction, provide a semantic guest-input path rather than coordinate
clicking. No renderer defect was isolated by this cycle.
