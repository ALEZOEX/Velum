#!/usr/bin/env python3
"""Select local Xray profiles inside and outside the supplied Auto list.

Run python3 -IB scripts/test-android-signed-expanded.py --disposable --previous
alpha5.apk --apk candidate.apk --preview 8 in a fresh isolated English AOSP
34 x86_64 VelumLab as in test-android-preserve.py. Only the candidate is
installed. No network, CA, private storage inspection or VPN. Discard the AVD.
"""
from pathlib import Path
import runpy
import subprocess
import zipfile
import zlib


PROBE = runpy.run_path(str(Path(__file__).with_name('test-android-signed-groups.py')))
EXPANDED = runpy.run_path(str(Path(__file__).with_name('test-android-expanded-xray.py')))
SIGNED, LAB, GEO = PROBE['SIGNED'], PROBE['LAB'], PROBE['GEO']
SUB, UPGRADE = PROBE['SUB'], PROBE['UPGRADE']
require, shell, ui, tap = (SUB[key] for key in ('require', 'shell', 'ui', 'tap'))


def fixture():
    # Use the actual, non-minified lab response to exercise the larger
    # full-file budget. Ordinary text imports still have a 1 MiB limit.
    _, full, _ = EXPANDED['responses']()
    data = full[1]
    require(1024 * 1024 < len(data) <= 8 * 1024 * 1024, 'Expected a full Xray file larger than 1 MiB')
    return data


def restart(selected):
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](selected)


def run(args):
    require(args.disposable, 'Requires --disposable')
    apk, code = GEO['candidate'](args)
    UPGRADE['install'](apk, code, replace=False)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    SUB['import_file'](data=fixture(), first='North001',
                       preview='JSON Xray · новых профилей — 193 из 193',
                       submit='Добавить только серверы')
    # Local import saves standalone profiles. The 191-member Auto card
    # requires a connected subscription, as tested by the HTTPS probe.
    choose = SIGNED['choose']
    choose('North001', 'front190.invalid', 'South190', 'front190.invalid',
           'VLESS · XHTTP · TLS', check_count=True, total=193)
    restart('South190')
    choose('South190', 'front192.invalid', 'South192', 'front192.invalid',
           'VLESS · XHTTP · TLS', check_count=True, total=193)
    restart('South192')
    choose('South192', 'front193.invalid', 'North193', 'front193.invalid',
           'VLESS · TCP · REALITY', check_count=True, total=193)
    UPGRADE['guard'](installed=True)
    print(f'PASS signed versionCode={code} DocumentsUI 193 local profiles, '
          'South190 and South192 retained across restarts, North193 selected by SNI', flush=True)


def expanded_parser():
    parser = SIGNED['signed_parser'](__doc__, allow_official=True)
    return parser


if __name__ == '__main__':
    parser = expanded_parser()
    try:
        run(parser.parse_args())
    except (LAB['Failure'], GEO['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
