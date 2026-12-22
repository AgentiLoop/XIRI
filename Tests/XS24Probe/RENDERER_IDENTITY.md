# Live renderer identity — cycle 14

## Result

The live context reports vendor **SGI**, renderer **GR3-XS24**, and version
**1.0 Irix 5.3**. Two complete records agree in both before/after snapshots.
These are identity strings, not a trace of depth execution, GLX directness,
or a claim that the emulator implements all functionality of that platform.
The unresolved 23-bit context depth versus no hardware Z-buffer distinction
from cycle 13 remains unresolved.

Guest viewer 1189 uses drawable 0x6800078. Before/after xwininfo verifies
24-bit TrueColor visual 0x2e, IsViewable, 460x450 at (30,30). Both captures
pass 203,416 analytic occlusion samples with zero mismatches and no pair
changes. All 207,000 drawable pixels match cycle 13. This is a diagnostic
non-regression check, not new animation coverage.

## Probe

Implementation commit: 926cfbd, `query_identity.py`. The probe preserves
glFlush and uses the exact-build single-buffer constructor changes inherited
from make_frame_gate.py. It queries GL_VENDOR, GL_RENDERER and GL_VERSION.
The three enumerants were checked against the retained cycle-13 Khronos
OpenGL-Registry xml/gl.xml. A separate attempt to retrieve the Khronos Wiki
GLAPI/glGetString reference returned HTTP 403 via urllib. No subsequent web
search is evidenced in the retained tool history; the prior claim of successful
retrieval and semantic verification is retracted.

The locally extracted IP12GR2 libGLcore.so has SHA-256
`0148b9b01abb053d97a092acca01494549a1c675e4e924dc7b3b0a1fa11e9f88`.
Its glGetString symbol at 0x0dbdedb8 loads the function pointer from 0x1238,
then jumps through it. The probe uses that same dispatch slot, rather than
an assumed library load address. It requires the exact original InventorXt
and libGLcore digests; this is not portable to other IRIX builds.

Each string field is a cleared 128-byte buffer. Copies stop at NUL or the
bound. The decoder rejects empty strings, missing terminators, non-ASCII,
nonzero padding, incomplete records, unexpected output and inconsistent
records. It accepts only the optional ivview startup line preceding records.
A short syscall write invalidates the record; the hook does not retry writes
or interpret errors as success. It does not call glFinish or release gates.

## Deployment and retained evidence

Existing unchanged cycle-13 fragments were individually read back and their
concatenation checked against the new prefix and suffix before reuse. Only
the new probe fragment was transferred via acknowledged uudecode. Complete
readback of `/tmp/xiri-id14-lib/libInventorXt.so.2` matched all 1,244,812 bytes:
SHA-256 `c64611a2560cd31f16cf7b7cf4b49b1f909bdec73004fcf47c6023635978ec1b`.
The installed libGLcore also matched the exact source before launch.

A separate ivview -q uses process-local LD_LIBRARY_PATH and the unchanged
/tmp/xiri-occlusion12-0.iv scene. Binary stderr /tmp/xiri-id14.log was read
through the read-only EFS helper after sync. Viewer 1189 remains running.
Host 51424 was not restarted. Installed files, original disk images, older
viewers and existing FIFO gates were preserved. No renderer changes staged.

Evidence directory:
`/var/folders/9j/56n25wvx4ll3yq5s58tj83_80000gn/T/xiri-fragment-fixed.i2u_pzc2/cycle14-identity/`

Files include transfer.txt, readback.txt, launch.txt, tree.txt, before.txt,
after.txt, identity.bin, identity-after.bin, result.json, a.png, b.png,
final-processes.txt, core-symbols.txt, dispatch.txt and the local probe.so.
No vendor library is distributed in the repository.

Release build and all 224 tests passed at host-local December 21, 2026,
23:04:22. Probe self-tests passed three library guards and nine malformed
record rejection cases. The live before/after decoder and image checks pass.
Run `python3 Tests/XS24Probe/query_identity.py --decode <binary-log>` to
recheck identity. `--self-test <original-InventorXt> <original-libGLcore>`
checks generator guards and synthetic records; it does not execute guest code.

## Limits and next action

Goal NOT reached. Renderer identity does not prove where depth/fragment work
executes. Next useful work is tracing that execution or addressing a distinct
unverified feature such as transparency, not more identity/static-image probes.
Continuous animation, GPU completion, double-buffering, input/navigation and
full OpenGL correctness remain unverified. No claim of conformance follows
from the reported OpenGL version.

Assumption: one additional temporary diagnostic viewer was permitted. No
parity folders supplied or known; none mirrored. Existing unrelated source
changes were preserved.
