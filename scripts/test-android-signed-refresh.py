#!/usr/bin/env python3
"""Check an in-place signed preview update through the UI.

Run python3 -IB scripts/test-android-signed-refresh.py --disposable --previous
preview1.apk --apk preview2.apk with a trusted preview.1 x86_64 release in a
fresh isolated English AOSP 34 VelumLab as in test-android-preserve.py.
Only synthetic local JSON is imported. No VPN, network or private storage
access. For upgrades to preview.3 and later use --preview with the target number.
Discard the AVD afterwards.
"""
import argparse
import json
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
# Public fingerprint from both published preview.7 and preview.8 x86_64 APKs.
VELUM_SIGNER = b'e28cb6cd9c340531054bf448d7b60dc70228ff995283c3494a5d600bab9d5a8d'


PAIRS = {
    None: (SIGNED['CANDIDATES'][1], SIGNED['CANDIDATES'][2]),
    **{n: (SIGNED['CANDIDATES'][n - 1], current)
       for n, current in SIGNED['CANDIDATES'].items() if n >= 3},
}


def select_last():
    SIGNED['choose'](FIRST, 'Group094%sxhttp.invalid', LAST, 'xhttp.invalid',
                     'VLESS · XHTTP · TLS', check_count=True)


MANAGEMENT = runpy.run_path(str(Path(__file__).with_name('test-android-provider-management.py')))
ROUTING = PROBE['GEO']['ROUTING']
PROFILE = 'MigrationLab'


def extra_profiles():
    # Keep the original endpoint and credentials. Only the names and SNI differ.
    rows = json.loads(SUB['fixture']())[:5]
    for index, row in enumerate(rows, 1):
        row['remarks'] = f'Extra{index}'
        stream = row['outbounds'][0]['streamSettings']
        stream[stream['security'] + 'Settings']['serverName'] = f'extra{index}.invalid'
    return json.dumps(rows).encode()


def add_favorite():
    # The quick picker has no edit menu. Use the full Servers tab.
    # The import SnackBar can intercept taps while the tab is already in
    # the accessibility tree. Check both in the same fresh home snapshot.
    print('STEP open Servers after import', flush=True)
    tap(MANAGEMENT['screen']('Серверы', 'Подключить VPN', LAST,
                             absent=('Импортировано 5 из 5. Пропущено дублей 0.',)))
    tap(SIGNED['control']())
    shell('input text extra5.invalid && input keyevent ENTER')
    tap(MANAGEMENT['screen']('Extra5', 'SNI · extra5.invalid',
                             'Профилей 1 из 193  ·  TCP-адресов 1', menu=True))
    tap(ui('В избранное', 'Параметры сервера', unique=True))
    print('STEP verify favorite on the previous release', flush=True)
    SIGNED['control']('Extra5', 'SNI · extra5.invalid', 'В избранном')


def prepare_migration():
    print('STEP add five profiles and mark a favorite', flush=True)
    tap(ui('Добавить сервер или подписку', LAST, unique=True))
    SUB['import_file'](data=extra_profiles(), first=LAST, preview='JSON Xray · новых профилей — 5 из 5')
    add_favorite()
    print('STEP save two routing rules', flush=True)
    ROUTING['restart_editor'](1, home=LAST)
    profile = {'format': 'velum-routing', 'name': PROFILE, 'routeMode': 'rules',
               'rules': [{'type': 'domain', 'value': 'blocked.invalid', 'action': 'block'},
                         {'type': 'domain', 'value': 'direct.invalid', 'action': 'direct'}]}
    ROUTING['import_profile'](json.dumps(profile).encode())
    tap(ROUTING['restart_editor'](2, home=LAST))
    ui('Выбор профиля', 'Основной', PROFILE)


def verify_migration():
    print('STEP check preserved favorite, selection, SNI and counts', flush=True)
    tap(ui('Избранное', LAST, unique=True))
    tap(SIGNED['control']('Extra5'))
    ui('Extra5', 'Подключить VPN', unique=True)
    SIGNED['choose']('Extra5', 'Group001%stcp.invalid', FIRST, 'tcp.invalid',
                     'VLESS · TCP · REALITY', check_count=False)
    SIGNED['choose'](FIRST, 'Group094%sxhttp.invalid', LAST, 'xhttp.invalid',
                     'VLESS · XHTTP · TLS', check_count=True, total=193)
    print('STEP check preserved routing rules', flush=True)
    tap(ROUTING['restart_editor'](2, home=LAST))
    ui('Выбор профиля', 'Основной', PROFILE)
    PROBE['GEO']['exercise_selection'](PROFILE, 2, home=LAST)


def run(args):
    require(args.disposable, 'Requires --disposable')
    require(not args.migration or (args.preview in PAIRS and (args.preview or 0) >= 8),
            '--migration requires --preview 8 or later')
    previous, current = args.previous.resolve(strict=True), args.apk.resolve(strict=True)
    for path in (previous, current):
        CHECK['check_apk'](path, release=True, abi='x86_64')
    (old_version, old_code), (new_version, new_code) = PAIRS[args.preview]
    old, signer = SIGNED['release'](previous, old_version)
    new, next_signer = SIGNED['release'](current, new_version)
    require((old, new) == (old_code, new_code), 'Unexpected preview version codes')
    require(signer == next_signer, 'Signing certificate mismatch')
    require(not args.official or signer == VELUM_SIGNER, 'Unexpected Velum signing certificate')

    print('STEP install previous version', flush=True)
    UPGRADE['install'](previous, old, replace=False)
    print('STEP start previous version', flush=True)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    print('STEP open import screen', flush=True)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    print('STEP import initial 188 profiles', flush=True)
    SUB['import_file'](data=PROBE['GROUPS']['fixture'](), first=FIRST)
    select_last()

    if args.migration:
        prepare_migration()
    print('STEP upgrade without clearing data', flush=True)
    UPGRADE['install'](current, new, replace=True)
    print('STEP start new version', flush=True)
    UPGRADE['launch'](LAST)
    if args.migration:
        verify_migration()
        UPGRADE['guard'](installed=True)
        print(f'PASS signed upgrade {old} -> {new} retained 193 profiles, selection, '
              'favorite, SNI search and two routing rules', flush=True)
        return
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
    parser.add_argument('--preview', action=SIGNED['PreviewAction'],
                        choices=[str(n) for n in PAIRS if n is not None],
                        help='Upgrade from the preceding preview. Omit for preview.1 to preview.2.')
    parser.add_argument('--migration', action='store_true',
                        help='For --preview 8 or later, add five manual profiles, a favorite and routing rules.')
    parser.add_argument('--official', action='store_true',
                        help='Also require the published Velum certificate on both APKs.')
    return parser


if __name__ == '__main__':
    parser = refresh_parser()
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except subprocess.TimeoutExpired as error:
        # Never echo the timed-out command, input or UI hierarchy.
        parser.exit(1, f'FAIL command timeout ({error.timeout}s) in the preceding step\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
