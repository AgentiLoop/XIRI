#!/usr/bin/env python3
"""Check retained System Tour depth/stability and source-backed OCR evidence.

OCR JSON is an external observation, not a trusted pixel oracle. Generate it
from each PNG with Vision; this checker cannot authenticate that association.
Missing text fails even when pixel stability passes. No animation claim.
"""
import argparse
import copy
import json
import re
from pathlib import Path
from PIL import Image

CONTROLS = ('STOP', 'AUDIO', 'RETURN', 'HELP', 'VOL', 'CONTROL PANEL', 'QUIT')
NOTE = ('Note: This tour creates a new Tour desk and switches you to that desk. '
        'When you quit the tour you are returned to your original desk.')
PROMPT = 'Click the Introduction ball first.'


def normalized(text):
    return ' '.join(text.split())


def depth(raw):
    fields = {'Window id': '0x540004f', 'Absolute upper-left X': '14',
              'Absolute upper-left Y': '39', 'Width': '1262', 'Height': '981',
              'Depth': '24', 'Visual id': '0x2e', 'Visual Class': 'TrueColor',
              'Map State': 'IsViewable'}
    for key, value in fields.items():
        prefix = r'xwininfo: ' if key == 'Window id' else r'\s*'
        if not re.search(r'^' + prefix + re.escape(key) + r':\s*' +
                         re.escape(value) + r'(?:\s|$)', raw, re.M):
            raise ValueError('Wrong drawable field: ' + key)


def check_text(rows, source):
    # Require complete source phrases, not arbitrary matching binary fragments.
    for phrase in CONTROLS:
        if '?' + phrase not in source and '\n' + phrase + '\n' not in source:
            raise ValueError('Missing source text: ' + phrase)
    if '?' + NOTE not in normalized(source):
        raise ValueError('Missing source note')
    if not all('?' + part in source for part in ('Click the ', 'Introduction', ' ball first.')):
        raise ValueError('Missing source prompt')
    text = []
    for row in rows:
        box = row['box']
        if len(box) != 4 or any(not isinstance(v, (int, float)) for v in box):
            raise ValueError('Invalid OCR bounds')
        x, y, w, h = box
        if not (0 <= x <= 1 and 0 <= y <= 1 and w > 0 and h > 0 and x+w <= 1.001 and y+h <= 1.001):
            raise ValueError('Out-of-range OCR bounds')
        # Whole recognized box must lie within the independently measured crop.
        if (row['confidence'] >= 0.8 and x*1280 >= 13.9 and (x+w)*1280 <= 1276.1
                and (1-y-h)*1024 >= 38.9 and (1-y)*1024 <= 1020.1):
            text.append(normalized(row['text']))
    joined = normalized(' '.join(text))
    missing = [phrase for phrase in CONTROLS if phrase not in text]
    missing += [phrase for phrase in (NOTE, PROMPT) if phrase not in joined]
    return missing


def check(directory):
    for side in ('before', 'after'):
        depth((directory / f'depth-540004f-{side}.txt').read_text())
    source = (directory / 'page-strings.txt').read_text()
    images = []
    missing = {}
    for side in ('a', 'b'):
        path = directory / f'main-{side}.png'
        with Image.open(path) as image:
            if image.size != (1280, 1024):
                raise ValueError('Unexpected screen size')
            images.append(image.convert('RGB').crop((14, 39, 1276, 1020)).tobytes())
        missing[side] = check_text(json.loads(Path(str(path) + '.ocr.json').read_text()), source)
    a, b = images
    mismatches = sum(a[i:i+3] != b[i:i+3] for i in range(0, len(a), 3))
    return {'compared_pixels': len(a)//3, 'pair_mismatches': mismatches,
            'missing_ocr_text': missing,
            'passed': mismatches == 0 and not any(missing.values())}


def self_test():
    source = '\n'.join('?' + phrase for phrase in CONTROLS) + '\n?' + NOTE
    source += '\n?Click the \n?Introduction\n? ball first.\n'
    rows = [{'text': text, 'confidence': 1, 'box': [0.1, 0.5, 0.8, 0.02]}
            for text in (*CONTROLS, NOTE, PROMPT)]
    assert check_text(rows, source) == []
    for i, phrase in enumerate((*CONTROLS, NOTE, PROMPT)):
        bad = copy.deepcopy(rows); bad[i]['text'] = phrase[:-1]
        assert phrase in check_text(bad, source)
    for field, value in (('confidence', 0.3), ('box', [0.1, 0.98, 0.8, 0.01])):
        bad = copy.deepcopy(rows); bad[0][field] = value
        assert 'STOP' in check_text(bad, source)
    for bad_source in ('', source.replace('?CONTROL PANEL', '?CONTROL PANE')):
        try: check_text(rows, bad_source)
        except ValueError: pass
        else: raise AssertionError('Missing source accepted')
    raw = ('xwininfo: Window id: 0x540004f (has no name)\n'
           ' Absolute upper-left X: 14\n Absolute upper-left Y: 39\n'
           ' Width: 1262\n Height: 981\n Depth: 24\n Visual id: 0x2e\n'
           ' Visual Class: TrueColor\n Map State: IsViewable\n')
    depth(raw)
    for old, new in (('24', '12'), ('IsViewable', 'IsUnMapped'), ('1262', '1263'),
                     ('0x540004f', '0x540003c'), ('TrueColor', 'PseudoColor')):
        try: depth(raw.replace(old, new))
        except ValueError: pass
        else: raise AssertionError('Wrong drawable accepted')
    print('PASS: source/text, confidence/crop and drawable rejection checks')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', nargs='?', type=Path)
    parser.add_argument('--self-test', action='store_true')
    args = parser.parse_args()
    if args.self_test:
        self_test(); return
    if args.directory is None: parser.error('evidence directory required')
    result = check(args.directory)
    print(json.dumps(result, indent=2))
    raise SystemExit(0 if result['passed'] else 1)


if __name__ == '__main__': main()
