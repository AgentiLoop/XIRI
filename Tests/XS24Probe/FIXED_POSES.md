# Depth-24 fixed-pose diagnostic

## Result — December 21, 2026

Four orthographic poses at 0, pi/2, pi and 3pi/2 passed
`check_fixed_poses.py`. Each had two identical drawable captures, 14,580
orange-red pixels and 3,240 green pixels. Each pose matched 203,634 analytic
interior/background pixel samples with zero mismatches. The remaining 3,366
pixels are within the explicitly excluded two-pixel silhouette-edge band;
this accommodates raster edge rules and cone tessellation, not missing objects.
All pixels must still be black, orange-red or green. The camera scale is
specified by the scene, never fitted to the screenshot.

This is **four stable static poses**, not completed live-animation validation,
OpenGL conformance, physical-hardware equivalence or a production renderer fix.
The earlier nine animated captures still fail their strict checker. Static
success is consistent with incomplete single-buffer redraw captures, but does
not establish that as the cause or rule out animation-specific errors.

## Scene and oracle

The zero-angle scene sent to guest `/tmp/xiri-pose0.iv` was:

```text
#Inventor V2.0 ascii
Separator {
  OrthographicCamera { position 0 0 8 height 5 }
  LightModel { model BASE_COLOR }
  Rotation { rotation 0 0 1 0 }
  Material { diffuseColor 1 0.15 0.05 }
  Cube { width 3 height 0.6 depth 0.2 }
  Translation { translation 1 0.8 0 }
  Material { diffuseColor 0.05 1 0.2 }
  Cone { bottomRadius 0.4 height 1 }
}
```

Other poses replaced only the rotation angle with 1.5707963267948966,
3.141592653589793 and 4.71238898038469. Each was opened in a separate ivview.
The projected silhouettes are a rectangle with corners (+/-1.5,+/-.3)
and a triangle with vertices (.6,.3), (1.4,.3), (1,1.3), rotated about the
origin. The 450-pixel drawable height and camera height 5 give 90 pixels per
world unit. Samples use pixel centers. Expected output colors are the observed
IRIX gamma-ramped values (255,83,42) and (42,255,99), not a separate DAC test.

The existing diagnostic library copy `/tmp/xiri-single-lib/libInventorXt.so.2`
was selected with LD_LIBRARY_PATH for each launch; the variable was unset
immediately afterward. This is the same temporary single-buffer constructor
modification documented in XS24.md, not an installed-library change. The
existing uncommitted renderer and headless host process PID 51424 were used.
No source renderer changes or session restarts were performed in this step.

After each launch, 2,500 million guest instructions were allowed before the
window-tree query, followed by two captures separated by 1,000 million
instructions. Equality was tested, not assumed from the waits. These waits
are not an application completion signal. Captures for one pose finished
before opening the next viewer. No old viewer was killed.

The four drawable IDs were 0x2400078, 0x2800078, 0x2c00078 and 0x3000078.
Queries after the sequence reported depth 24, TrueColor visual 0x2e,
IsViewable, 460 x 450 at (30,30) for all four. Pose zero was also queried
before launching the other poses. IsViewable alone does not establish
unobscured content; the per-pose analytic image comparison is essential.

## Evidence and reproduction

Temporary evidence directory (not durable):
`/var/folders/9j/56n25wvx4ll3yq5s58tj83_80000gn/T/xiri-fragment-fixed.i2u_pzc2`.
It contains `pose0-0.png` through `pose3-1.png` (two captures per pose),
`pose0-window.txt` through `pose3-window.txt`, `fixed-poses-result.txt`, and
`run.log`. The result text also contains a Pillow getdata deprecation warning;
validation exited successfully. The original default-camera static scene was
captured separately as `static0-0.png` and `static0-1.png`; it is not used by
the analytic checker.

From the project root with Pillow installed:

```sh
python3 Tests/XS24Probe/check_fixed_poses.py --self-test
python3 Tests/XS24Probe/check_fixed_poses.py /path/to/evidence-directory
```

The oracle self-test accepts four generated analytic poses and rejects unstable
pairs, wrong pose, missing cone, stray background pixel and unexpected color.
The existing animation checker also verifies depth/class/viewability, bounds,
color presence and changes between the fixed poses. It does not turn these
separate static scenes into evidence of a live animation.

Release build and all 224 package tests passed at local December 21, 2026
20:38:28. Logs: `/tmp/xiri-cycle3-build.log`, `/tmp/xiri-cycle3-tests.log`.
Oracle implementation commit: 7c5a1f7. Existing renderer edits were not staged.
No parity folders were supplied or identified in the carried-forward records;
no mirroring was performed.

Next: add an actual guest-frame completion capture boundary or an explicitly
stepped animation protocol, then validate complete animated frames. System
Tour, buttonfly and broader GL features remain unverified by this diagnostic.
