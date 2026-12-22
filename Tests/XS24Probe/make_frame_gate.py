#!/usr/bin/env python3
"""Build a diagnostic-only IRIX InventorXt post-glFlush acknowledgment gate.

Accepts one exact local library revision, never overwrites the input. No vendor
library is distributed. Output is for a disposable guest and per-launch
LD_LIBRARY_PATH only. This marks post-glFlush, NOT glFinish/GPU completion.
"""
import argparse
import hashlib
import struct
from pathlib import Path

SOURCE_SHA256 = "25840ec372649d92efabf01a2edddb79db19324a2b5e95c89729911aba3887fd"
BASE, GP, CAVE = 0x5d7b0000, 0x5dc3e830, 464416
HOOK = 0x203e8
ORIGINAL = bytes.fromhex("8f998688000000000320f809000000008fbc0018")
MARKER = b"XIRI_FRAME_FLUSHED\n"
ERROR = b"XIRI_FRAME_GATE_ERROR\n"
FIFO = b"/tmp/xiri-frame-ack\0"


def words(values):
    return struct.pack(">" + "I" * len(values), *values)


def instruction(op, rs, rt, immediate):
    return op << 26 | rs << 21 | rt << 16 | (immediate & 0xffff)


def address(register, value):
    return [instruction(15, 0, register, (value + 0x8000) >> 16),
            instruction(9, register, register, value)]


def payload():
    code, labels, branches = [], {}, []
    def emit(*items): code.extend(items)
    def imm(rt, value): emit(instruction(9, 0, rt, value))
    def branch(op, rs, rt, label):
        branches.append((len(code), label))
        emit(instruction(op, rs, rt, 0), 0)
    def pointer(rt, offset):
        emit(*address(rt, BASE + CAVE + offset - GP))
        emit(rt << 21 | 28 << 16 | rt << 11 | 0x21)
    def syscall(number): imm(2, number); emit(12)
    # Private stack frame: outgoing args, byte buffer, saved fd, gp and ra.
    emit(instruction(9, 29, 29, -48), instruction(43, 29, 31, 44),
         instruction(43, 29, 28, 40), instruction(35, 28, 25, -0x7978),
         0x0320f809, 0, instruction(35, 29, 28, 40))
    imm(4, 2); pointer(5, 512); imm(6, len(MARKER)); syscall(1004)
    branch(5, 7, 0, "error"); imm(8, len(MARKER)); branch(5, 2, 8, "error")
    pointer(4, 576); imm(5, 0); imm(6, 0); syscall(1005)
    branch(5, 7, 0, "error"); emit(instruction(43, 29, 2, 36))
    emit(0x00402025, instruction(9, 29, 5, 32)); imm(6, 1); syscall(1003)
    branch(5, 7, 0, "close_error"); imm(8, 1); branch(5, 2, 8, "close_error")
    emit(instruction(36, 29, 8, 32)); imm(9, ord("A")); branch(5, 8, 9, "close_error")
    emit(instruction(35, 29, 4, 36)); syscall(1006)
    branch(5, 7, 0, "error"); branch(4, 0, 0, "return")
    labels["close_error"] = len(code)
    emit(instruction(35, 29, 4, 36)); syscall(1006)
    labels["error"] = len(code)
    emit(instruction(35, 29, 28, 40)); imm(4, 2); pointer(5, 544)
    imm(6, len(ERROR)); syscall(1004)
    labels["return"] = len(code)
    emit(instruction(35, 29, 28, 40), instruction(35, 29, 31, 44),
         0x03e00008, instruction(9, 29, 29, 48))
    for index, label in branches:
        code[index] |= (labels[label] - index - 1) & 0xffff
    blob = words(code)
    if len(blob) > 512: raise ValueError("Hook overlaps strings")
    return blob.ljust(512, b"\0") + MARKER.ljust(32, b"\0") + ERROR.ljust(32, b"\0") + FIFO


def patch(data, verify_hash=True):
    if verify_hash and hashlib.sha256(data).hexdigest() != SOURCE_SHA256:
        raise ValueError("Unsupported library revision (SHA-256 mismatch)")
    if data[HOOK:HOOK + 20] != ORIGINAL:
        raise ValueError("Post-render glFlush call site does not match")
    blob = payload()
    if len(data) < CAVE + len(blob) or any(data[CAVE:CAVE + len(blob)]):
        raise ValueError("Executable padding is missing or occupied")
    for offset in (204092, 214908):
        if data[offset:offset + 4] != bytes.fromhex("240e000f"):
            raise ValueError("Constructor flags do not match")
    output = bytearray(data)
    for offset in (204092, 214908): output[offset + 3] = 13
    output[CAVE:CAVE + len(blob)] = blob
    hook = address(25, BASE + CAVE - GP) + [0x033cc821, 0x0320f809, 0]
    output[HOOK:HOOK + 20] = words(hook)
    return bytes(output)


def self_test():
    synthetic = bytearray(CAVE + 2048)
    synthetic[HOOK:HOOK + 20] = ORIGINAL
    for offset in (204092, 214908): synthetic[offset:offset + 4] = bytes.fromhex("240e000f")
    result = patch(synthetic, False)
    allowed = set(range(HOOK, HOOK + 20)) | set(range(CAVE, CAVE + len(payload()))) | {204095, 214911}
    assert len(result) == len(synthetic)
    assert all(a == b or i in allowed for i, (a, b) in enumerate(zip(synthetic, result)))
    assert result[CAVE + 512:CAVE + 512 + len(MARKER)] == MARKER
    cases = [bytes(synthetic), bytes(synthetic[:100])]
    for offset in (HOOK, CAVE, 204092, 214908):
        bad = synthetic.copy(); bad[offset] ^= 1; cases.append(bytes(bad))
    for i, bad in enumerate(cases):
        try: patch(bad, i == 0)
        except ValueError: pass
        else: raise AssertionError("Invalid input accepted")
    print("PASS: bounded patch regions and six rejected inputs (not guest execution)")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("source", nargs="?", type=Path)
    parser.add_argument("output", nargs="?", type=Path)
    args = parser.parse_args()
    if args.self_test: self_test(); return
    if args.source is None or args.output is None: parser.error("source and output required")
    try:
        result = patch(args.source.read_bytes())
        with args.output.open("xb") as stream: stream.write(result)
    except (OSError, ValueError) as error: parser.exit(1, f"FAIL: {error}\n")
    print("Created diagnostic library:", args.output, hashlib.sha256(result).hexdigest())


if __name__ == "__main__": main()
