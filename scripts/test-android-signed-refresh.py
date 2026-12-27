#!/usr/bin/env python3
"""Check an in-place signed preview update through the UI.

Run python3 -IB scripts/test-android-signed-refresh.py --disposable --previous
preview1.apk --apk preview2.apk with a trusted preview.1 x86_64 release in a
fresh isolated English AOSP 34 VelumLab as in test-android-preserve.py.
Only synthetic local JSON is imported. No VPN, network or private storage
access. For upgrades to previews 3 through 5 use --preview with the target number.
Discard the AVD afterwards.
"""
import argparse
from pathlib import Path
import runpy
import subprocess
import zipfile
import zlib


PROBE = runpy.run_path(str(Path(__file__).with_name('test-android-signed-groups.py')))
SIGNED, SUB, UPGRADE = PROBE['SIGNED'], PROBE['SUB'], PROBE['UPGRADE']
LAB, CHECK = PROBE['LAB'], PROBE['GEO']['CHECK']
require, shell, ui, tap = SUB['require'], SUB['shell'], SUB['ui'], SUB['tap']
FIRST, LAST = PROBE['FIRST'], PROBE['LAST']


PAIRS = {
    None: (SIGNED['CANDIDATES'][1], SIGNED['CANDIDATES'][2]),
    3: (SIGNED['CANDIDATES'][2], SIGNED['CANDIDATES'][3]),
    4: (SIGNED['CANDIDATES'][3], SIGNED['CANDIDATES'][4]),
    5: (SIGNED['CANDIDATES'][4], SIGNED['CANDIDATES'][5]),
}


def select_last():
    SIGNED['choose'](FIRST, 'Group094%sxhttp.invalid', LAST, 'xhttp.invalid',
                     'VLESS · XHTTP · TLS', check_count=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    previous, current = args.previous.resolve(strict=True), args.apk.resolve(strict=True)
    for path in (previous, current):
        CHECK['check_apk'](path, release=True, abi='x86_64')
    (old_version, old_code), (new_version, new_code) = PAIRS[args.preview]
    old, signer = SIGNED['release'](previous, old_version)
    new, next_signer = SIGNED['release'](current, new_version)
    require((old, new) == (old_code, new_code), 'Unexpected preview version codes')
    require(signer == next_signer, 'Signing certificate mismatch')

    UPGRADE['install'](previous, old, replace=False)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    SUB['import_file'](data=PROBE['GROUPS']['fixture'](), first=FIRST)
    select_last()

    UPGRADE['install'](current, new, replace=True)
    UPGRADE['launch'](LAST)
    # Check the opposite end of the list, then restore and verify the XHTTP row.
    SIGNED['choose'](LAST, 'Group001%stcp.invalid', FIRST, 'tcp.invalid',
                     'VLESS · TCP · REALITY', check_count=True)
    select_last()
    UPGRADE['guard'](installed=True)
    print(f'PASS signed upgrade {old} -> {new} retained {LAST} and 188 profiles, '
          'matched both transports by group and SNI', flush=True)


def refresh_parser():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--previous', type=Path, required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--preview', action=SIGNED['PreviewAction'], choices=['3', '4', '5'],
                        help='Upgrade to preview.3, preview.4 or preview.5 from the preceding preview. Omit for preview.1 to preview.2.')
    return parser


if __name__ == '__main__':
    parser = refresh_parser()
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
