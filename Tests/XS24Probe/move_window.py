#!/usr/bin/env python3
"""Repeat semantic XMoveWindow requests in a disposable IRIX 5.3 guest.

Requires an existing root csh prompt, DISPLAY=:0, and host copies of the exact
xwininfo and libX11 builds below. Installed guest files are only read; helpers
are reconstructed under /tmp. No mouse coordinates or forced repaint are used.
Captures at repeated positions test stability, NOT independent redraw correctness.
Example: python3 move_window.py --session /tmp/session --xwininfo /tmp/xiri-xwininfo
         --libx11 /tmp/xiri-libX11.so.1 --window 0x2400063
"""
import argparse
import hashlib
import json
import re
import struct
import time
import uuid
from pathlib import Path

from serial_transfer import Serial, transfer_commands

MAIN = 0x41dc
BUILDS = {
    "xwininfo": "eb0a09852e3d3fd28c734b1c7ec0d0e2723a7e91a6c0d89210cbd474e8b4c205",
    "libX11": "cab56385ae3d3c967bed0093563106070b377456e1437599e45a23f1767c4aa0",
}
POSITIONS = [(700, 200), (300, 180), (539, 231)]


def guarded(path, name):
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != BUILDS[name]:
        raise ValueError("Unsupported host build: " + name)
    return data


def payload(window, x, y):
    if not 0 < window < 0x20000000 or not 0 <= x < 1280 or not 0 <= y < 1024:
        raise ValueError("Invalid window or on-screen destination")
    code = []

    def ins(op, rs, rt, value):
        code.append(op << 26 | rs << 21 | rt << 16 | (value & 65535))

    def imm(rt, value):
        ins(15, 0, rt, value >> 16)
        ins(13, rt, rt, value)

    def call():
        code.extend([0x0320f809, 0])
        ins(35, 29, 28, 24)

    # Exact xwininfo main prologue/GOT; use only a disposable executable copy.
    ins(15, 0, 28, 0x0fc0); ins(9, 28, 28, 0x4134); code.append(0x0399e021)
    ins(9, 29, 29, -32); ins(43, 29, 31, 28); ins(43, 29, 28, 24); ins(43, 29, 16, 20)
    ins(9, 0, 4, 0); ins(35, 28, 25, 0x80bc); call()  # XOpenDisplay(NULL)
    code.append(0x00408021)
    # Both addresses are from the pinned libX11 dynamic symbols.
    ins(35, 28, 25, 0x80bc); imm(8, 0x0f75ce08 - 0x0f7443d0); code.append(0x0328c821)
    code.append(0x02002021); imm(5, window); imm(6, x); imm(7, y); call()
    code.append(0x02002021); ins(9, 0, 5, 0); ins(35, 28, 25, 0x810c); call()  # XSync
    ins(9, 0, 4, 0); ins(35, 28, 25, 0x80fc); call()  # exit
    return struct.pack(">" + "I" * len(code), *code)


def checksum(data):
    value = sum(data)
    value = (value & 65535) + (value >> 16)
    return (value & 65535) + (value >> 16)


def verify_guest(serial, path, expected):
    # Guest sum is a transfer sanity check, not cryptographic build validation.
    output = serial.send("wc -c " + path + "; sum " + path).decode()
    size = re.search(r"(?m)^\s*(\d+) " + re.escape(path) + r"\r?$", output)
    total = re.search(r"(?m)^\s*(\d+) \d+ " + re.escape(path) + r"\r?$", output)
    if not size or not total or (int(size[1]), int(total[1])) != (len(expected), checksum(expected)):
        raise ValueError("Guest transfer/build mismatch: " + output)
    return output


def geometry(output, position):
    values = []
    for axis in ("X", "Y"):
        match = re.search(r"Absolute upper-left " + axis + r":\s*(-?\d+)", output)
        if not match:
            raise ValueError("Missing xwininfo position")
        values.append(int(match[1]))
    if tuple(values) != position or "Map State: IsViewable" not in output:
        raise ValueError("Window did not reach requested visible position")
    return values


def run(args):
    from PIL import Image
    source = guarded(args.xwininfo, "xwininfo")
    library = guarded(args.libx11, "libX11")
    serial = Serial(args.session, timeout=30)
    tag = uuid.uuid4().hex[:8]
    directory = args.session / ("movement-" + tag)
    directory.mkdir()

    def control(command):
        with serial.control.open("a") as stream:
            stream.write(command + "\n")

    with (directory / "transfer.txt").open("w") as log:
        log.write(verify_guest(serial, "/usr/bin/X11/xwininfo", source))
        log.write(verify_guest(serial, "/usr/lib/libX11.so.1", library))
        serial.send("setenv DISPLAY :0; xwininfo -id " + hex(args.window))
        helpers = []
        for index, (x, y) in enumerate(POSITIONS):
            patch = payload(args.window, x, y)
            expected = source[:MAIN] + patch + source[MAIN + len(patch):]
            helper = "/tmp/xiri-move-" + tag + "-" + str(index)
            for command in transfer_commands(patch, helper + ".patch"):
                log.write(serial.send(command).decode())
            for command in [
                "dd if=/usr/bin/X11/xwininfo of=" + helper + " bs=4 count=" + str(MAIN // 4),
                "cat " + helper + ".patch >> " + helper,
                "dd if=/usr/bin/X11/xwininfo bs=4 skip=" + str((MAIN + len(patch)) // 4) + " >> " + helper,
            ]:
                log.write(serial.send(command).decode())
            log.write(verify_guest(serial, helper, expected))
            serial.send("chmod 700 " + helper)
            helpers.append(helper)

    frames = []
    for step, index in enumerate([0, 1, 2, 0, 1, 2]):
        control("gr2log " + str(directory / (str(step) + ".trace")))
        try:
            output = serial.send(helpers[index] + "; xwininfo -id " + hex(args.window)).decode()
        finally:
            control("gr2log off")
        (directory / (str(step) + ".txt")).write_text(output)
        geometry(output, POSITIONS[index])
        image_path = directory / (str(step) + ".png")
        control("wait 100")
        control("shot " + str(image_path))
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            try:
                with Image.open(image_path) as image:
                    frames.append(image.convert("RGB").tobytes())
                break
            except (OSError, ValueError):
                time.sleep(.1)
        else:
            raise TimeoutError("No complete capture: " + str(image_path))
    result = {"window": hex(args.window), "positions": POSITIONS * 2,
              "repeat_identical": [frames[i] == frames[i + 3] for i in range(3)],
              "limitation": "Repeat stability is not independent redraw correctness."}
    (directory / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    print(directory)
    print(json.dumps(result))


def self_test():
    patch = payload(0x2400063, 700, 200)
    assert len(patch) == 152 and MAIN % 4 == 0
    words = struct.unpack(">38I", patch)
    assert words[18:24] == (0x3c050240, 0x34a50063, 0x3c060000, 0x34c602bc, 0x3c070000, 0x34e700c8)
    assert checksum(bytes(range(256))) == 32640
    assert checksum(bytes([255]) * 1000) == 58395
    valid = "Absolute upper-left X: 700\nAbsolute upper-left Y: 200\nMap State: IsViewable"
    assert geometry(valid, (700, 200)) == [700, 200]
    for output in ("", valid.replace("700", "701"), valid.replace("IsViewable", "IsUnMapped")):
        try: geometry(output, (700, 200))
        except ValueError: pass
        else: raise AssertionError("Invalid geometry accepted")
    for window, x, y in ((0, 1, 1), (0x20000000, 1, 1), (1, -1, 1), (1, 1, 1024)):
        try: payload(window, x, y)
        except ValueError: pass
        else: raise AssertionError("Invalid target accepted")
    print("PASS: payload, checksum, geometry and invalid-target checks")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--session", type=Path)
    parser.add_argument("--xwininfo", type=Path)
    parser.add_argument("--libx11", type=Path)
    parser.add_argument("--window", type=lambda value: int(value, 0))
    args = parser.parse_args()
    if args.self_test:
        self_test()
    elif all((args.session, args.xwininfo, args.libx11, args.window)):
        run(args)
    else:
        parser.error("Supply session, xwininfo, libx11 and window")


if __name__ == "__main__":
    main()
