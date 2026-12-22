#!/usr/bin/env python3
"""Check retained BF10 fly-in samples, not independent rendering correctness."""
import argparse
import copy
import hashlib
import re
import struct
from pathlib import Path
from PIL import Image

MARKER = b"XIRI_BF10_FRAME\n"


def decode_log(raw):
    lines = raw.replace(b"\r", b"").split(b"\n")
    starts = [i for i, line in enumerate(lines) if line == b"begin 644 bf10-log"]
    if len(starts) != 1:
        raise ValueError("Expected one uuencoded log")
    data = bytearray()
    ended = False
    for line in lines[starts[0] + 1:]:
        if line == b"end":
            ended = True
            break
        if not line or any(c < 32 or c > 96 for c in line):
            raise ValueError("Invalid uuencoded line")
        count = (line[0] - 32) & 63
        if count > 45 or len(line) != 1 + 4 * ((count + 2) // 3):
            raise ValueError("Invalid uuencoded length")
        chunk = bytearray()
        for i in range(1, len(line), 4):
            a, b, c, d = ((v - 32) & 63 for v in line[i:i + 4])
            chunk.extend(((a << 2) | (b >> 4), ((b & 15) << 4) | (c >> 2), ((c & 3) << 6) | d))
        data.extend(chunk[:count])
    if not ended:
        raise ValueError("Missing uuencode end")
    stride = len(MARKER) + 8
    if not data or len(data) % stride:
        raise ValueError("Incomplete frame record")
    states = []
    for i in range(0, len(data), stride):
        if data[i:i + len(MARKER)] != MARKER:
            raise ValueError("Invalid marker or diagnostic error")
        states.append(struct.unpack(">II", data[i + len(MARKER):i + stride]))
    return states


def expected_states():
    # Disassembly 0x406380: subtract double 0.02, round to float each step,
    # reset phase to 1.0 and flag to zero when the rounded result is <= 0.
    phase = 1.0
    result = [(0, 0x3F800000)]
    for _ in range(64):
        phase = struct.unpack(">f", struct.pack(">f", phase - 0.02))[0]
        if phase <= 0:
            return result + [(0, 0x3F800000)]
        result.append((1, struct.unpack(">I", struct.pack(">f", phase))[0]))
    raise ValueError("Invalid phase model")


def check_depth(raw):
    for pattern in (rb'Window id: 0x5000008\b', rb'Depth: 24\b',
                    rb'Visual Class: TrueColor', rb'Visual id: 0x2e\b',
                    rb'Width: 100\b', rb'Height: 100\b',
                    rb'Absolute upper-left X:  500\b',
                    rb'Absolute upper-left Y:  500\b', rb'Map State: IsViewable'):
        if not re.search(pattern, raw):
            raise ValueError("Drawable identity/depth/geometry mismatch")


def validate(states, pairs, acknowledgments):
    expected = expected_states()
    if states != expected or len(pairs) != len(expected):
        raise ValueError("Incomplete, reordered or unexpected transition states")
    if acknowledgments != len(expected) - 1:
        raise ValueError("Acknowledgment count mismatch")
    hashes = []
    for a, b in pairs:
        if len(a) != 30000 or a != b:
            raise ValueError("Wrong crop size or unstable capture pair")
        hashes.append(hashlib.sha256(a).hexdigest())
    if len(set(hashes[:-1])) != len(hashes) - 1:
        raise ValueError("Repeated intermediate image")
    if hashes[-1] != hashes[-2]:
        raise ValueError("Final settled image differs from near-zero phase")
    return {"pairs": len(pairs), "images": 2 * len(pairs),
            "compared_pixels": len(pairs) * 10000, "pair_mismatches": 0,
            "distinct_crops": len(set(hashes)), "acknowledgments": acknowledgments}


def check(directory):
    for name in ("depth-before.txt", "depth-after.txt"):
        check_depth((directory / name).read_bytes())
    expected = expected_states()
    pairs = []
    for i in range(len(expected)):
        for side in ("before", "after"):
            states = decode_log((directory / f"state-{i:02d}-{side}.txt").read_bytes())
            if states != expected[:i + 1]:
                raise ValueError(f"Unexpected state snapshot {i} {side}")
        pair = []
        for side in ("a", "b"):
            with Image.open(directory / f"frame-{i:02d}-{side}.png") as image:
                image.load()
                if image.size != (1280, 1024):
                    raise ValueError("Unexpected screen dimensions")
                pair.append(image.convert("RGB").crop((500, 500, 600, 600)).tobytes())
        pairs.append(pair)
    acks = sorted(directory.glob("ack-*.txt"))
    if [p.name for p in acks] != [f"ack-{i:02d}.txt" for i in range(len(expected) - 1)]:
        raise ValueError("Missing or extra acknowledgment transcript")
    for path in acks:
        raw = path.read_bytes()
        if b"printf A > /tmp/xiri-bf10-ack; echo " not in raw:
            raise ValueError("Wrong FIFO acknowledgment")
        if len(re.findall(rb'(?:^|[\r\n])X6_[a-f0-9]+:0\r?\n', raw)) != 1:
            raise ValueError("Missing successful serial acknowledgment")
    if len(list(directory.glob("frame-*.png"))) != 2 * len(expected):
        raise ValueError("Unexpected capture count")
    return validate(expected, pairs, len(acks))


def self_test():
    states = expected_states()
    assert len(states) == 52
    pairs = [[bytes([i]) * 30000] * 2 for i in range(51)]
    pairs.append(pairs[-1][:])
    validate(states, pairs, 51)
    cases = []
    cases.append((states[:-1], pairs[:-1], 50))
    bad = states[:]; bad[1], bad[2] = bad[2], bad[1]; cases.append((bad, pairs, 51))
    bad = states[:]; bad[1] = (1, bad[1][1] ^ 1); cases.append((bad, pairs, 51))
    bad = states[:]; bad[-1] = (1, 0x3F800000); cases.append((bad, pairs, 51))
    bad = copy.deepcopy(pairs); bad[1][1] = bytes(30000); cases.append((states, bad, 51))
    bad = copy.deepcopy(pairs); bad[1] = bad[0][:]; cases.append((states, bad, 51))
    bad = copy.deepcopy(pairs); bad[-1] = [bytes(30000)] * 2; cases.append((states, bad, 51))
    bad = copy.deepcopy(pairs); bad[0] = [b''] * 2; cases.append((states, bad, 51))
    cases.append((states, pairs, 50))
    for args in cases:
        try: validate(*args)
        except ValueError: pass
        else: raise AssertionError("Invalid evidence accepted")
    for raw in (b'', b'begin 644 bf10-log\nend\n', b'begin 644 bf10-log\n!\nend\n'):
        try: decode_log(raw)
        except ValueError: pass
        else: raise AssertionError("Invalid uuencoded log accepted")
    print("PASS: synthetic acceptance and 12 rejection cases (not rendering correctness)")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", nargs="?", type=Path)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test: self_test(); return
    if args.directory is None: parser.error("evidence directory required")
    print(check(args.directory))
    print("PASS: ordered sampled transition and stable pairs; no independent pixel oracle")


if __name__ == "__main__": main()
