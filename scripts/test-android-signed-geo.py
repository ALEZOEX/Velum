#!/usr/bin/env python3
"""Check offline Geo JSON import and restart through the signed Android UI.

Run python3 -IB scripts/test-android-signed-geo.py --disposable --previous
alpha5.apk --apk candidate.apk --catalog DIR in a fresh isolated English AOSP
34 VelumLab as in test-android-preserve.py. Supply the two public SHA256.json
fixtures from test-android-geo-import.py. Only the candidate is installed.
Use a trusted x86_64 alpha.5 release as the signing reference. Pass --preview
only for the private 19000 preview. No VPN or downloads. Discard the AVD.
"""
import argparse
from pathlib import Path
import runpy
import subprocess
import zipfile
import zlib


SIGNED = runpy.run_path(str(Path(__file__).with_name('test-android-signed-subscription.py')))
GEO = runpy.run_path(str(Path(__file__).with_name('test-android-geo-import.py')))
CHECK = runpy.run_path(str(Path(__file__).with_name('check-android-apk.py')))
LAB, UPGRADE, CATALOG = GEO['LAB'], GEO['UPGRADE'], GEO['CATALOG']
require, shell = LAB['require'], LAB['shell']
ui, tap = LAB['wait_ui'], LAB['tap']
DATASETS = (
    ('geoip:ru', 'geoip:ru', 'GeoIP · ru'),
    ('geosite:epicgames', 'epicgames', 'GeoSite · epicgames'),
)


def candidate(args):
    previous, current = args.previous.resolve(strict=True), args.apk.resolve(strict=True)
    for path in (previous, current):
        CHECK['check_apk'](path, release=True, abi='x86_64')
    old, signer = SIGNED['release'](previous, '0.1.0-alpha.5')
    version = '0.1.0-alpha.6-preview.1' if args.preview else '0.1.0-alpha.6'
    code, current_signer = SIGNED['release'](current, version)
    require(old == 14000 and code == (19000 if args.preview else 24000),
            'Unexpected x86_64 version codes')
    require(signer == current_signer, 'Signing certificate mismatch')
    return current, code


def check_installed():
    # On a compact display the second card can be off-screen. Verify each
    # status together with its unique filtered title in one UI snapshot.
    CATALOG['select_status']('Установлены')
    pair = 'Установлены · найдено 2 из 45'
    ui(pair)
    for _, query, title in DATASETS:
        tap(CATALOG['control']())
        shell(f'input text {query} && input keyevent ENTER')
        ui('Установлен и проверен', 'Установлены · найдено 1 из 45', title, unique=True)
        tap(ui('Очистить поиск', unique=True))
        ui(pair)


def run(args):
    require(args.disposable, 'Requires --disposable')
    active = CATALOG['catalog_pins']()
    pins = GEO['PINS']
    require(all(active.get(key) == pins[key] for key, _, _ in DATASETS), 'Stale Geo fixtures')
    files = CATALOG['fixtures'](args.catalog)
    apk, code = candidate(args)
    UPGRADE['install'](apk, code, replace=False)
    CATALOG['open_catalog']()
    # The cancellation branch checks private storage and is debug-only.
    for key, query, title in DATASETS:
        GEO['import_file'](query, title, files[pins[key]], cancel_first=False)

    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    CATALOG['open_catalog']()
    check_installed()
    UPGRADE['guard'](installed=True)
    print(f'PASS signed versionCode={code} verified GeoIP ru and GeoSite epicgames after restart', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--previous', type=Path, required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--catalog', type=Path, required=True)
    parser.add_argument('--preview', action='store_true', help='Require the private preview instead of alpha.6')
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, catalog and APK inputs.\n')
