#!/usr/bin/env python3
"""Check captured animation in a confirmed 24-bit TrueColor X drawable.

Requires Pillow. Supply one complete xwininfo response for the drawable and
three or more full-screen PNGs captured while it is visible. This checks depth,
non-gray colors and changing pixels, not OpenGL conformance or scene accuracy.
Run --self-test for synthetic acceptance and rejection cases.
"""
import argparse
import json
import re
import tempfile
from pathlib import Path

from PIL import Image, ImageChops


def validate(info, paths):
    if len(re.findall(r"xwininfo: Window id:", info)) != 1:
        raise ValueError("Supply exactly one drawable's xwininfo response")

    def field(name):
        match = re.search(r"^\s*" + re.escape(name) + r":\s*(.*?)\s*$", info, re.M)
        if not match:
            raise ValueError("Missing drawable field: " + name)
        return match.group(1)

    if field("Depth") != "24" or field("Visual Class") != "TrueColor":
        raise ValueError("Drawable must be depth 24 TrueColor, not merely an XS24 board")
    if field("Map State") != "IsViewable":
        raise ValueError("Drawable is not viewable")
    x, y = int(field("Absolute upper-left X")), int(field("Absolute upper-left Y"))
    width, height = int(field("Width")), int(field("Height"))
    if min(x, y) < 0 or min(width, height) <= 0:
        raise ValueError("Drawable must have positive dimensions and be entirely on screen")
    if len(paths) < 3:
        raise ValueError("At least three frames are required")
    crops, counts, sizes = [], [], []
    for path in paths:
        with Image.open(path) as image:
            if image.format != "PNG":
                raise ValueError("Expected PNG: " + str(path))
            if x + width > image.width or y + height > image.height:
                raise ValueError("Drawable lies outside frame: " + str(path))
            sizes.append(image.size)
            crop = image.convert("RGB").crop((x, y, x + width, y + height))
        colors = crop.getcolors(width * height)
        chromatic = sum(n for n, (r, g, b) in colors if r != g or g != b)
        if len(colors) < 3 or chromatic == 0:
            raise ValueError("Frame lacks multiple colors/non-gray pixels: " + str(path))
        counts.append({"distinct_colors": len(colors), "non_gray_pixels": chromatic})
        crops.append(crop)
    if len(set(sizes)) != 1:
        raise ValueError("Frame dimensions differ")
    changes = []
    for previous, current in zip(crops, crops[1:]):
        diff = ImageChops.difference(previous, current)
        changed = sum(n for n, rgb in diff.getcolors(width * height) if rgb != (0, 0, 0))
        if changed == 0:
            raise ValueError("Consecutive drawable frames are identical")
        changes.append(changed)
    return {"depth": 24, "visual": field("Visual id"), "crop": [x, y, x + width, y + height],
            "frames": counts, "changed_pixels": changes,
            "scope": "Changing color pixels in a depth-24 drawable; not OpenGL conformance"}


def self_test():
    info = """xwininfo: Window id: 0x123 (has no name)
  Absolute upper-left X: 2
  Absolute upper-left Y: 3
  Width: 8
  Height: 8
  Depth: 24
  Visual id: 0x2e
  Visual Class: TrueColor
  Map State: IsViewable
"""
    with tempfile.TemporaryDirectory(prefix="xiri-animation-check-") as folder:
        paths = [Path(folder) / (str(i) + ".png") for i in range(3)]
        for i, path in enumerate(paths):
            image = Image.new("RGB", (12, 12))
            image.putpixel((2 + i, 3), (255, 78, 0))
            image.putpixel((2 + i, 4), (0, 255, 99))
            image.save(path)
        result = validate(info, paths)
        assert result["changed_pixels"] == [4, 4]
        assert all(f["distinct_colors"] == 3 for f in result["frames"])

        def rejects(text, frames):
            try:
                validate(text, frames)
            except ValueError:
                return
            raise AssertionError("Invalid evidence was accepted")

        rejects(info.replace("Depth: 24", "Depth: 12"), paths)
        rejects(info.replace("TrueColor", "PseudoColor"), paths)
        rejects(info.replace("IsViewable", "IsUnMapped"), paths)
        rejects(info + info, paths)
        rejects(info.replace("Width: 8", "Width: 80"), paths)
        rejects(info, paths[:2])
        rejects(info, [paths[0]] * 3)
        # Changes outside the drawable do not count as animation.
        with Image.open(paths[0]) as base:
            for i, path in enumerate(paths):
                image = base.copy()
                image.putpixel((11, 11), (i, 0, 0))
                image.save(path)
        rejects(info, paths)
        for i, path in enumerate(paths):
            image = Image.new("RGB", (12, 12))
            image.putpixel((2 + i, 3), (100, 100, 100))
            image.putpixel((2 + i, 4), (255, 255, 255))
            image.save(path)
        rejects(info, paths)
    print("PASS: acceptance, pixel counts, and nine invalid-evidence cases")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--window-info", type=Path)
    parser.add_argument("frames", nargs="*", type=Path)
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return
    if args.window_info is None:
        parser.error("--window-info is required")
    try:
        result = validate(args.window_info.read_text(), args.frames)
    except (ValueError, OSError) as error:
        parser.exit(1, "FAIL: " + str(error) + "\n")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
