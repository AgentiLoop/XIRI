# Live Showcase movement presentation validation

## December 22, 2026 — updated mitigation deployed

Scope: suppress temporary cyan/stale-pixel host-window images when the Showcase
Master Gizmo moves over the Presentation.sc document. Completely black flashes
are acceptable. This validates the host presentation mitigation, not corrected
SGI rendering semantics or continuous-frame/hardware correctness.

The tested production changes are e72aa12 and 6eedba9; the strict native capture
checker is b2df4a3. The release executable deployed for this run has SHA256
`bd27d3d9918a9c72ba5e1db000eed4042c3f064a1a7f095e010ebd9c04955dfc`.

## Deployment and session preservation

The disposable guest formerly hosted by PID 85138 was shut down with
`/etc/shutdown -y -g0 -i0`. Serial output stopped during shutdown; a native
window capture, read through Vision OCR, reported "Okay to power off the
system now." Only then was the host control `quit` appended. The old host
process exited before copying disk.img and nvram.bin to cycle5-clean-* backups.
No copy of an actively changing guest disk was used as a consistent snapshot.

The updated executable was launched as PID 86477, native window 49845, with
`--xs24 --video --window --full-speed` on the same disposable disk/NVRAM.
Original images and unrelated sessions were not targeted. The recovery disk
was not attached to the new process. A fresh control5.txt avoids replaying old
commands; serial5/control.txt and run.log point to control5.txt and run5.log.
The TERM trigger was `TERM =vt100\n`, avoiding the earlier first-equals split.

Session/evidence directory:
`/var/folders/9j/56n25wvx4ll3yq5s58tj83_80000gn/T/xiri-presentation-live-cuvavp2h`

The persisted document /var/tmp/Presentation.sc survived the clean restart.
4Dwm and Showcase were launched; actual Showcase child PID 390 and Master
Gizmo PID 391 were observed. Temporary movement helpers were reconstructed
from the guarded xwininfo build, with guest size/checksum verification before
execution. Installed binaries were not modified. Client 0x2400063 was confirmed
viewable at (350,200), size 279x574. Status client 0x180007b was moved to
(1200,950), confirmed by xwininfo. Screen saver was disabled with xset s off.

## Live evidence

Both runs used capture_native_moves.py, native-window screenshots without the
macOS title bar, acknowledged semantic XMoveWindow helpers, and two separately
captured settled reference endpoints. Helpers alternate (350,200)/(700,200).
No graphics tracing was enabled during capture.

| Evidence subdirectory | Moves | Samples | Non-endpoint nonblack artifacts | All-black samples | Exact final targets |
| --- | ---: | ---: | ---: | ---: | ---: |
| native-cycle5 | 12 | 480 | 0 | 3 | 12/12 |
| native-cycle5-repeat | 24 | 720 | 0 | 0 | 24/24 |

All 1,200 samples and both result.json files were retained. The first run's
three black samples occurred during move 0 at approximately 2.221, 2.521 and
2.762 seconds after dispatch; the move subsequently reached its exact target.
First-run capture durations ranged from 9.337 to 10.984 seconds per move.
The two runs' corresponding endpoint images match exactly (zero differing
pixels). This exercises blanking and recovery, not merely a synthetic gate.

Compared with the prior session's native-samples references, each new endpoint
differs by 144 Retina pixels, confined to x=2536..<2560, y=1928..<1950. No claim
is made about the cause of that small difference. The live final OCR identifies
"IRIS Showcase 3.3 : Presentation.sc (Page 1 of 1)", "Showcase Master Gizmo",
and Tour content. OCR is not an independent glyph or complete image oracle.

The prior six-move evidence remains unchanged: moves 2 and 4 each contained
nine rejected artifact samples. The revised checker did not reclassify those
artifacts as acceptable black flashes.

## Acceptance and limits

The reproduced two-position Showcase movement scenario passes the requested
sampled acceptance criterion: exact endpoints or strictly black images only,
with every move finishing at the intended endpoint. The updated session is
left running at the second endpoint for use.

Screenshots can miss intervening frames. These results do not prove every
possible drag, scene, load, or timing is artifact-free. The gate remains a
host heuristic: a sufficiently long quiet gap can release unfinished content,
and continuous changes can keep the host view blank. Physical SGI correctness,
continuous capture, and general OpenGL conformance are outside this result.

Recovery evidence also includes launch5.json (arguments/hash/PID), transfer5.txt,
run5.log, /tmp/xiri-cycle5-tree-ready.txt, and /tmp/xiri-cycle5-final.png.
No parity folders were supplied; a scan of .agent JSON keys found none.

## December 22, 2026 — windows opening and closing over Showcase

Cause, seen in raw frames: the X server switches the display ID of uncovered
pixels before anyone paints them, so eight-bit indices are shown as 24-bit
colour (index 0x37 as RGB 55,0,0). Showcase then clears and redraws its whole
page. `ExpressGraphicsExposureHold` keeps the last shown colour of such pixels
until the repaint settles; the guest's pixels, readbacks and `shot` files are
not affected. It needs the Metal scanout; without Metal frames are not held.

Test: disposable clone, windowed, two busy guest processes, tour page
mainmenu.sc31, xterm closed over it three times, `screencapture` about every
0.1 s. Samples with more than 200 pixels of neither the old nor the final
picture, before / after the change: closes 7 / 3, opening 28 / 34. The 3 are one
close showing the emptied xterm in plain grey; those while opening are the plain
grey page, apart from two samples with 1,529 to 7,129 pixels. Coloured
unfinished frames (over 1,000 non-grey pixels): 4 / 0. Sampling can miss frames.
