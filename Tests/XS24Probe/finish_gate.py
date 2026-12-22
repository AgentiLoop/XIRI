#!/usr/bin/env python3
"""Exact-build glFinish-return gate and nine-pair animation evidence checker.

Diagnostic only: returning from guest glFinish does not independently establish
that the emulator implements completion correctly. No vendor bytes distributed.
"""
import argparse
import hashlib
import json
import re
from pathlib import Path
import make_frame_gate as gate
from query_identity import CORE_SHA256
from check_stepped_animation import validate_directory

MARKER = b'XIRI_FINISH16_RETURNED\n'
FIFO = b'/tmp/xiri-finish16\0'


def payload():
    original = gate.payload()
    # Keep glFlush; then call the exact core's glFinish dispatch slot.
    finish = gate.words([gate.instruction(35, 0, 25, 0x114c), 0,
                         0x0320f809, 0, gate.instruction(35, 29, 28, 40)])
    if any(original[492:512]):
        raise ValueError('No room for finish call before strings')
    code = original[:28] + finish + original[28:492]
    # The marker length appears twice: write length and short-write check.
    for register in (6, 8):
        old = gate.words([gate.instruction(9, 0, register, len(gate.MARKER))])
        new = gate.words([gate.instruction(9, 0, register, len(MARKER))])
        if code.count(old) != 1:
            raise ValueError('Unexpected marker-length instruction count')
        code = code.replace(old, new)
    return code + MARKER.ljust(32, b'\0') + gate.ERROR.ljust(32, b'\0') + FIFO


def patch(source, core):
    if hashlib.sha256(core).hexdigest() != CORE_SHA256:
        raise ValueError('Unsupported libGLcore revision')
    output = bytearray(gate.patch(source))
    output[gate.CAVE:gate.CAVE + len(gate.payload())] = bytes(len(gate.payload()))
    blob = payload()
    output[gate.CAVE:gate.CAVE + len(blob)] = blob
    return bytes(output)


def markers(text, count):
    if 'XIRI_FRAME_GATE_ERROR' in text or 'XIRI_FRAME_FLUSHED' in text:
        raise ValueError('Gate error or wrong gate type')
    if text.splitlines().count(MARKER.decode().strip()) != count:
        raise ValueError('Unexpected finish-return marker count')


def acknowledgment(text):
    command = 'printf A > ' + FIFO[:-1].decode() + '; echo '
    statuses = re.findall(r'^X6_[0-9a-f]{12}:([0-9]+)$', text.replace('\r\n', '\n'), re.M)
    if command not in text or statuses != ['0']:
        raise ValueError('Expected one successful isolated FIFO acknowledgment')


def check(directory):
    for i in range(9):
        for stage in ('before', 'after'):
            markers((directory / f'block{i}-{stage}.txt').read_text(), i + 1)
        if i < 8:
            acknowledgment((directory / f'ack{i}.txt').read_text())
    result = validate_directory(directory)
    result['scope'] = 'Nine ordered pairs after guest glFinish return; not continuous animation or independent completion proof'
    result['finish_return_counts'] = list(range(1, 10))
    return result


def self_test(source, core):
    result = patch(source, core)
    allowed = set(range(gate.HOOK, gate.HOOK + 20)) | set(
        range(gate.CAVE, gate.CAVE + len(gate.payload()))) | {204095, 214911}
    assert len(result) == len(source)
    assert all(a == b or i in allowed for i, (a, b) in enumerate(zip(source, result)))
    blob = payload()
    assert blob[:28] == gate.payload()[:28]
    assert blob[28:48] == gate.words([0x8c19114c, 0, 0x0320f809, 0, 0x8fbc0028])
    assert blob[512:544].rstrip(b'\0') == MARKER
    assert blob[576:] == FIFO
    # Every internal relative branch moves equally with its target.
    old = gate.payload()
    for offset in range(28, 492, 4):
        word = int.from_bytes(old[offset:offset+4], 'big')
        if word >> 26 in (4, 5):
            assert blob[offset+20:offset+24] == old[offset:offset+4]
    for a, b in ((result, core), (source[:-1], core), (source, core[:-1])):
        try: patch(a, b)
        except ValueError: pass
        else: raise AssertionError('Invalid library accepted')
    good = MARKER.decode()
    markers(good * 9, 9)
    ack = 'printf A > /tmp/xiri-finish16; echo X6_0123456789ab:$status\nX6_0123456789ab:0\n'
    acknowledgment(ack)
    cases = [(markers, (good * 8, 9)), (markers, (good * 10, 9)),
             (markers, (good + 'XIRI_FRAME_GATE_ERROR', 1)),
             (markers, (good + 'XIRI_FRAME_FLUSHED', 1)),
             (markers, (good.rstrip(), 2)),
             (acknowledgment, (ack.replace('finish16', 'frame-ack'),)),
             (acknowledgment, (ack.replace(':0', ':1'),)),
             (acknowledgment, (ack + 'X6_0123456789ab:0\n',)),
             (acknowledgment, (ack.replace('printf A', 'printf B'),))]
    for function, args in cases:
        try: function(*args)
        except ValueError: pass
        else: raise AssertionError('Invalid evidence accepted')
    print('PASS: bounded patch, finish call encoding, relative branches, three library guards, nine evidence rejections')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', type=Path)
    parser.add_argument('--self-test', action='store_true')
    parser.add_argument('source', nargs='?', type=Path)
    parser.add_argument('core', nargs='?', type=Path)
    parser.add_argument('output', nargs='?', type=Path)
    args = parser.parse_args()
    if args.check:
        print(json.dumps(check(args.check), indent=2)); return
    if args.source is None or args.core is None:
        parser.error('source and core required')
    source, core = args.source.read_bytes(), args.core.read_bytes()
    if args.self_test:
        self_test(source, core); return
    if args.output is None: parser.error('output required')
    result = patch(source, core)
    with args.output.open('xb') as stream: stream.write(result)
    print('Created:', args.output, hashlib.sha256(result).hexdigest())


if __name__ == '__main__': main()
