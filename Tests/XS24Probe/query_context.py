#!/usr/bin/env python3
"""Exact-build, temporary InventorXt context query; not a conformance test.

Run only with process-local LD_LIBRARY_PATH in a disposable guest. The hook
preserves glFlush, queries eight scalar values, then writes binary records to
stderr. No rendering state changes, FIFO acknowledgments or GPU-finish claims.
"""
import argparse
import hashlib
import json
import struct
from pathlib import Path
import make_frame_gate as gate

# Khronos OpenGL-Registry xml/gl.xml, GetPName enumerants.
QUERIES = [('red_bits', 0x0d52), ('green_bits', 0x0d53),
           ('blue_bits', 0x0d54), ('alpha_bits', 0x0d55),
           ('depth_bits', 0x0d56), ('stencil_bits', 0x0d57),
           ('doublebuffer', 0x0c32), ('rgba_mode', 0x0c31)]
HEADER, END = b'XIRI_CAP13_BEGIN\n', b'XIRI_CAP13_END\n'
# Exact source dynsym 418; PLTGOT 0x5dc36840; LOCAL_GOTNO 33; GOTSYM 108.
GET_INTEGER = 0x5dc36840 + (33 + 418 - 108) * 4 - gate.GP


def payload():
    code = []
    def emit(*items): code.extend(items)
    def ins(op, rs, rt, value): emit(gate.instruction(op, rs, rt, value))
    def imm(rt, value): ins(9, 0, rt, value)
    def call(offset):
        ins(35, 28, 25, offset); emit(0, 0x0320f809, 0); ins(35, 29, 28, 72)
    def write(length):
        imm(4, 2); imm(6, length); imm(2, 1004); emit(12)
    def pointer(offset):
        emit(*gate.address(5, gate.BASE + gate.CAVE + offset - gate.GP))
        emit(5 << 21 | 28 << 16 | 5 << 11 | 0x21)
    ins(9, 29, 29, -80)
    ins(43, 29, 31, 76); ins(43, 29, 28, 72)
    call(-0x7978)  # Original glFlush.
    for i, (_, pname) in enumerate(QUERIES):
        imm(8, -1); ins(43, 29, 8, 32 + i * 4)
        imm(4, pname); ins(9, 29, 5, 32 + i * 4); call(GET_INTEGER)
    pointer(512); write(len(HEADER))
    ins(9, 29, 5, 32); write(32)
    pointer(544); write(len(END))
    ins(35, 29, 28, 72); ins(35, 29, 31, 76)
    emit(0x03e00008); ins(9, 29, 29, 80)
    blob = gate.words(code)
    if len(blob) > 512: raise ValueError('Probe exceeds verified executable padding')
    return blob.ljust(512, b'\0') + HEADER.ljust(32, b'\0') + END.ljust(32, b'\0')


def patch(data):
    # Reuse the exact source digest, hook, constructor and empty-padding guards.
    output = bytearray(gate.patch(data))
    output[gate.CAVE:gate.CAVE + len(gate.payload())] = bytes(len(gate.payload()))
    blob = payload()
    output[gate.CAVE:gate.CAVE + len(blob)] = blob
    return bytes(output)


def decode(data):
    records, position = [], 0
    while True:
        start = data.find(HEADER, position)
        if start < 0: break
        start += len(HEADER)
        end = start + 32
        if data[end:end + len(END)] != END:
            raise ValueError('Incomplete context record')
        values = struct.unpack('>8i', data[start:end])
        if any(not 0 <= value <= 64 for value in values[:6]) or any(
                value not in (0, 1) for value in values[6:]):
            raise ValueError('Invalid or unwritten query result')
        records.append(dict(zip((name for name, _ in QUERIES), values)))
        position = end + len(END)
    if not records: raise ValueError('No complete context records')
    if any(row != records[0] for row in records):
        raise ValueError('Context reports changed across redraws')
    return {'record_count': len(records), 'context': records[0]}


def self_test(source):
    good = HEADER + struct.pack('>8i', 8, 8, 8, 0, 24, 8, 0, 1) + END
    assert decode(good + good)['record_count'] == 2
    for bad in (b'', good[:-1], HEADER + b'\xff' * 32 + END,
                good + HEADER + struct.pack('>8i', 4, 4, 4, 0, 24, 8, 1, 1) + END):
        try: decode(bad)
        except ValueError: pass
        else: raise AssertionError('Invalid evidence accepted')
    result = patch(source)
    allowed = set(range(gate.HOOK, gate.HOOK + 20)) | set(
        range(gate.CAVE, gate.CAVE + len(gate.payload()))) | {204095, 214911}
    assert len(result) == len(source)
    assert all(a == b or i in allowed for i, (a, b) in enumerate(zip(source, result)))
    assert result[gate.CAVE:gate.CAVE + len(payload())] == payload()
    for bad in (source[:-1], result, bytes([source[0] ^ 1]) + source[1:]):
        try: patch(bad)
        except ValueError: pass
        else: raise AssertionError('Invalid source accepted')
    print('PASS: bounded patch, three source guards, repeated record and four evidence rejection cases')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--self-test', type=Path, metavar='ORIGINAL_LIBRARY')
    parser.add_argument('--decode', type=Path, metavar='BINARY_STDERR')
    parser.add_argument('source', nargs='?', type=Path)
    parser.add_argument('output', nargs='?', type=Path)
    args = parser.parse_args()
    if args.self_test: self_test(args.self_test.read_bytes()); return
    if args.decode: print(json.dumps(decode(args.decode.read_bytes()), indent=2)); return
    if args.source is None or args.output is None: parser.error('source and output required')
    result = patch(args.source.read_bytes())
    with args.output.open('xb') as stream: stream.write(result)
    print('Created:', args.output, hashlib.sha256(result).hexdigest())


if __name__ == '__main__': main()
