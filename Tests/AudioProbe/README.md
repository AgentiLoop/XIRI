# Audio probes

Tools used to work out and check the audio system. Bring your own disk image; nothing from IRIX is included.

- `read_efs_image.py IMAGE walk` lists an installed IRIX disk; `read_efs_image.py IMAGE DIR /path...` copies files out. Read-only.
- `disassemble_dsp56001.py hdsp.lod e000 f000` disassembles a Motorola `.lod` file.
- `compare_recording.py FILE.aiff RECORDING.wav` finds an uncompressed AIFF in a recording made with `record`, and reports correlation, gain and residual (needs numpy).

Results on December 22, 2026, IRIX 5.3, output level 128 of 255 (gain 0.502): `action.aiff` (16 kHz stereo) correlation 1.00000, residual -62 dB, headless and live; `tag2.aiff` (44.1 kHz stereo) 0.998 headless and 0.999 live. Most of that residual is expected from the linear conversion of 44.1 kHz to the recorder's 48 kHz.

The DSP core was also run against the DSP56003 package on 330,000 random single instructions. They agree except where that package changes the condition codes for TFR and NEG, and in what a move stores when it saves an address register through itself with an update.
