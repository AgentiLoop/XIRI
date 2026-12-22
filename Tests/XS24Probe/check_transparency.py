#!/usr/bin/env python3
"""Five-level screen-door coverage diagnostic, not blended-alpha conformance.

The scene assumes the viewer's default screen-door mode. Live output must
independently satisfy the two-color stipple and coverage checks below.
No screenshot-derived fitting or stipple-phase assumption is used.
"""
import argparse
import json
from pathlib import Path
from PIL import Image
from check_occlusion import geometry

BLACK, RED, GREEN, BLUE = (0, 0, 0), (255, 0, 0), (0, 255, 0), (0, 0, 255)
LEVELS = (0, 0.25, 0.5, 0.75, 1)
CENTERS = (-1.8, -0.9, 0, 0.9, 1.8)


def face(x0, x1, y0, y1, z, color, transparency=0):
    points = ', '.join(f'{x:g} {y:g} {z:g}' for x, y in
                       ((x0, y0), (x1, y0), (x1, y1), (x0, y1)))
    return (f'Separator {{ Material {{ diffuseColor {color} transparency {transparency:g} }}\n'
            f'Coordinate3 {{ point [ {points} ] }}\n'
            'IndexedFaceSet { coordIndex [ 0, 1, 2, 3, -1 ] } }\n')


def scene():
    return ('#Inventor V2.0 ascii\nSeparator {\n'
            'OrthographicCamera { position 0 0 8 height 5 nearDistance 1 farDistance 20 focalDistance 8 }\n'
            'LightModel { model BASE_COLOR }\n' +
            face(-2.3, 2.3, -1, 1, 0, '0 1 0') +
            ''.join(face(c-0.35, c+0.35, -0.7, 0.7, 1, '1 0 0', t)
                    for c, t in zip(CENTERS, LEVELS)) +
            face(-0.35, 0.35, -1.8, -1.3, 1, '0 0 1') + '}\n')


def region(col, row):
    x, y = (col+0.5-230)/90, (225-row-0.5)/90
    rectangles = [(-2.3, 2.3, -1, 1), (-0.35, 0.35, -1.8, -1.3)]
    rectangles += [(c-0.35, c+0.35, -0.7, 0.7) for c in CENTERS]
    margin = 2/90
    for x0, x1, y0, y1 in rectangles:
        if x0-margin <= x <= x1+margin and y0-margin <= y <= y1+margin:
            if min(abs(x-x0), abs(x-x1), abs(y-y0), abs(y-y1)) <= margin:
                return None
    if -0.35 < x < 0.35 and -1.8 < y < -1.3:
        return (BLUE,)
    if -2.3 < x < 2.3 and -1 < y < 1:
        for c, t in zip(CENTERS, LEVELS):
            if abs(x-c) < 0.35 and abs(y) < 0.7:
                return (RED,) if t == 0 else (GREEN,) if t == 1 else (RED, GREEN)
        return (GREEN,)
    return (BLACK,)


def evaluate(first, second):
    if first.size != (460, 450) or second.size != first.size:
        raise ValueError('Unexpected drawable image size')
    a, b = list(first.convert('RGB').getdata()), list(second.convert('RGB').getdata())
    checked = invalid = 0
    for i, actual in enumerate(a):
        allowed = region(i % 460, i // 460)
        if allowed is not None:
            checked += 1
            invalid += actual not in allowed
    panes = []
    for c, t in zip(CENTERS, LEVELS):
        center = round(230+c*90)
        pixels = [a[y*460+x] for y in range(177, 273) for x in range(center-16, center+16)]
        red, green = pixels.count(RED), pixels.count(GREEN)
        # One 1/64 coverage step allowed for intermediate quantization only.
        tolerance = 0 if t in (0, 1) else len(pixels)//64
        target = round(len(pixels)*(1-t))
        repeat_errors = sum(a[y*460+x] != a[(y+32)*460+x]
                            for y in range(177, 241) for x in range(center-16, center+16))
        panes.append({'transparency': t, 'samples': len(pixels), 'red': red, 'green': green,
                      'target_red': target, 'tolerance': tolerance,
                      'repeat_errors': repeat_errors,
                      'passed': red+green == len(pixels) and abs(red-target) <= tolerance
                                and repeat_errors == 0})
    unstable = sum(x != y for x, y in zip(a, b))
    return {'checked_pixels': checked, 'invalid_region_pixels': invalid,
            'pair_mismatches': unstable, 'panes': panes,
            'passed': invalid == 0 and unstable == 0 and all(p['passed'] for p in panes)}


def check(directory):
    if (directory/'scene.iv').read_text() != scene():
        raise ValueError('Scene differs from the declared oracle')
    before = geometry((directory/'before.txt').read_text())
    if before != geometry((directory/'after.txt').read_text()):
        raise ValueError('Drawable changed')
    images = []
    for side in ('a', 'b'):
        with Image.open(directory/f'{side}.png') as image:
            if image.size != (1280, 1024): raise ValueError('Expected full-screen capture')
            images.append(image.convert('RGB').crop(before[1]))
    return evaluate(*images)


def self_test():
    image = Image.new('RGB', (460, 450))
    pixels = []
    for row in range(450):
        for col in range(460):
            allowed = region(col, row)
            color = BLACK if allowed is None else allowed[0]
            if allowed == (RED, GREEN):
                c = min(range(5), key=lambda i: abs(col+0.5-(230+CENTERS[i]*90)))
                color = RED if (col+row)%4 < round(4*(1-LEVELS[c])) else GREEN
            pixels.append(color)
    image.putdata(pixels)
    assert evaluate(image, image)['passed']
    rejected = 0
    for pane, color in ((0, GREEN), (1, RED), (2, GREEN), (3, RED), (4, RED)):
        bad = image.copy(); center = round(230+CENTERS[pane]*90)
        for y in range(177, 273):
            for x in range(center-16, center+16): bad.putpixel((x, y), color)
        assert not evaluate(bad, bad)['passed']; rejected += 1
    for xy, color in (((230, 230), BLUE), ((230, 365), BLACK),
                      ((230, 145), BLACK), ((0, 0), RED)):
        bad = image.copy(); bad.putpixel(xy, color)
        assert not evaluate(bad, bad)['passed']; rejected += 1
    bad = image.copy(); bad.putpixel((0, 0), RED)
    assert not evaluate(image, bad)['passed']; rejected += 1
    # Preserve a pane's total coverage while breaking its repeated stipple.
    bad = image.copy()
    for x in (214, 216):
        old = bad.getpixel((x, 177)); bad.putpixel((x, 177), GREEN if old == RED else RED)
    assert not evaluate(bad, bad)['passed']; rejected += 1
    print(f'PASS: synthetic acceptance and {rejected} coverage/color/state/stability/repetition rejections')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path, nargs='?')
    parser.add_argument('--self-test', action='store_true')
    parser.add_argument('--write-scene', action='store_true')
    args = parser.parse_args()
    if args.self_test: self_test(); return
    if args.directory is None: parser.error('directory required')
    if args.write_scene:
        args.directory.mkdir(parents=True, exist_ok=True)
        with (args.directory/'scene.iv').open('x') as output: output.write(scene())
        return
    result = check(args.directory)
    print(json.dumps(result, indent=2))
    raise SystemExit(0 if result['passed'] else 1)


if __name__ == '__main__': main()
