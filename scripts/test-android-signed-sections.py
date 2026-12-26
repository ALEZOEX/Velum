#!/usr/bin/env python3
"""Import two independently padded Base64 Xray arrays (2 + 186 profiles).

Run python3 -IB scripts/test-android-signed-sections.py --disposable --previous
alpha5.apk --apk candidate.apk in a fresh isolated English AOSP 34 VelumLab
as in test-android-preserve.py. Only the signed x86_64 candidate is installed.
This tests DocumentsUI, search by group and SNI, and selection after restart.
No network, VPN or private storage access. Discard the AVD afterwards.
"""
import base64
from functools import partial
import json
from pathlib import Path
import runpy
import subprocess
import zipfile
import zlib


PROBE = runpy.run_path(str(Path(__file__).with_name('test-android-signed-groups.py')))
SIGNED, LAB, GEO = PROBE['SIGNED'], PROBE['LAB'], PROBE['GEO']
group_fixture = PROBE['GROUPS']['fixture']


def section(groups):
    raw = json.dumps(groups, separators=(',', ':')).encode()
    # JSON whitespace forces padding even if the payload ends on a triplet.
    if len(raw) % 3 == 0:
        raw += b' '
    return base64.b64encode(raw)


def fixture(*, nested_labels=False):
    groups = json.loads(group_fixture())
    for group in groups:
        if nested_labels:
            for outbound in group['outbounds']:
                outbound['name'] = group['remarks']
                outbound['remarks'] = outbound['tag']
            group['remarks'] = 'Lab'
        group['outbounds'].append({
            'tag': 'direct', 'protocol': 'freedom', 'settings': {}, 'streamSettings': {}, 'mux': {},
        })
    return section(groups[:1]) + b'\r\n\r\n' + section(groups[1:])


def run(args):
    first, last = PROBE['FIRST'], PROBE['LAST']
    if args.nested_labels:
        first, last = 'Lab · TCP · Group001', 'Lab · XHTTP · Group094'
    PROBE['run'](
        args, first=first, last=last, fixture=partial(fixture, nested_labels=args.nested_labels),
        import_file=partial(PROBE['SUB']['import_file'],
                            preview='JSON Xray в Base64 · новых профилей — 188 из 188'))


def section_parser():
    parser = SIGNED['signed_parser'](__doc__)
    parser.add_argument('--nested-labels', action='store_true',
                        help='Put group identifiers in outbound names under repeated labels.')
    return parser


if __name__ == '__main__':
    parser = section_parser()
    try:
        run(parser.parse_args())
    except (LAB['Failure'], GEO['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
