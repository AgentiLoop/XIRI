#!/usr/bin/env python3
"""Fixed-pose oracle for the XS24 orthographic cube/cone diagnostic.

Expects pose0..3 at quarter turns, camera (0,0,8), height 5, BASE_COLOR,
a 3 x .6 x .2 cube and a cone of radius .4/height 1 translated (1,.8,0).
Each pose needs two identical captures and its own xwininfo response.
Pillow required. This is a silhouette test, not full OpenGL conformance.
"""
import argparse
import json
import math
from pathlib import Path

from PIL import Image, ImageChops
from check_animation import validate

BLACK = (0, 0, 0)
RED = (255, 83, 42)
GREEN = (42, 255, 99)
POLYGONS = [(RED, [(-1.5, -.3), (1.5, -.3), (1.5, .3), (-1.5, .3)]),
            (GREEN, [(.6, .3), (1.4, .3), (1, 1.3)])]


def distances(x, y, polygon):
    return [((b[0] - a[0]) * (y - a[1]) - (b[1] - a[1]) * (x - a[0]))
            / math.hypot(b[0] - a[0], b[1] - a[1])
            for a, b in zip(polygon, polygon[1:] + polygon[:1])]


def expected(width, height, pose):
    """Analytic sample-center silhouette, with a two-pixel edge exclusion.

The exclusion accommodates raster edge rules and cone tessellation; interiors
and pixels beyond the edge band must match exactly. Camera scale is fixed,
not fitted to the captured image.
"""
    scale = height / 5
    cosine, sine = math.cos(pose * math.pi / 2), math.sin(pose * math.pi / 2)
    for row in range(height):
        for column in range(width):
            sx, sy = (column + .5 - width / 2) / scale, (height / 2 - row - .5) / scale
            x, y = cosine * sx + sine * sy, -sine * sx + cosine * sy
            color, boundary = BLACK, False
            for rgb, polygon in POLYGONS:
                d = distances(x, y, polygon)
                if min(d) >= 0:
                    color = rgb
                if min(d) >= -2 / scale and min(d) <= 2 / scale:
                    boundary = True
            yield color, boundary


def check_pose(first, second, pose):
    if first.size != second.size or ImageChops.difference(first, second).getbbox():
        raise ValueError(f"Pose {pose}: captures are not stable")
    counts = {RED: 0, GREEN: 0}
    checked, mismatches = 0, 0
    for actual, (wanted, boundary) in zip(first.getdata(), expected(*first.size, pose)):
        if actual not in (BLACK, RED, GREEN):
            raise ValueError(f"Pose {pose}: unexpected color {actual}")
        if actual in counts:
            counts[actual] += 1
        if not boundary:
            checked += 1
            mismatches += actual != wanted
    if mismatches:
        raise ValueError(f"Pose {pose}: {mismatches}/{checked} interior/background pixels differ from oracle")
    if not all(counts.values()):
        raise ValueError(f"Pose {pose}: missing object")
    return {"pose": pose, "stable": True, "checked_pixels": checked,
            "mismatches": mismatches, "red_pixels": counts[RED], "green_pixels": counts[GREEN]}


def self_test():
    images = []
    for pose in range(4):
        image = Image.new("RGB", (100, 100))
        image.putdata([color for color, _ in expected(100, 100, pose)])
        check_pose(image, image.copy(), pose)
        images.append(image)

    def rejects(a, b, pose):
        try:
            check_pose(a, b, pose)
        except ValueError:
            return
        raise AssertionError("Invalid pose accepted")

    rejects(images[0], images[1], 0)
    rejects(images[0], images[0], 1)
    missing = images[0].copy()
    missing.putdata([BLACK if c == GREEN else c for c in images[0].getdata()])
    rejects(missing, missing, 0)
    extra = images[0].copy()
    extra.putpixel((0, 0), RED)
    rejects(extra, extra, 0)
    extra.putpixel((0, 0), (255, 255, 255))
    rejects(extra, extra, 0)
    print("PASS: four analytic poses; unstable, wrong pose, missing cone, stray pixel, unexpected color rejected")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("directory", nargs="?", type=Path)
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return
    if args.directory is None:
        parser.error("directory required")
    directory = args.directory
    frames = [directory / f"pose{pose}-0.png" for pose in range(4)]
    results = []
    try:
        for pose in range(4):
            info = (directory / f"pose{pose}-window.txt").read_text()
            evidence = validate(info, frames)
            box = evidence["crop"]
            with Image.open(frames[pose]) as image:
                first = image.convert("RGB").crop(box)
            with Image.open(directory / f"pose{pose}-1.png") as image:
                if image.size != (1280, 1024):
                    raise ValueError("Expected full-screen 1280 x 1024 capture")
                second = image.convert("RGB").crop(box)
            if first.size != (460, 450):
                raise ValueError("Expected 460 x 450 drawable")
            results.append(check_pose(first, second, pose))
    except (ValueError, OSError) as error:
        parser.exit(1, f"FAIL: {error}\n")
    print(json.dumps({"scope": "Four stable depth-24 fixed poses; not live animation or full GL conformance",
                      "poses": results}, indent=2))


if __name__ == "__main__":
    main()
