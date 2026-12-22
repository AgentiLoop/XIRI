#!/usr/bin/env python3
"""Validate all nine paired captures of stepped_animation.iv in one drawable.

The first pair establishes phase once. Every later pair must advance exactly
one quarter turn, including two wraps. No frames are discarded or reordered.
This tests sampled stepped animation, not continuous animation or GL conformance.
"""
import argparse
import json
import re
import tempfile
from pathlib import Path

from PIL import Image
from check_animation import validate
from check_fixed_poses import check_pose, expected


def window(info):
    ids = re.findall(r"^xwininfo: Window id: (0x[0-9a-fA-F]+)\b", info, re.M)
    if len(ids) != 1:
        raise ValueError("Expected exactly one drawable query")
    fields = {}
    for name in ("Absolute upper-left X", "Absolute upper-left Y", "Width", "Height",
                 "Depth", "Visual id", "Visual Class", "Map State"):
        matches = re.findall(r"^\s*" + re.escape(name) + r":\s*([^\r\n]+)", info, re.M)
        if len(matches) != 1:
            raise ValueError("Missing or duplicate window field: " + name)
        fields[name] = matches[0].strip()
    return ids[0].lower(), fields


def check_sequence(pairs):
    if len(pairs) != 9:
        raise ValueError("Exactly nine capture pairs required; no subsets")
    candidates = []
    for phase in range(4):
        try:
            check_pose(*pairs[0], phase)
            candidates.append(phase)
        except ValueError:
            pass
    if len(candidates) != 1:
        raise ValueError("First pair must uniquely match one stable analytic pose")
    phase = candidates[0]
    results = []
    for index, pair in enumerate(pairs):
        result = check_pose(*pair, (phase + index) % 4)
        result["frame"] = index
        results.append(result)
    return results


def validate_directory(directory):
    before = (directory / "stepped-before.txt").read_text()
    after = (directory / "stepped-after.txt").read_text()
    identity = window(before)
    if identity != window(after):
        raise ValueError("Drawable identity, geometry, visual or mapping changed")
    frames = [directory / f"step{i}-0.png" for i in range(9)]
    evidence = validate(before, frames)
    box = evidence["crop"]
    if (box[2] - box[0], box[3] - box[1]) != (460, 450):
        raise ValueError("Expected 460 x 450 drawable for the fixed camera")
    pairs = []
    for index in range(9):
        pair = []
        for capture in range(2):
            with Image.open(directory / f"step{index}-{capture}.png") as image:
                if image.format != "PNG" or image.size != (1280, 1024):
                    raise ValueError("Expected full-screen 1280 x 1024 PNG")
                pair.append(image.convert("RGB").crop(box))
        pairs.append(pair)
    return {"scope": "Nine paired samples of one stepped animation; not continuous animation or GL conformance",
            "drawable": identity[0], "depth": 24, "visual": evidence["visual"],
            "crop": box, "changed_pixels": evidence["changed_pixels"],
            "samples": check_sequence(pairs)}


def self_test():
    images = []
    for pose in range(4):
        image = Image.new("RGB", (40, 40))
        image.putdata([color for color, _ in expected(40, 40, pose)])
        images.append(image)
    pairs = [[images[(2 + i) % 4], images[(2 + i) % 4].copy()] for i in range(9)]
    assert [r["pose"] for r in check_sequence(pairs)] == [2, 3, 0, 1, 2, 3, 0, 1, 2]
    rejected = 0

    def rejects(candidate):
        nonlocal rejected
        try:
            check_sequence(candidate)
        except ValueError:
            rejected += 1
            return
        raise AssertionError("Invalid sequence accepted")

    rejects(pairs[:8])
    rejects(pairs + [pairs[0]])
    rejects([pairs[0]] * 9)
    bad = list(pairs)
    bad[4] = pairs[3]
    rejects(bad)
    bad = list(pairs)
    bad[4] = pairs[5]
    rejects(bad)
    bad = list(pairs)
    bad[6] = [pairs[6][0], pairs[7][1]]
    rejects(bad)
    bad = list(pairs)
    missing = Image.new("RGB", (40, 40))
    bad[7] = [missing, missing.copy()]
    rejects(bad)
    bad = list(pairs)
    stray = pairs[8][0].copy()
    stray.putpixel((0, 0), (255, 255, 255))
    bad[8] = [stray, stray.copy()]
    rejects(bad)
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
    assert window(info) == window(info)
    with tempfile.TemporaryDirectory() as folder:
        directory = Path(folder)
        (directory / "stepped-before.txt").write_text(info)
        for changed in (info.replace("0x123", "0x124"), info.replace("Width: 460", "Width: 461"),
                        info.replace("Depth: 24", "Depth: 12"), info.replace("0x2e", "0x2f"),
                        info.replace("IsViewable", "IsUnMapped"), info + info):
            (directory / "stepped-after.txt").write_text(changed)
            try:
                validate_directory(directory)
            except ValueError:
                rejected += 1
            else:
                raise AssertionError("Changed or ambiguous drawable accepted")
    print(f"PASS: ordered two-cycle sequence at nonzero phase; {rejected} invalid-evidence cases rejected")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("directory", nargs="?", type=Path)
    args = parser.parse_args()
    if args.self_test:
        self_test()
    elif args.directory is None:
        parser.error("directory required")
    else:
        try:
            result = validate_directory(args.directory)
        except (ValueError, OSError) as error:
            parser.exit(1, f"FAIL: {error}\n")
        print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
