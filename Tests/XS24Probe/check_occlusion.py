#!/usr/bin/env python3
"""Intersecting opaque faces: analytic occlusion, not full GL conformance.

The two face planes have z=x/2 and z=-x/2. With the camera at positive Z,
red must cover the right half and green the left, regardless of draw order.
Colors use the previously measured guest gamma ramp, not a DAC oracle.
"""
import argparse
import json
import re
from pathlib import Path
from PIL import Image

BLACK = (0, 0, 0)
RED = (255, 83, 42)
GREEN = (42, 255, 99)


def scene(reverse):
    faces = []
    for color, slope in (('1 0.15 0.05', 0.5), ('0.05 1 0.2', -0.5)):
        faces.append('Separator {\n  Material { diffuseColor ' + color + ' }\n'
                     '  Coordinate3 { point [ ' + ', '.join(
                         f'{x} {y} {slope*x}' for x, y in ((-1,-1),(1,-1),(1,1),(-1,1))) + ' ] }\n'
                     '  IndexedFaceSet { coordIndex [ 0, 1, 2, 3, -1 ] }\n}\n')
    if reverse: faces.reverse()
    return ('#Inventor V2.0 ascii\nSeparator {\n'
            'OrthographicCamera { position 0 0 8 height 5 nearDistance 1 farDistance 20 focalDistance 8 }\n'
            'LightModel { model BASE_COLOR }\n' + ''.join(faces) + '}\n')


def geometry(text):
    def field(name):
        match = re.search(r'^\s*' + re.escape(name) + r':\s*(\S+)', text, re.M)
        if match is None: raise ValueError('Missing drawable field: ' + name)
        return match[1]
    identity = re.search(r'xwininfo: Window id: (0x[0-9a-f]+)\b', text)
    if identity is None: raise ValueError('Missing drawable identity')
    if (field('Depth'), field('Visual Class'), field('Visual id'), field('Map State')) != (
            '24', 'TrueColor', '0x2e', 'IsViewable'):
        raise ValueError('Not the required viewable depth-24 visual')
    x, y, w, h = [int(field(key)) for key in
                  ('Absolute upper-left X', 'Absolute upper-left Y', 'Width', 'Height')]
    if (w, h) != (460, 450) or x < 0 or y < 0 or x+w > 1280 or y+h > 1024:
        raise ValueError('Unexpected drawable geometry')
    return identity[1], (x, y, x+w, y+h)


def expected(width, height):
    scale = height / 5
    for row in range(height):
        for col in range(width):
            x = (col + 0.5 - width/2) / scale
            y = (height/2 - row - 0.5) / scale
            inside = abs(x) < 1 and abs(y) < 1
            color = (RED if x > 0 else GREEN) if inside else BLACK
            edge = ((abs(abs(x)-1) <= 2/scale and abs(y) <= 1+2/scale) or
                    (abs(abs(y)-1) <= 2/scale and abs(x) <= 1+2/scale) or
                    (abs(x) <= 2/scale and abs(y) <= 1+2/scale))
            yield color, edge


def evaluate(first, second):
    if first.size != (460, 450) or second.size != first.size:
        raise ValueError('Unexpected image size')
    a, b = list(first.getdata()), list(second.getdata())
    mismatches = checked = 0
    examples = []
    for i, (actual, (wanted, edge)) in enumerate(zip(a, expected(*first.size))):
        if not edge:
            checked += 1
            if actual != wanted:
                mismatches += 1
                if len(examples) < 5:
                    examples.append({'x': i % 460, 'y': i // 460, 'actual': actual, 'expected': wanted})
    unstable = sum(x != y for x, y in zip(a, b))
    return {'checked_pixels': checked, 'oracle_mismatches': mismatches,
            'pair_mismatches': unstable, 'examples': examples,
            'passed': mismatches == 0 and unstable == 0}


def check(directory):
    results, images = [], []
    for order in range(2):
        if (directory / f'order{order}.iv').read_text() != scene(bool(order)):
            raise ValueError('Scene does not match the analytic model')
        before = geometry((directory / f'order{order}-before.txt').read_text())
        after = geometry((directory / f'order{order}-after.txt').read_text())
        if before != after: raise ValueError('Drawable changed across capture')
        pair = []
        for side in ('a', 'b'):
            with Image.open(directory / f'order{order}-{side}.png') as im:
                if im.size != (1280, 1024): raise ValueError('Expected full-screen capture')
                pair.append(im.convert('RGB').crop(before[1]))
        results.append(evaluate(*pair)); images.append(pair[0])
    difference = sum(a != b for a, b in zip(images[0].getdata(), images[1].getdata()))
    return {'orders': results, 'order_dependent_pixels': difference,
            'passed': all(row['passed'] for row in results) and difference == 0}


def self_test():
    good = Image.new('RGB', (460, 450))
    good.putdata([color for color, _ in expected(460, 450)])
    assert evaluate(good, good)['passed']
    for color in (RED, GREEN, BLACK):
        bad = good.copy()
        for y in range(136, 314):
            for x in range(141, 319): bad.putpixel((x, y), color)
        assert not evaluate(bad, bad)['passed']
    bad = good.copy(); bad.putpixel((0, 0), RED)
    assert not evaluate(good, bad)['passed']
    assert not evaluate(bad, bad)['passed']
    raw = ('xwininfo: Window id: 0x123\n Absolute upper-left X: 30\n Absolute upper-left Y: 30\n'
           ' Width: 460\n Height: 450\n Depth: 24\n Visual Class: TrueColor\n'
           ' Visual id: 0x2e\n Map State: IsViewable\n')
    geometry(raw)
    for old, new in (('24', '12'), ('IsViewable', 'IsUnMapped'), ('460', '461')):
        try: geometry(raw.replace(old, new))
        except ValueError: pass
        else: raise AssertionError('Invalid drawable accepted')
    assert scene(False) != scene(True)
    print('PASS: analytic acceptance; painter order, missing faces, instability, stray pixel and depth/geometry rejection')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', nargs='?', type=Path)
    parser.add_argument('--self-test', action='store_true')
    parser.add_argument('--write-scenes', action='store_true')
    args = parser.parse_args()
    if args.self_test: self_test(); return
    if args.directory is None: parser.error('directory required')
    if args.write_scenes:
        args.directory.mkdir(parents=True, exist_ok=True)
        for order in range(2):
            with (args.directory / f'order{order}.iv').open('x') as out: out.write(scene(bool(order)))
        return
    result = check(args.directory)
    print(json.dumps(result, indent=2))
    raise SystemExit(0 if result['passed'] else 1)


if __name__ == '__main__': main()
