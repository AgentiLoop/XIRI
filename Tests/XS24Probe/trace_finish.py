#!/usr/bin/env python3
"""Bracket one exact-build guest glFinish call with two acknowledged gates.

Diagnostic only; register traces establish observed dispatch behavior, not hardware
completion semantics. Uses a process-local library, never installed vendor files.
"""
import argparse
import hashlib
import json
import re
from pathlib import Path
import make_frame_gate as gate
from query_identity import CORE_SHA256

BEFORE = b'XIRI_FINISH18_BEFORE\n'
AFTER = b'XIRI_FINISH18_AFTER\n'
FIFO = b'/tmp/xiri-finish18\0'


def payload():
    code, labels, branches, calls = [], {}, [], []
    def emit(*items): code.extend(items)
    def imm(rt, value): emit(gate.instruction(9, 0, rt, value))
    def pointer(rt, offset):
        emit(*gate.address(rt, gate.BASE + gate.CAVE + offset - gate.GP))
        emit(rt << 21 | 28 << 16 | rt << 11 | 0x21)
    def branch(op, rs, rt, label):
        branches.append((len(code), label)); emit(gate.instruction(op, rs, rt, 0), 0)
    def syscall(number): imm(2, number); emit(12)
    def checkpoint(offset, marker):
        pointer(5, offset); imm(6, len(marker))
        calls.append(len(code)); emit(0, 0)
        branch(5, 2, 0, 'return')
    emit(gate.instruction(9, 29, 29, -56), gate.instruction(43, 29, 31, 52),
         gate.instruction(43, 29, 28, 48), gate.instruction(35, 28, 25, -0x7978),
         0x0320f809, 0, gate.instruction(35, 29, 28, 48))
    checkpoint(512, BEFORE)
    emit(gate.instruction(35, 0, 25, 0x114c), 0, 0x0320f809, 0,
         gate.instruction(35, 29, 28, 48))
    checkpoint(544, AFTER)
    labels['return'] = len(code)
    emit(gate.instruction(35, 29, 28, 48), gate.instruction(35, 29, 31, 52),
         0x03e00008, gate.instruction(9, 29, 29, 56))
    labels['checkpoint'] = len(code)
    emit(gate.instruction(43, 29, 31, 44), gate.instruction(43, 29, 6, 40))
    imm(4, 2); syscall(1004)
    branch(5, 7, 0, 'error')
    emit(gate.instruction(35, 29, 8, 40)); branch(5, 2, 8, 'error')
    pointer(4, 576); imm(5, 0); imm(6, 0); syscall(1005)
    branch(5, 7, 0, 'error'); emit(gate.instruction(43, 29, 2, 36))
    emit(0x00402025, gate.instruction(9, 29, 5, 32)); imm(6, 1); syscall(1003)
    branch(5, 7, 0, 'close_error'); imm(8, 1); branch(5, 2, 8, 'close_error')
    emit(gate.instruction(36, 29, 8, 32)); imm(9, ord('A'))
    branch(5, 8, 9, 'close_error')
    emit(gate.instruction(35, 29, 4, 36)); syscall(1006)
    branch(5, 7, 0, 'error'); imm(2, 0); branch(4, 0, 0, 'checkpoint_return')
    labels['close_error'] = len(code)
    emit(gate.instruction(35, 29, 4, 36)); syscall(1006)
    labels['error'] = len(code)
    imm(4, 2); pointer(5, 608); imm(6, len(gate.ERROR)); syscall(1004); imm(2, 1)
    labels['checkpoint_return'] = len(code)
    emit(gate.instruction(35, 29, 31, 44), 0, 0x03e00008, 0)
    for index, label in branches:
        code[index] |= (labels[label] - index - 1) & 0xffff
    for index in calls:
        code[index] = gate.instruction(1, 0, 17, labels['checkpoint'] - index - 1)
    blob = gate.words(code)
    if len(blob) > 512: raise ValueError('Code overlaps strings')
    return (blob.ljust(512, b'\0') + BEFORE.ljust(32, b'\0') + AFTER.ljust(32, b'\0')
            + FIFO.ljust(32, b'\0') + gate.ERROR)


def patch(source, core):
    if hashlib.sha256(core).hexdigest() != CORE_SHA256:
        raise ValueError('Unsupported core revision')
    blob = payload()
    if any(source[gate.CAVE:gate.CAVE + len(blob)]) or len(source) < gate.CAVE + len(blob):
        raise ValueError('Occupied or missing padding')
    output = bytearray(gate.patch(source))
    output[gate.CAVE:gate.CAVE + len(blob)] = blob
    return bytes(output)


def check(trace, before, after):
    for text, expected in ((before, [BEFORE.decode().strip()]),
                           (after, [BEFORE.decode().strip(), AFTER.decode().strip()])):
        markers = [line for line in text.splitlines() if line.startswith('XIRI_')]
        if markers != expected: raise ValueError('Unexpected gate markers')
    events = []
    for line in trace.splitlines():
        match = re.fullmatch(r'([WR]) (F[0-9a-f]+|[0-9a-f]{5}) ([0-9a-f]+|-) pc=([0-9a-f]{8})', line)
        if not match: raise ValueError('Malformed or unsupported trace access')
        events.append(match.groups())
    tokens = [i for i, event in enumerate(events) if event[0:2] == ('W', 'F0a3')]
    if len(tokens) != 1: raise ValueError('Expected exactly one geometry finish token')
    token = tokens[0]
    clears = [i for i, e in enumerate(events[:token]) if e[:3] == ('W', '6b000', '00000000')]
    polls = [i for i, e in enumerate(events) if i > token and e[:2] == ('R', '6a040') and int(e[2], 16) & 1]
    if not clears or not polls: raise ValueError('Missing ordered FIN3 clear/token/set poll')
    indices = (clears[-1], token, polls[0])
    return {'access_count': len(events), 'sequence': [dict(index=i, operation=events[i][0],
            register=events[i][1], value=events[i][2], pc=events[i][3]) for i in indices],
            'scope': 'One bracketed guest glFinish return; not hardware or continuous-animation proof'}


def self_test():
    blob = payload()
    assert blob[512:544].rstrip(b'\0') == BEFORE
    assert blob[544:576].rstrip(b'\0') == AFTER
    assert blob.count(gate.words([0x8c19114c])) == 1
    synthetic = bytearray(gate.CAVE + 2048)
    synthetic[gate.HOOK:gate.HOOK + 20] = gate.ORIGINAL
    for offset in (204092, 214908): synthetic[offset:offset + 4] = bytes.fromhex('240e000f')
    trace = 'W 6b000 00000000 pc=00000004\nW F0a3 00000000 pc=00000008\nR 6a040 01002001 pc=0000000c\n'
    before, after = BEFORE.decode(), (BEFORE + AFTER).decode()
    assert len(check(trace, before, after)['sequence']) == 3
    cases = [(trace.replace('F0a3', 'F155'), before, after), (trace * 2, before, after),
             (trace, before, before), (trace, before + gate.ERROR.decode(), after),
             (trace.replace('01002001', '01002000'), before, after),
             (trace.replace('00000000 pc=00000004', '00000001 pc=00000004'), before, after),
             (trace.replace(' pc=', ' UNSUPPORTED pc=', 1), before, after),
             ('\n'.join(reversed(trace.splitlines())), before, after)]
    for args in cases:
        try: check(*args)
        except ValueError: pass
        else: raise AssertionError('Invalid evidence accepted')
    print('PASS: payload bounds/markers/dispatch and eight trace/evidence rejections')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--self-test', action='store_true')
    parser.add_argument('--check', type=Path)
    parser.add_argument('source', nargs='?', type=Path)
    parser.add_argument('core', nargs='?', type=Path)
    parser.add_argument('output', nargs='?', type=Path)
    args = parser.parse_args()
    if args.self_test: self_test(); return
    if args.check:
        d = args.check
        print(json.dumps(check((d / 'finish.trace').read_text(), (d / 'before.txt').read_text(),
                               (d / 'after.txt').read_text()), indent=2)); return
    if None in (args.source, args.core, args.output): parser.error('source core output required')
    output = patch(args.source.read_bytes(), args.core.read_bytes())
    with args.output.open('xb') as stream: stream.write(output)
    print(hashlib.sha256(output).hexdigest())


if __name__ == '__main__': main()
