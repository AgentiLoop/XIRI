# XIRI

**An SGI IRIS Indigo emulator for macOS, written in Swift.**

XIRI recreates the IP20 workstation with a MIPS R4000 processor, its DSP56001 audio system, Ethernet, file-backed SCSI storage, keyboard and mouse input, and a native Mac display window. Explore the Indigo's graphics environment with LG1 Entry graphics or the experimental 24-bit XS24/GR2 implementation.

[Website](https://xiri.xcf.ai) · [Source](https://github.com/AgentiLoop/XIRI) · [Issues](https://github.com/AgentiLoop/XIRI/issues) · [MIT license](LICENSE)

> **Early development.** XIRI is not a complete hardware implementation or a conformant OpenGL implementation. Selected IRIX 5.3 applications and depth-24 rendering probes have been exercised; that is not a guarantee that every application works. Supply your own firmware and operating-system images.

## Download

Get **XIRI.app** from the [latest release](https://github.com/AgentiLoop/XIRI/releases/latest), for Macs with Apple silicon and macOS 13 or later. It is signed and notarized. Unzip it, drag it to Applications, and go on with [The Mac app](#the-mac-app). You need your own boot PROM image and IRIX.

## Build and test

Requires macOS 13 or later and a Swift 6 toolchain. The package provides the `XIRI` library and the `xiri` executable ([Package.swift](Package.swift)).

```sh
git clone https://github.com/AgentiLoop/XIRI.git
cd XIRI
swift build -c release
swift test -c release
```

The processor runs common instructions in a fast loop and leaves the rest to a slower, exact one. `Tests/ProcessorComparison` runs a whole machine both ways and compares registers, TLB and memory; its first lines say how to build it.

Floating point follows IEEE 754 in all four rounding modes. The exceptions are reported in the FPU's control register as on the R4000, and interrupt where a program enables them, so IRIX can send `SIGFPE`. What a real R4000 leaves to the operating system (denormalized numbers, not-a-numbers) is computed at once with the result IEEE asks for.

The suite has **476 Swift tests**. Diagnostic scripts under `Tests/XS24Probe` have separate self-tests; some require a particular locally supplied guest-library revision. They do not distribute vendor libraries.

## The Mac app

[Download it](#download), or build it yourself:

```sh
App/make-app.sh
open .build/XIRI.app
```

This makes a double-clickable **XIRI.app**; drag it to Applications if you like. It shows your machines. *New Machine* makes one: choose the boot PROM of an Indigo R4000 (IP20) and a hard disk image with IRIX, and press *Start*. Graphics board, memory, CD-ROM drive, shared folder, prints and sound are set in the same window.

- **Closing the window or quitting** offers to save the machine as it is; next time it goes on from there with *Continue*. *Turn Off* is like pulling the plug, so shut IRIX down first.
- **Several machines** can run at once: *Open Another Machine…* in the XIRI menu. Two machines cannot use the same hard disk at the same time.
- Each machine has a folder in `~/Library/Application Support/XIRI/Machines` with its settings, NVRAM, saved state and any disk XIRI made for it.
- *Serial Console* in the Machine menu opens [IRIX's second way in](#the-serial-console).
- *Full Speed* in the Machine menu lets IRIX work as fast as your Mac can, for long jobs. While IRIX only waits, its time still keeps to the clock. The next start is at the speed of a real Indigo again.
- Network boot, port forwarding, diskless machines and the debugging options need the [command line](#run-in-a-visible-window). `XIRI.app/Contents/MacOS/xiri` with options is the same program.
- An app you build yourself is for your Mac's processor and signed only for use on it. Set `SIGN_ID` to a Developer ID identity to sign it with that; `App/make-app.sh release` then also notarizes, staples and zips it.

### Installing IRIX on a new disk

*New > Empty Disk* beside *Hard disk* makes a disk that already has SGI's volume header, so `fx` is not needed. Put an IRIX 5.3 CD that supports the IP20 in the CD-ROM drive, start the machine, and at the PROM's menu choose *Install System Software*, *Local CD-ROM*. Answer `yes` and `y` to make the file system, then enter `go` at the `Inst>` prompt and `quit` when it is done. With the CD "IRIX 5.3 for Indy R4400 175MHz", enter `set rulesoverride on` before `go`: it calls itself incompatible with this machine, but works. The installation took about 15 minutes here at full speed from the command line; in the app, turn on *Full Speed* in the Machine menu for it. Fit the graphics board you want to use before installing.

## Run in a visible window

Use your own IP20 PROM, installed IRIX disk image and a separate NVRAM file. Replace the example paths:

```sh
.build/release/xiri \
  --prom /path/to/ip20prom.bin \
  --nvram /path/to/nvram.bin \
  --disk /path/to/irix.img \
  --video --window
```

**`--window` is required to open a Mac window.** `--video` selects the guest graphics console; by itself it remains headless. Click inside the window to capture the mouse; Escape releases it. Add `--full-speed` to let the guest work as fast as the Mac can.

For the experimental XS24 board, use an IRIX installation configured for that board:

```sh
.build/release/xiri \
  --prom /path/to/ip20prom.bin \
  --nvram /path/to/xs24-nvram.bin \
  --disk /path/to/xs24-irix.img \
  --xs24 --video --window
```

Back up disk and NVRAM images first. Use separate copies for separate running instances: do not attach the same writable disk to two emulators. Installation and filesystem formatting modify the selected guest image.

### Without a graphics board

`--no-graphics` leaves the graphics slot empty, as in the server version of the Indigo. The PROM menu and IRIX's login are then on serial port 1, the terminal XIRI runs in:

```sh
.build/release/xiri --prom /path/to/ip20prom.bin --nvram /path/to/nvram.bin --disk /path/to/irix.img --no-graphics
```

Add `--window` to have that [serial console](#the-serial-console) in a window instead, with the same menus as a machine with a screen. In the app, choose *None* under *Graphics*: IRIX then starts by itself, because the app also moves the PROM's console to the serial port. It moves it back when you choose a board again.

On the command line that setting is yours. While the NVRAM's `console` is `g`, the PROM stops at its menu (choose 1 to start IRIX); after `setenv console d` in the command monitor it starts by itself.

For a directly loaded kernel, use `--kernel /path/to/kernel` instead of a PROM. Run `.build/release/xiri --help` for all options.

## Graphics status

### LG1 Entry graphics

The LG1 implementation includes the REX raster engine, VC1 display controller, color mapping and graphics DMA. The project has exercised the IRIX graphical desktop, X clients and selected IRIS GL programs. It is not validated against every behavior of a physical Indigo.

### Experimental XS24 / GR2

The current model decodes graphics commands and transforms vertices in Swift, and draws all 2D and 3D pixels in a Metal compute shader (`ExpressGraphicsMetalRenderer.swift`); `--software-render`, or a Mac without a suitable GPU, uses the matching CPU path. Downloaded HQ2/GE microcode is stored, **not executed**. Coverage includes window clipping, matrices, basic geometry, fragments, glyphs, pixel DMA and completion-latch regression tests.

Retained validation reports describe:

- [System Tour main-menu rendering](Tests/XS24Probe/SYSTEM_TOUR.md), including the original strict OCR failure and its separate follow-up.
- [Depth-24 context capabilities](Tests/XS24Probe/CONTEXT_CAPABILITIES.md) and [renderer identity](Tests/XS24Probe/RENDERER_IDENTITY.md).
- [Occlusion](Tests/XS24Probe/OCCLUSION.md) and [screen-door transparency](Tests/XS24Probe/TRANSPARENCY.md), not blended-alpha validation.
- [Nine ordered, gated animation states after guest glFinish return](Tests/XS24Probe/FINISH_ANIMATION.md), not continuous-animation or independent completion proof.
- [Buttonfly animation observations](Tests/XS24Probe/BUTTONFLY_ANIMATION.md).

**3D drawing:** blending with every GR2 factor, dithering of 12-bit and narrower colour, wide, stippled and smoothed lines, point sizes, user clip planes, concave polygons, local lights, spotlights, two-sided materials, fog, depth cueing, and pixel rectangles in both directions. GR2 has no texture unit and a plain XS24 no Z-buffer: IRIX's own libraries texture and depth-test on the CPU and send finished pixels, which XIRI draws. IRIX 5.3's Electropaint and textured, transparent, fogged and spotlit Inventor scenes send no command XIRI refuses, and the 5.3 million command words recorded from them give the same pixels in Metal and in software. The board also evaluates NURBS curves and surfaces itself: IRIX's `nurbscurve` draws through it, and surfaces sent to it match those IRIX evaluates on the CPU pixel for pixel. Not modelled: IRIS GL's volume and CMYK pixel modes; a scan of `libgl.so` and `libGLcore.so` found no other unsupported command.

**X drawing:** every command found in IRIX 5.3's X driver for the board is carried out. Points, lines, dashes and arcs give the same pixels as the X server's own software drawing, also where windows cut them; [Tests/XServerDrawing](Tests/XServerDrawing/drawing.py) repeats the comparison.

**Z-buffer option:** `--xs24z` instead of `--xs24` fits SGI's Z option, 24 more planes a pixel. The same IRIX installation finds it (`GR3-XS24 with Z-buffer` in `hinv`) and leaves depth to the board: a small Inventor scene took 28,584 board accesses instead of 788,822 and looked the same, bar slight shade differences in 439 pixels. The planes also hold four bits of stencil (depth then has 20 bits), or IRIS GL's `zdraw` picture. Pixel rectangles are not depth-tested, a model choice.

**Still unverified:** continuous 24-bit animation correctness, complete guest completion semantics, double-buffered OpenGL against a real Indigo, comprehensive input/navigation and full OpenGL conformance. The `trace_finish.py` diagnostic is work in progress: its host self-test passes, but its new guest trace has not been completed.

See [XS24.md](XS24.md) for the development record. Reports describe specific test setups and may reference local temporary evidence that is not bundled with this repository.

## Sound

The Indigo's audio processor, a Motorola DSP56001, runs the guest's own DSP programs. With `--window` the Mac plays the result; `--no-sound` turns that off, and `--record-audio out.wav` (or the control command `record out.wav`) saves it.

- **The startup tune is the PROM's own**, synthesized by the DSP program in your PROM image, not a recording.
- **IRIX 5.3** reports `Iris Audio Processor: revision 10`, loads `/usr/etc/audio/hdsp.lod` and plays sound files. Recordings of 16 kHz and 44.1 kHz stereo files match the files, scaled by the output level.
- An installation made without audio creates its `/dev/hdsp` files during the first start; sound works from the second one, or after `/usr/etc/audio/dsploader -a /usr/etc/audio/hdsp.lod`.

### Sound input

`--audio-input` connects something to the Indigo's microphone and line jacks; without it they are silent, and the Mac's microphone is never opened.

| Argument | What the guest hears |
| --- | --- |
| `song.wav` | a sound file of any kind macOS can read, repeated |
| `microphone` | the Mac's default input; macOS asks for permission first |
| `microphone:BlackHole` | the input whose name contains that text |

`listen` in a control file changes it while running, and `audio` prints the state of the audio system. In IRIX, `apanel` chooses the jack and the input level, and `recordaiff`, `recordaifc` or Sound Editor record.

The input goes through IRIX's own DSP program: line recordings at 8 to 48 kHz match the source at 80 dB or better, each channel in its place, and the microphone is mono as on the real machine. At the level IRIX starts with, the source's full scale is the recording's.

### Digital audio

The Indigo's coaxial digital jacks carry samples bit for bit, with the rate in their channel status.

- `--digital-input cd.wav` connects a sound file as a digital source. At 32, 44.1 or 48 kHz the guest gets its samples unchanged, up to 24 bits, at the file's own rate; other files are converted to 48 kHz.
- `--digital-input loopback` runs a cable from the guest's digital output to its input.
- `--digital-output out.wav` saves the digital output as 24-bit files. A change of rate starts `out-2.wav` and so on.

The control commands are `digital-in` and `digital-out`. In IRIX, `apanel -source digital` selects the input. IRIX labels a recording with the rate set in `apanel`, not the one arriving, so give `recordaiff` the source's rate with `-r`. A source at 44.1 kHz also lowers the startup tune a little: the PROM clocks it from the digital receiver.

Not modelled: validity and user bits. The behaviour was read from the programs that drive the hardware and has not been compared with a real Indigo.

## Network

The Indigo's Ethernet is connected through the Mac with ordinary sockets: no administrator rights, no setup on the Mac. TCP, UDP, DNS and ping go out; `--no-network` unplugs the cable.

| Address | What it is |
|---|---|
| 10.0.2.2 | The Mac itself, and the router. Services listening on the Mac's loopback address are reachable here |
| 10.0.2.3 | Name server (passes requests to the Mac's) |
| 10.0.2.15 | The address to give the guest |

IRIX 5.3 has no DHCP. A freshly installed system needs these two commands as root, then a restart:

```sh
sed s/192.0.2.1/10.0.2.15/ /etc/hosts > /tmp/h; cp /tmp/h /etc/hosts
echo nameserver 10.0.2.3 > /etc/resolv.conf
```

The default route needs no configuration: IRIX's `routed` learns it from the emulator's RIP announcements. Old `ftp` clients work without a passive mode; their active transfers are turned into passive ones on the way.

Connections *to* the guest need a forwarded port. `--forward 2323:23` lets `telnet 127.0.0.1 2323` on the Mac reach IRIX; only programs on this Mac can use it. **IRIX 5.3 is decades out of date and has accounts without passwords**, so think before exposing it further.

### Booting and installing over the network

`--netboot <folder or image>` makes the router a boot server: BOOTP, TFTP and the remote shell IRIX installs software through. It offers the files of a folder, or of an SGI disk or CD image, which it reads itself (EFS, which macOS cannot mount). Without the option there is no boot server.

**Install IRIX 5.3 without a CD drive:** start with `--netboot "IRIX 5.3.img"` and a labelled disk, press Esc at startup, and choose *Install System Software*, then *Remote Directory*:

| Question | Answer |
|---|---|
| Your IP address | 10.0.2.15 |
| Name of the remote host | 10.0.2.2 |
| Remote directory | /dist |

`inst` then finds its distribution by itself.

**Boot one file:** in the PROM's command monitor, `boot -f bootp()unix root=dks0d1s0` loads `unix` from the root of the folder; `boot -f bootp()/dist/sa(sashARCS)` starts the standalone shell from a CD. In IRIX, `tftp 10.0.2.2` and `rsh 10.0.2.2 ls -l /` reach the same files.

Everything is read-only. No program of the Mac runs for the guest: the remote shell knows `ls`, `dd`, `cat` and `echo`, carries them out itself, and follows links only inside the folder.

### Sharing a folder of the Mac

`--share ~/Indigo` lets IRIX read and write a folder of the Mac; `--share ~/Indigo:ro` only read. In IRIX, as root, with the network set up as above:

```sh
mkdir /mac
mount -o private,actimeo=1 10.0.2.2:/mac /mac
```

To have it at every start, put the `mount` line into a file `/etc/rc2.d/S99mac`. A machine started with `--diskless` mounts it by itself.

- Every user of the guest has your rights in the folder, whatever `ls -l` says of owners. Files the guest makes are yours, and other users of the Mac cannot write them.
- Nothing outside the folder can be reached. Links are shown as links; one that leads out of the folder leads nowhere, or to IRIX's own files.
- What the Mac changes shows in IRIX after about a second (`actimeo=1`).
- Where the Mac's volume does not tell `Makefile` from `makefile`, making the second fails with "File exists" rather than overwriting the first.
- Accented names appear in IRIX's ISO 8859-1; names that do not fit it stay in UTF-8. No device files or pipes; files up to 2 GB; `private` keeps file locks inside the guest.

### Without a disk

`--diskless` runs an Indigo that has no disk at all. IRIX starts over the network from an installed disk image, as SGI's diskless workstations did from a server:

```sh
.build/release/xiri --prom /path/to/ip20prom.bin --diskless /path/to/irix.img --video --window
```

- **The image is only read.** What the machine changes goes to a folder beside it, `irix.img.changes`, and is there again at the next start. Delete the folder to begin anew.
- **Several machines can share one image** at the same time. Give each a folder: `--diskless-changes /path/to/second`.
- **No setup:** a new machine gets its own NVRAM in that folder, already set to start over the network, and the address 10.0.2.15. With `--nvram` the PROM's settings are yours; XIRI says which it needs.
- The image needs an IRIX with `/usr` on the root file system, installed for the graphics board you use. Shut IRIX down properly before using its disk this way. Once the image has been changed, by starting IRIX from it for example, a folder made for its old state is refused.

The kernel of IRIX 5.3 has the client side built in; the NFS product is not needed. XIRI answers its bootparams, mount and NFS version 2 calls and provides 128 MB of paging space. File locks work within the machine. If XIRI is stopped without a shutdown, files are as they were last written; there is no `fsck`.


Not included in the network: incoming UDP, IPv6, and Ethernet bridging to the local network.

## The serial console

*Machine > Serial Console* (⌘T) opens a terminal on the Indigo's first serial port, in the app and with `--window`. IRIX has a login there whatever its graphics screen is doing, and expects the VT100 that this is, so `vi` and other full-screen programs work: press Return at `TERM = (vt100)`.

- It listens from the start, so the window also shows what came before you opened it. Scroll, or use Page Up, Page Down, Home and End, to look back up to 10,000 lines.
- Drag or double-click to mark text, then ⌘C; ⌘V types the Mac's text. Neither needs the network.
- It always has 80 columns and 24 lines; a larger window has larger characters.
- A saved machine keeps the text. Closing the window changes nothing in IRIX.

With the command line, the terminal XIRI runs in is connected to the same port.

## Copy and paste

Text goes both ways between the Mac and the IRIX desktop, with nothing to install in IRIX.

- **⌘C** (*Edit > Copy*) copies the text marked in IRIX to the Mac.
- **⌘V** types the Mac's text on the SGI keyboard, wherever the guest reads keys: the login panel, a text console, the boot PROM. It needs no network. Accents and other characters an SGI keyboard lacks become plain letters. Escape stops a long text.
- **In IRIX, paste the Mac's text** with the middle mouse button (`xwsh`, `xterm`) or a program's own *Paste* command. Accents arrive as they are; IRIX of this time has the Latin-1 characters.
- Text copied to the X clipboard in IRIX is on the Mac's clipboard as soon as you switch to another Mac program. SGI's `xwsh` and `jot` do not use that clipboard, only marked text, so take ⌘C for them.

All but ⌘V needs a [network address](#network) in IRIX and a user who has logged in: XIRI joins the desktop as an X program, which IRIX 5.3 allows from any computer after a login (`xhost +`). After `xhost -` it no longer can.

The Mac's text is only offered when you enter XIRI's window, and read when a program in IRIX pastes it. Text a password manager marks as secret is not offered; ⌘V still types it. `--no-clipboard` keeps the two sides apart. Without a window, the control file has `copy <file>`, `offer <file>` and `paste <file>`. Pictures and files do not go across; use [`--share`](#sharing-a-folder-of-the-mac) for files.

## Printing

A printer is connected to the Indigo's parallel port. What IRIX prints becomes a PDF in `Documents/Indigo Prints` on the Mac, one for each print request; *Show Prints* in the Machine menu opens the folder.

Set the printer up once in IRIX. Either open the Printer Manager (`printers`) as root and choose *Add…*: any name, connection *Local*, type *Generic PostScript (Face Down Pages)*, then *Parallel* and *Built In*. Or, as root:

```sh
/usr/lib/lpshut
/usr/lib/lpadmin -pmac -mgpsinterface -v/dev/plp
/usr/lib/lpadmin -dmac
/usr/lib/lpsched
/usr/lib/accept mac; enable mac
```

Then `lp file` prints text, PostScript and SGI images, and so do programs that print through `lp`. IRIX puts a page with your name in front; `lp -onobanner` leaves it out. Without any setting up, `cat file > /dev/plp` prints as well.

- PDF needs [Ghostscript](https://www.ghostscript.com) (`brew install ghostscript`), because macOS no longer reads PostScript. Without it, or when it cannot read a document, the file stays PostScript (`.ps`). Plain text needs nothing. Data for other kinds of printer is kept as it came (`.prn`).
- `--printer ~/Prints` or *Choose Folder for Prints…* uses another folder. `--printer mac` prints on paper with the Mac's default printer and `--printer mac:<queue>` with another (`lpstat -e` lists them); what it does not take goes to the folder.
- `--printer none` pulls the cable. IRIX then waits until there is a printer again: `printer <folder>` in the control file.
- A cancelled request may leave a file with the part that was already sent, as paper would.

The port is emulated from what IRIX's own driver does with it and has not been compared with a real Indigo. SGI's drivers for other printers were not tried.

## Saving and resuming

A running machine can be put away and go on later exactly where it was, in the middle of whatever it is doing. *Save State…* in the Machine menu keeps it in a folder, `name.xiristate`; *Save State and Quit…* also ends XIRI. To go on:

```sh
.build/release/xiri --resume name.xiristate --window
```

- A saved machine brings its own hardware, disks, CD, network setup and shared folder, so leave out `--prom`, `--disk` and the like. It needs the PROM file in its old place. Give window, sound and debugging options as always.
- *Restore State…* goes back to a saved machine within a running one that is built the same. Without a window, use `save <folder>` and `restore <folder>` in the control file.
- **Hard disks go back too.** Each folder holds a copy of the disk as it was; on an APFS volume that takes no time and little room. If the disk has been written since, it gets its old content back, and the newer one is kept beside it as `disk.img.before-<date>`. Delete those when you no longer need them.
- Connections to other computers end, as if those had restarted. The shared folder shows the Mac's files as they are now.
- IRIX's clock goes on from the time of saving. Set it with `date` if that matters.

Machines started with `--diskless` cannot be saved. A new version of XIRI may refuse older saved machines; shut IRIX down properly for anything you want to keep for long.

## Changing CDs

A disc can be changed while IRIX runs. Start with `--cdrom image.iso`, or with `--cdrom empty` for a drive without a disc: IRIX looks for drives only when it starts. Then

- choose *Insert Disc Image…* in the CD-ROM menu,
- drop an image on the window, or
- without a window, append `insert /path/to/image.iso` to the control file.

IRIX mounts SGI (EFS) and ISO 9660 discs on `/CDROM` by itself after a few seconds. To take a disc out, enter `eject` in IRIX. While a disc is mounted IRIX keeps the drive locked, so XIRI refuses to change it from the Mac unless you insist: *Take It Out Anyway*, or `eject force` in the control file. IRIX then needs up to 45 seconds to notice.

With ISO 9660 discs, the first `eject` in IRIX 5.3 can say "Unable to eject"; a second one works. IRIX looks at the drive before its own ISO 9660 program has let go of it.

Images are plain sector files (`.iso`, `.img`, raw 2352-byte `.bin`) or CUE sheets (`.cue`) with their files, data and audio tracks alike.

### Audio CDs

Insert a **folder of songs** and it becomes an audio CD: any sound files the Mac can read, in the order the Finder lists them by name, up to 99 tracks and 99 minutes. A single song or a `.cue` sheet works too. IRIX 5.3 has two players for it, on the CD-ROM drive you started with:

- **`cdman`** reads the samples from the disc and plays them through the Indigo's own audio hardware, bit for bit up to its digital output. It can save them to a file.
- **`cdplayer`** lets the drive play by itself. You hear the drive's headphone jack through the Mac. `--audio-input cdrom` (or `listen cdrom` in the control file) also runs a cable from the drive to the Indigo's line input, for recording in IRIX: choose the line input in `apanel`.

One player at a time can use the drive, and `cdplayer` refuses a disc that starts with a data track. `--record-audio` saves the Indigo's sound, so `cdman` but not `cdplayer`. Songs at 44.1 kHz and 16 bits are unchanged; others are converted. Not modelled: CD-TEXT, catalogue numbers, and further indexes within a track.

## Tapes

XIRI can fit a DAT drive, which IRIX 5.3 has a driver for: turn on *Tape drive* in the app's settings, or start with `--tape backup.tap` (or `--tape empty`). A file that is not there becomes a new tape. IRIX makes the devices `/dev/tape` (rewinds when closed) and `/dev/nrtape` (does not) as it starts; if they are missing, run `cd /dev; ./MAKEDEV tape` as root. Then, for example:

```sh
tar cv /usr/people          # to the tape; tar tv lists it, tar xv brings it back
Backup /usr/people          # SGI's script around bru; List_tape, Restore
dump 0ufC /dev/tape 2000m / # the whole disk; restore xf /dev/tape ./etc/passwd
mt status; mt fsf 1; mt unload
```

- *New Tape…*, *Insert Tape…* and *Eject* are in the Tape menu while the machine runs, or `tape <file>` and `tape-eject` in the control file. A tape holds 2 GB; programs ask for the next when it is full.
- Tapes are files in the `.tap` format of the SIMH simulators, so images made by others can be read, too.
- **Any other file is a tape that can only be read.** `tar --format ustar -cf stuff.tar folder` on the Mac, inserted as a tape, comes out with `tar xv` in IRIX, without a network.
- A tape that is locked in the Finder is write-protected.
- A saved machine goes on in the middle of a backup, but does not keep a copy of the tape. If the tape has been written from the start since, IRIX is told that it was changed.

The drive has one partition and does not play music. It follows the SCSI-2 standard and what IRIX's driver asks for, and has not been compared with a real one.

## Debugging and automation

Serial port 1 is attached to the terminal; Ctrl-] exits terminal input. Useful options include:

| Option | Purpose |
|---|---|
| `--cdrom /path/to/install.iso` | Attach a guest install CD image, a folder of songs, or `empty` for a drive without a disc |
| `--tape /path/to/backup.tap` | Fit a tape drive with this tape in it, or `empty` |
| `--resume /path/to/name.xiristate` | Go on with a saved machine |
| `--memory 64` | Set main memory in MB: 16, 32, 64, 128 or 256 |
| `--dump-state` | Print processor and device state on exit |
| `--instructions N` | Stop after a bounded instruction count |
| `--screenshot /absolute/path/image.png` | Save the display on exit |
| `--control /path/to/control.txt` | Consume appended control commands |
| `--forward 2323:23` | Lead a TCP port of this Mac to the guest |
| `--netboot /path/to/folder-or-image` | Boot or install the guest over the network |
| `--share /path/to/folder` | Share a folder of the Mac with the guest, as `/mac` |
| `--printer /path/to/folder` | Where prints go; `mac` for paper, `none` for no printer |
| `--diskless /path/to/irix.img` | Run without a disk, from an image that is only read |
| `--record-audio /path/to/out.wav` | Save the sound output, 48 kHz stereo |
| `--trace-bus` | Report unclaimed bus accesses |

Headless runs are useful for regression testing, but omit `--window` only intentionally. Control-file commands include `wait`, `type`, `serial`, `shot`, `copy`, `offer`, `paste`, `save`, `restore`, `insert`, `eject`, `tape`, `tape-eject`, `printer`, `record`, and `gr2log`. See the CLI help for syntax and units. A screenshot or a returned finish call alone does not prove a complete, correct frame.

## License and guest software

XIRI is **MIT licensed**; see [LICENSE](LICENSE) and the provenance notes in [NOTICE](NOTICE). The license covers this project's code and documentation, not SGI firmware, IRIX, third-party applications, or their trademarks. ROMs, installed operating systems, disk images and vendor libraries are not included. Use only images you have the right to use.

XIRI is an independent project and is not affiliated with Silicon Graphics.

## Sister projects

[BeigeBox](https://bb.xcf.ai) · [MacXT](https://macxt.xcf.ai) · [MacMiga](https://macmiga.xcf.ai) · [Macxine](https://macxine.xcf.ai) · [HFSit](https://hfsit.xcf.ai)
