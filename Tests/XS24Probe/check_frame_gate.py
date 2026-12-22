#!/usr/bin/env python3
"""Validate three blocked post-flush frames separated by two FIFO acknowledgments.

This is a diagnostic gate test, not GPU completion or ordered animation proof.
Expects gate7-{before,after}.txt, gate7-{i}-{before,after}-log.txt,
gate7-ack{i}.txt (i=0,1), and gate7-{i}-{0,1}.png (i=0,1,2).
"""
import argparse
import json
import re
from pathlib import Path

from PIL import Image
from check_fixed_poses import check_pose, expected
from check_stepped_animation import window


def markers(text, count):
    lines = text.splitlines()
    if "XIRI_FRAME_GATE_ERROR" in text:
        raise ValueError("Guest gate reported an error")
    if lines.count("XIRI_FRAME_FLUSHED") != count:
        raise ValueError(f"Expected exactly {count} complete flush markers")


def acknowledgment(text):
    if "printf A > /tmp/xiri-frame-ack; echo " not in text:
        raise ValueError("Missing single-byte FIFO acknowledgment command")
    statuses = re.findall(r"^X6_[0-9a-f]{12}:([0-9]+)$", text.replace("\r\n", "\n"), re.M)
    if statuses != ["0"]:
        raise ValueError("Expected one successful acknowledgment status")


def check_evidence(before, after, logs, acks, pairs):
    identity = window(before)
    if identity != window(after):
        raise ValueError("Drawable identity or properties changed")
    fields = identity[1]
    required = {"Depth": "24", "Visual Class": "TrueColor", "Map State": "IsViewable",
                "Width": "460", "Height": "450"}
    if any(fields[key] != value for key, value in required.items()):
        raise ValueError("Expected mapped depth-24 460x450 TrueColor drawable")
    if len(logs) != 3 or len(acks) != 2 or len(pairs) != 3:
        raise ValueError("Exactly three blocked pairs and two acknowledgments required")
    for ack in acks:
        acknowledgment(ack)
    results = []
    for i, (snapshots, pair) in enumerate(zip(logs, pairs)):
        if len(snapshots) != 2 or len(pair) != 2:
            raise ValueError("Each block needs two log snapshots and two images")
        for text in snapshots:
            markers(text, i + 1)
        if any(image.size != (460, 450) or image.mode != "RGB" for image in pair):
            raise ValueError("Expected RGB drawable crops")
        matches = []
        for pose in range(4):
            try:
                matches.append(check_pose(*pair, pose))
            except ValueError:
                pass
        if len(matches) != 1:
            raise ValueError(f"Block {i} must match one stable analytic pose")
        results.append(matches[0])
    if len({item["pose"] for item in results}) < 2:
        raise ValueError("No observed scene change after acknowledgment")
    return {"scope": "Post-flush blocking/resume only; not GPU completion, ordered animation or GL conformance",
            "drawable": identity[0], "depth": 24, "markers": [1, 2, 3], "blocks": results}


def validate_directory(directory):
    before = (directory / "gate7-before.txt").read_text()
    fields = window(before)[1]
    x, y = (int(fields[key]) for key in ("Absolute upper-left X", "Absolute upper-left Y"))
    box = (x, y, x + 460, y + 450)
    if x < 0 or y < 0 or box[2] > 1280 or box[3] > 1024:
        raise ValueError("Drawable outside capture")
    pairs = []
    for i in range(3):
        pair = []
        for j in range(2):
            with Image.open(directory / f"gate7-{i}-{j}.png") as image:
                if image.format != "PNG" or image.size != (1280, 1024):
                    raise ValueError("Expected 1280x1024 PNG capture")
                pair.append(image.convert("RGB").crop(box))
        pairs.append(pair)
    logs = [[(directory / f"gate7-{i}-{stage}-log.txt").read_text()
             for stage in ("before", "after")] for i in range(3)]
    acks = [(directory / f"gate7-ack{i}.txt").read_text() for i in range(2)]
    return check_evidence(before, (directory / "gate7-after.txt").read_text(), logs, acks, pairs)


def self_test():
    info = """xwininfo: Window id: 0x123 (has no name)
  Absolute upper-left X: 30
  Absolute upper-left Y: 30
  Width: 460
  Height: 450
  Depth: 24
  Visual id: 0x2e
  Visual Class: TrueColor
  Map State: IsViewable
"""
    pairs = []
    for pose in (0, 2, 3):
        image = Image.new("RGB", (460, 450))
        image.putdata([rgb for rgb, _ in expected(460, 450, pose)])
        pairs.append([image, image.copy()])
    logs = [["XIRI_FRAME_FLUSHED\n" * (i + 1)] * 2 for i in range(3)]
    ack = "printf A > /tmp/xiri-frame-ack; echo X6_0123456789ab:$status\r\nX6_0123456789ab:0\r\n"
    args = [info, info, logs, [ack, ack], pairs]
    check_evidence(*args)
    cases = []
    for index, replacement in [(1, info.replace("0x123", "0x124")),
                               (1, info.replace("Depth: 24", "Depth: 12")),
                               (2, logs[:2]), (3, [ack]), (4, pairs[:2]),
                               (3, [ack.replace(":0", ":1"), ack]),
                               (3, [ack + "X6_0123456789ab:0\n", ack]),
                               (3, [ack.replace("printf A", "printf B"), ack]),
                               (2, [logs[0], logs[0], logs[2]]),
                               (2, [logs[0], logs[1], [logs[2][0] + "XIRI_FRAME_GATE_ERROR", logs[2][1]]]),
                               (4, [pairs[0]] * 3),
                               (4, [pairs[0], [pairs[1][0], pairs[2][1]], pairs[2]])]:
        bad = args.copy(); bad[index] = replacement; cases.append(bad)
    for bad in cases:
        try:
            check_evidence(*bad)
        except ValueError:
            pass
        else:
            raise AssertionError("Invalid evidence accepted")
    print(f"PASS: gate-only acceptance (skipped poses allowed); {len(cases)} invalid cases rejected")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("directory", type=Path, nargs="?")
    args = parser.parse_args()
    if args.self_test:
        self_test()
    elif args.directory is None:
        parser.error("directory required")
    else:
        try:
            print(json.dumps(validate_directory(args.directory), indent=2))
        except (ValueError, OSError) as error:
            parser.exit(1, f"FAIL: {error}\n")
