#!/usr/bin/env python3
"""Import 94 Xray groups via DocumentsUI on a signed x86_64 Velum release.

Run python3 -IB scripts/test-android-signed-groups.py --disposable --previous
alpha5.apk --apk candidate.apk in a fresh isolated English AOSP 34 VelumLab
as in test-android-preserve.py. The trusted alpha.5 APK is a signing reference
only. Add --preview for the private 19000 preview. No network, VPN, test CA
or private storage access. Discard the AVD afterwards.
"""
import argparse
from pathlib import Path
import runpy
import subprocess
import zipfile
import zlib


GEO = runpy.run_path(str(Path(__file__).with_name('test-android-signed-geo.py')))
GROUPS = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-groups.py')))
SIGNED = GEO['SIGNED']
SUB, LAB, UPGRADE = SIGNED['SUB'], SIGNED['LAB'], SIGNED['UPGRADE']
require, shell, ui, tap = SUB['require'], SUB['shell'], SUB['ui'], SUB['tap']
FIRST, LAST = 'Group001 · TCP', 'Group094 · XHTTP'


def run(args):
    require(args.disposable, 'Requires --disposable')
    apk, code = GEO['candidate'](args)
    UPGRADE['install'](apk, code, replace=False)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    SUB['import_file'](data=GROUPS['fixture'](), first=FIRST)
    # Android input text decodes %s as a space. Each SNI alone matches 94 rows.
    SIGNED['choose'](FIRST, 'Group094%sxhttp.invalid', LAST, 'xhttp.invalid',
                     'VLESS · XHTTP · TLS', check_count=True)
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](LAST)
    SIGNED['choose'](LAST, 'Group001%stcp.invalid', FIRST, 'tcp.invalid',
                     'VLESS · TCP · REALITY', check_count=True)
    UPGRADE['guard'](installed=True)
    print(f'PASS signed versionCode={code} imported 94 Xray groups, retained {LAST} '
          'and found 1 of 188 by group and SNI after restart', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--previous', type=Path, required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--preview', action='store_true', help='Require the private preview instead of alpha.6')
    try:
        run(parser.parse_args())
    except (LAB['Failure'], GEO['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
