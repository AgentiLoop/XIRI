#!/usr/bin/env python3
"""Exact-build live GL identity probe for a disposable IRIX guest.

Preserves glFlush and single-buffer constructor edits. Requires both original
libraries; uses the glGetString dispatch slot verified in this libGLcore build.
Reports identity only, not GLX directness, execution location or conformance.
"""
import argparse
import hashlib
import json
from pathlib import Path
import make_frame_gate as gate

CORE_SHA256 = '0148b9b01abb053d97a092acca01494549a1c675e4e924dc7b3b0a1fa11e9f88'
HEADER, END = b'XIRI_ID14_BEGIN\n', b'XIRI_ID14_END\n'
FIELDS = ('vendor', 'renderer', 'version')


def payload():
    code, labels, branches = [], {}, []
    def emit(*items): code.extend(items)
    def ins(op, rs, rt, value): emit(gate.instruction(op, rs, rt, value))
    def imm(rt, value): ins(9, 0, rt, value)
    def branch(op, rs, rt, label):
        branches.append((len(code), label)); ins(op, rs, rt, 0); emit(0)
    def pointer(offset):
        emit(*gate.address(5, gate.BASE + gate.CAVE + offset - gate.GP))
        emit(5 << 21 | 28 << 16 | 5 << 11 | 0x21)
    def write(length):
        imm(4, 2); imm(6, length); imm(2, 1004); emit(12)
    ins(9, 29, 29, -432); ins(43, 29, 31, 428); ins(43, 29, 28, 424)
    ins(35, 28, 25, -0x7978); emit(0, 0x0320f809, 0); ins(35, 29, 28, 424)
    # Clear all three fixed-size output fields before querying.
    ins(9, 29, 8, 32); imm(9, 384)
    labels['clear'] = len(code)
    ins(40, 8, 0, 0); ins(9, 8, 8, 1); ins(9, 9, 9, -1)
    branch(5, 9, 0, 'clear')
    for i in range(3):
        # GL_VENDOR, GL_RENDERER, GL_VERSION (Khronos gl.xml).
        imm(4, 0x1f00 + i)
        ins(35, 0, 25, 0x1238); emit(0, 0x0320f809, 0)
        ins(35, 29, 28, 424)
        branch(4, 2, 0, f'done{i}')
        ins(9, 29, 8, 32 + i * 128); imm(9, 128)
        labels[f'copy{i}'] = len(code)
        ins(36, 2, 10, 0); emit(0); ins(40, 8, 10, 0)
        branch(4, 10, 0, f'done{i}')
        ins(9, 2, 2, 1); ins(9, 8, 8, 1); ins(9, 9, 9, -1)
        branch(5, 9, 0, f'copy{i}')
        labels[f'done{i}'] = len(code)
    pointer(512); write(len(HEADER))
    ins(9, 29, 5, 32); write(384)
    pointer(544); write(len(END))
    ins(35, 29, 28, 424); ins(35, 29, 31, 428)
    emit(0x03e00008); ins(9, 29, 29, 432)
    for index, label in branches:
        code[index] |= (labels[label] - index - 1) & 0xffff
    blob = gate.words(code)
    if len(blob) > 512: raise ValueError('Probe exceeds verified padding')
    return blob.ljust(512, b'\0') + HEADER.ljust(32, b'\0') + END.ljust(32, b'\0')


def patch(source, core):
    if hashlib.sha256(core).hexdigest() != CORE_SHA256:
        raise ValueError('Unsupported libGLcore revision')
    output = bytearray(gate.patch(source))
    output[gate.CAVE:gate.CAVE + len(gate.payload())] = bytes(len(gate.payload()))
    blob = payload()
    output[gate.CAVE:gate.CAVE + len(blob)] = blob
    return bytes(output)


def decode(data):
    prefix = b'Reading file(s)...\n'
    if data.startswith(prefix): data = data[len(prefix):]
    records = []
    size = len(HEADER) + 384 + len(END)
    while data:
        if not data.startswith(HEADER) or data[len(HEADER)+384:size] != END:
            raise ValueError('Malformed, incomplete or unexpected identity output')
        body = data[len(HEADER):len(HEADER)+384]
        row = {}
        for i, name in enumerate(FIELDS):
            field = body[i*128:(i+1)*128]
            if b'\0' not in field: raise ValueError('Truncated identity string')
            text, padding = field.split(b'\0', 1)
            if not text or any(padding) or any(not 32 <= b < 127 for b in text):
                raise ValueError('Null, non-ASCII or malformed identity string')
            row[name] = text.decode('ascii')
        records.append(row); data = data[size:]
    if not records: raise ValueError('No identity records')
    if any(row != records[0] for row in records): raise ValueError('Identity changed')
    return {'record_count': len(records), 'identity': records[0]}


def self_test(source, core):
    def record(values): return HEADER + b''.join(v.ljust(128, b'\0') for v in values) + END
    good = record([b'vendor', b'renderer', b'1.0'])
    assert decode(b'Reading file(s)...\n' + good + good)['record_count'] == 2
    bads = [b'', good[:-1], b'noise'+good, good+b'noise',
            record([b'', b'renderer', b'1.0']), record([b'x'*128, b'r', b'1']),
            record([b'\xff', b'r', b'1']), good+record([b'other', b'r', b'1']),
            record([b'a\0b', b'r', b'1'])]
    for bad in bads:
        try: decode(bad)
        except ValueError: pass
        else: raise AssertionError('Bad identity accepted')
    result = patch(source, core)
    allowed = set(range(gate.HOOK, gate.HOOK+20)) | set(
        range(gate.CAVE, gate.CAVE+len(gate.payload()))) | {204095, 214911}
    assert len(source) == len(result)
    assert all(a == b or i in allowed for i, (a, b) in enumerate(zip(source, result)))
    for a, b in [(result, core), (source[:-1], core), (source, core[:-1])]:
        try: patch(a, b)
        except ValueError: pass
        else: raise AssertionError('Bad library accepted')
    print('PASS: bounded patch, three library guards, nine evidence rejection cases')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--decode', type=Path)
    parser.add_argument('--self-test', action='store_true')
    parser.add_argument('source', nargs='?', type=Path)
    parser.add_argument('core', nargs='?', type=Path)
    parser.add_argument('output', nargs='?', type=Path)
    args = parser.parse_args()
    if args.decode: print(json.dumps(decode(args.decode.read_bytes()), indent=2)); return
    if args.source is None or args.core is None: parser.error('source and core required')
    source, core = args.source.read_bytes(), args.core.read_bytes()
    if args.self_test: self_test(source, core); return
    if args.output is None: parser.error('output required')
    result = patch(source, core)
    with args.output.open('xb') as stream: stream.write(result)
    print('Created:', args.output, hashlib.sha256(result).hexdigest())


if __name__ == '__main__': main()
