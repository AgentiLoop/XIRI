#!/usr/bin/env python3
"""Exact-build buttonfly fly-in diagnostic; never install over the application.

A private FIFO releases the initial frame, explicitly selects the first menu
button through push_button/add_button_to_path, and gates every flyindraw swap.
Markers carry big-endian flyinflag/phase words. Swap return is NOT GPU completion.
This exercises a semantic transition, not mouse input or OpenGL conformance.
"""
import argparse
import hashlib
import struct
from pathlib import Path
from make_buttonfly_single import patch as single_buffer
from make_frame_gate import address, instruction, words

BASE, GP, CAVE = 0x400000, 0x10010920, 0x11890
INITIAL, FRAME = 0x5314, 0x64B8
CALL = bytes.fromhex("8f998220000000000320f80900000000")
MARKER = b"XIRI_BF10_FRAME\n"
ERROR = b"XIRI_BF10_ERROR\n"
FIFO = b"/tmp/xiri-bf10-ack\0"


def payload():
    code, labels, branches, calls = [], {}, [], []
    def emit(*values): code.extend(values)
    def imm(rt, value): emit(instruction(9, 0, rt, value))
    def ptr(rt, value): emit(*address(rt, value))
    def branch(op, rs, rt, label):
        branches.append((len(code), label)); emit(instruction(op, rs, rt, 0), 0)
    def call(label):
        calls.append((len(code), label)); emit(0, 0, 0x0320f809, 0)
    def got_call(offset):
        emit(instruction(35, 28, 25, offset), 0, 0x0320f809, 0,
             instruction(35, 29, 28, 40))
    def syscall(number): imm(2, number); emit(12)
    def prologue():
        emit(instruction(9, 29, 29, -48), instruction(43, 29, 31, 44),
             instruction(43, 29, 28, 40))
    def epilogue():
        emit(instruction(35, 29, 28, 40), instruction(35, 29, 31, 44),
             0x03e00008, instruction(9, 29, 29, 48))

    labels["initial"] = len(code)
    prologue(); call("frame")
    # The first current button is selected directly: no coordinate-based input.
    ptr(8, 0x10007924); emit(instruction(35, 8, 4, 0), 0)
    branch(4, 4, 0, "error")
    ptr(8, 0x10007928); emit(instruction(43, 8, 4, 0))
    ptr(8, 0x10007920); imm(9, 2); emit(instruction(43, 8, 9, 0))
    got_call(-0x7D88)  # push_button, dynsym 199
    ptr(8, 0x10007928); emit(instruction(35, 8, 5, 0), 0,
                            instruction(35, 5, 9, 0x9C), 0)
    branch(4, 9, 0, "error")  # Require a submenu; do not start a leaf action.
    ptr(8, 0x10007924); emit(instruction(35, 8, 4, 0), 0)
    got_call(-0x7D60)  # add_button_to_path, dynsym 209
    ptr(8, 0x10007910); imm(9, 1); emit(instruction(43, 8, 9, 0))
    epilogue()

    labels["frame"] = len(code)
    prologue(); got_call(-0x7DE0)  # Original swapbuffers, dynsym 177
    imm(4, 2); ptr(5, BASE + CAVE + 1280); imm(6, len(MARKER)); syscall(1004)
    branch(5, 7, 0, "error"); imm(8, len(MARKER)); branch(5, 2, 8, "error")
    # Raw state immediately after marker, then FIFO wait: flag and float phase.
    ptr(8, 0x10007910); emit(instruction(35, 8, 9, 0), 0,
                            instruction(43, 29, 9, 24))
    ptr(8, 0x10007984); emit(instruction(35, 8, 9, 0), 0,
                            instruction(43, 29, 9, 28))
    imm(4, 2); emit(instruction(9, 29, 5, 24)); imm(6, 8); syscall(1004)
    branch(5, 7, 0, "error"); imm(8, 8); branch(5, 2, 8, "error")
    ptr(4, BASE + CAVE + 1344); imm(5, 0); imm(6, 0); syscall(1005)
    branch(5, 7, 0, "error"); emit(instruction(43, 29, 2, 36))
    emit(0x00402025, instruction(9, 29, 5, 32)); imm(6, 1); syscall(1003)
    branch(5, 7, 0, "error"); imm(8, 1); branch(5, 2, 8, "error")
    emit(instruction(36, 29, 8, 32), 0); imm(9, ord("A"))
    branch(5, 8, 9, "error")
    emit(instruction(35, 29, 4, 36), 0); syscall(1006)
    branch(5, 7, 0, "error"); epilogue()

    labels["error"] = len(code)
    imm(4, 2); ptr(5, BASE + CAVE + 1312); imm(6, len(ERROR)); syscall(1004)
    imm(4, 97); syscall(1001)
    branch(4, 0, 0, "error")  # Fail closed if exit unexpectedly returns.
    for index, label in branches:
        code[index] |= (labels[label] - index - 1) & 0xFFFF
    for index, label in calls:
        code[index:index + 2] = address(25, BASE + CAVE + 4 * labels[label])
    blob = words(code)
    if len(blob) > 1280: raise ValueError("Diagnostic code overlaps strings")
    return (blob.ljust(1280, b"\0") + MARKER.ljust(32, b"\0")
            + ERROR.ljust(32, b"\0") + FIFO), labels


def patch(data):
    result = bytearray(single_buffer(data))  # Whole-file exact-original guard.
    blob, labels = payload()
    if CAVE + len(blob) > 0x12000 or any(data[CAVE:CAVE + len(blob)]):
        raise ValueError("Executable padding missing or occupied")
    for site, label in ((INITIAL, "initial"), (FRAME, "frame")):
        if data[site:site + 16] != CALL:
            raise ValueError("Unexpected swapbuffers call site")
        result[site:site + 16] = words(address(25, BASE + CAVE + 4 * labels[label])
                                     + [0x0320F809, 0])
    result[CAVE:CAVE + len(blob)] = blob
    return bytes(result)


def self_test(original):
    data = original.read_bytes()
    result = patch(data)
    blob, labels = payload()
    allowed = set(range(0x4D30, 0x4D34)) | set(range(CAVE, CAVE + len(blob)))
    for site in (INITIAL, FRAME): allowed.update(range(site, site + 16))
    assert len(result) == len(data)
    assert all(a == b or i in allowed for i, (a, b) in enumerate(zip(data, result)))
    for site, label in ((INITIAL, "initial"), (FRAME, "frame")):
        assert result[site:site + 16] == words(address(25, BASE + CAVE + 4 * labels[label]) + [0x0320F809, 0])
    for displacement, symbol in ((-0x7D88, 199), (-0x7D60, 209), (-0x7DE0, 177)):
        assert ((GP + displacement - 0x10008930) // 4 - 24 + 69) == symbol
    cases = [b"", data[:-1], data + b"\0", result]
    for offset in (0x4D30, INITIAL, FRAME, CAVE, 200):
        bad = bytearray(data); bad[offset] ^= 1; cases.append(bytes(bad))
    for bad in cases:
        try: patch(bad)
        except ValueError: pass
        else: raise AssertionError("Unsupported input accepted")
    print("PASS: exact-build bounds, hooks, three GOT identities and nine rejection cases")
    print("Guest execution and render correctness require independent evidence")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("original", type=Path)
    parser.add_argument("output", nargs="?", type=Path)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test: self_test(args.original); return
    if args.output is None: parser.error("output required")
    result = patch(args.original.read_bytes())
    with args.output.open("xb") as stream: stream.write(result)
    print(hashlib.sha256(result).hexdigest())


if __name__ == "__main__": main()
