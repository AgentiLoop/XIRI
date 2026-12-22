#!/usr/bin/env python3
"""Make an exact-build, temporary single-buffer buttonfly diagnostic copy.

This suppresses the RGB branch's doublebuffer() call. It does not fix XIRI,
prove a 24-bit drawable, or validate rendering. Verify xwininfo after launch.
Never replace the installed executable. No proprietary binary is distributed.
"""
import argparse
import hashlib
import struct
from pathlib import Path

SHA256 = "81cd2aa6931489ef2d1edb42b0f1c2a928642e98578938c3c0eb96011e4c707d"
SIZE = 116840
SITE = 0x4D30
CONTEXT = bytes.fromhex("8f9981f0000000000320f809000000008fbc0020")


def patch(data):
    if len(data) != SIZE or hashlib.sha256(data).hexdigest() != SHA256:
        raise ValueError("Unsupported buttonfly build; original exact hash required")
    if data[SITE - 8:SITE + 12] != CONTEXT:
        raise ValueError("Unexpected doublebuffer call site")
    result = bytearray(data)
    result[SITE:SITE + 4] = bytes(4)  # jalr t9 -> nop; delay slot already nop
    return bytes(result)


def self_test(original=None):
    # The MIPS GOT slot loaded at 0x404d28 corresponds to dynsym 165.
    gp, got, local, first = 0x10010920, 0x10008930, 24, 69
    index = ((gp - 0x7E10) - got) // 4 - local + first
    if index != 165:
        raise AssertionError("GOT index mismatch")
    for bad in (b"", bytes(SIZE), bytes(SIZE - 1), bytes(SIZE + 1)):
        try:
            patch(bad)
        except ValueError:
            pass
        else:
            raise AssertionError("Unsupported input accepted")
    if original is not None:
        data = original.read_bytes()
        result = patch(data)
        if result[:SITE] != data[:SITE] or result[SITE + 4:] != data[SITE + 4:]:
            raise AssertionError("Bytes outside call site changed")
        if result[SITE:SITE + 4] != bytes(4):
            raise AssertionError("Call not suppressed")
        for bad in (result, data[:200] + bytes([data[200] ^ 1]) + data[201:]):
            try:
                patch(bad)
            except ValueError:
                pass
            else:
                raise AssertionError("Changed/already-patched input accepted")
        print("PASS: exact original patched; only call instruction changed; repeat/corruption rejected")
    print("PASS: GOT index and four unsupported-input rejection cases")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--original", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test(args.original)
        return
    if args.original is None or args.output is None:
        parser.error("--original and --output required")
    result = patch(args.original.read_bytes())
    with args.output.open("xb") as stream:
        stream.write(result)
    print(hashlib.sha256(result).hexdigest())


if __name__ == "__main__":
    main()
