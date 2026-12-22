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


def classify(image, references):
    if len(references) != 2 or any(image.size != reference.size for reference in references):
        raise ValueError("Sample and both endpoint dimensions must match")
    if any(reference.getbbox() is None for reference in references):
        raise ValueError("Settled endpoints must not be black")
    differences = [differing_pixels(image, reference) for reference in references]
    return {"different_pixels": differences, "black_flash": image.getbbox() is None}


def is_transient(sample):
    return min(sample["different_pixels"]) != 0 and not sample["black_flash"]


def self_test():
    references = [Image.new("RGB", (8, 8), color) for color in ("red", "green")]
    for index, reference in enumerate(references):
        sample = classify(reference, references)
        assert sample["different_pixels"][index] == 0 and not is_transient(sample)
        assert not sample["black_flash"]
    black = Image.new("RGB", (8, 8))
    sample = classify(black, references)
    assert sample["black_flash"] and not is_transient(sample)
    assert all(sample["different_pixels"]), "Black cannot count as a settled endpoint"
    for color in ((0, 255, 255), (1, 1, 1)):
        assert is_transient(classify(Image.new("RGB", (8, 8), color), references))
    for channel in range(3):
        almost_black = black.copy()
        color = [0, 0, 0]
        color[channel] = 1
        almost_black.putpixel((7, 7), tuple(color))
        assert is_transient(classify(almost_black, references))
    stale = references[0].copy()
    stale.putpixel((0, 0), (0, 255, 0))
    assert is_transient(classify(stale, references))
    for image, endpoints in ((Image.new("RGB", (7, 8)), references),
                             (black, [black, references[1]])):
        try:
            classify(image, endpoints)
        except ValueError:
            pass
        else:
            raise AssertionError("Invalid dimensions or black endpoint accepted")
    print("PASS: exact endpoints/black flashes, cyan/stale/one-bit rejection, dimensions and nonblack references")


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
    classify(references[0], references)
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
            samples.append({"file": path.name, "seconds": time.monotonic() - start,
                            **classify(image, references)})
        worker.join(timeout=35)
        if worker.is_alive() or errors:
            raise RuntimeError("Move acknowledgment failed: " + str(errors))
        settled = samples[-1]["different_pixels"][target] == 0
        transients = [sample for sample in samples if is_transient(sample)]
        black_flashes = sum(sample["black_flash"] for sample in samples)
        results.append({"move": move, "target": target, "settled": settled,
                        "black_flash_samples": black_flashes,
                        "transient_samples": len(transients), "samples": samples})
        print(f"move {move}: {len(samples)} samples, {len(transients)} intermediate, "
              f"{black_flashes} black flashes, settled={settled}", flush=True)
    result = {"window": args.window, "moves": results,
              "limitation": "Sampling can miss frames between screenshots; strict equality includes all guest pixels. Only all-black flashes are permitted; the final sample must match the target endpoint."}
    (args.output / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    return all(move["settled"] and move["transient_samples"] == 0 for move in results)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--session", type=Path)
    parser.add_argument("--window", type=int)
    parser.add_argument("--helpers", nargs=2)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--moves", type=int, default=6)
    parser.add_argument("--frames", type=int, default=30)
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return
    if not all((args.session, args.window, args.helpers, args.output)):
        parser.error("Supply session, window, helpers and output")
    if args.moves < 2 or args.frames < 2:
        parser.error("At least two moves and two frames required")
    raise SystemExit(0 if run(args) else 1)


if __name__ == "__main__":
    main()
