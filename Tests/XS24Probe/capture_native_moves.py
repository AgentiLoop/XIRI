#!/usr/bin/env python3
"""Capture native XIRI window transitions in an existing disposable guest.

Requires prepared guest XMoveWindow helpers and a visible Showcase document.
Compares every sampled native frame against both settled endpoints. This is
sampled host-window evidence, not continuous capture or hardware validation.
"""
import argparse
import json
import subprocess
import threading
import time
from pathlib import Path

from PIL import Image, ImageChops
from serial_transfer import Serial


def pixels(path):
    # Remove the macOS title bar; retain the complete 1280x1024 guest image.
    with Image.open(path) as image:
        scale = image.width // 1280
        if scale < 1 or image.width != 1280 * scale or image.height < 1024 * scale:
            raise ValueError("Expected unscaled 1280x1024 XIRI window, with integer Retina scale")
        return image.convert("RGB").crop((0, image.height - 1024 * scale,
                                          image.width, image.height))


def differing_pixels(image, reference):
    difference = ImageChops.difference(image, reference)
    red, green, blue = difference.split()
    largest = ImageChops.lighter(ImageChops.lighter(red, green), blue)
    return sum(largest.histogram()[1:])


def capture(window, path):
    subprocess.run(["/usr/sbin/screencapture", "-x", "-o", "-l" + str(window), str(path)],
                   check=True, timeout=10)
    return pixels(path)


def run(args):
    args.output.mkdir(parents=True, exist_ok=False)
    serial = Serial(args.session, timeout=30)
    references = []
    for index, helper in enumerate(args.helpers):
        acknowledgment = serial.send(helper)
        (args.output / f"reference-{index}.txt").write_bytes(acknowledgment)
        time.sleep(2)
        references.append(capture(args.window, args.output / f"reference-{index}.png"))
    if differing_pixels(*references) == 0:
        raise ValueError("Helpers did not produce distinct native-window endpoints")
    results = []
    for move in range(args.moves):
        target = move % 2
        errors = []

        def send():
            try:
                output = serial.send(args.helpers[target])
                (args.output / f"move-{move}.txt").write_bytes(output)
            except Exception as error:
                errors.append(str(error))

        worker = threading.Thread(target=send)
        start = time.monotonic()
        worker.start()
        samples = []
        for frame in range(args.frames):
            path = args.output / f"move-{move}-{frame:03d}.png"
            image = capture(args.window, path)
            differences = [differing_pixels(image, reference) for reference in references]
            samples.append({"file": path.name, "seconds": time.monotonic() - start,
                            "different_pixels": differences})
        worker.join(timeout=35)
        if worker.is_alive() or errors:
            raise RuntimeError("Move acknowledgment failed: " + str(errors))
        settled = samples[-1]["different_pixels"][target] == 0
        transients = [sample for sample in samples if min(sample["different_pixels"]) != 0]
        results.append({"move": move, "target": target, "settled": settled,
                        "transient_samples": len(transients), "samples": samples})
        print(f"move {move}: {len(samples)} samples, {len(transients)} intermediate, settled={settled}", flush=True)
    result = {"window": args.window, "moves": results,
              "limitation": "Sampling can miss frames between screenshots; strict equality includes all guest pixels."}
    (args.output / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    return all(move["settled"] and move["transient_samples"] == 0 for move in results)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--session", required=True, type=Path)
    parser.add_argument("--window", required=True, type=int)
    parser.add_argument("--helpers", required=True, nargs=2)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--moves", type=int, default=6)
    parser.add_argument("--frames", type=int, default=30)
    args = parser.parse_args()
    if args.moves < 2 or args.frames < 2:
        parser.error("At least two moves and two frames required")
    raise SystemExit(0 if run(args) else 1)


if __name__ == "__main__":
    main()
