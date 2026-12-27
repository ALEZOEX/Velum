#!/usr/bin/env python3
"""Import all Geo datasets from one JSON file on disposable VelumLab.

Run python3 -IB scripts/test-android-geo-bundle.py --disposable --apk debug.apk
--catalog DIR on fresh English AOSP 34 under the isolation rules of
test-android-preserve.py. Supply the active public SHA256.json files in DIR.
Discard the AVD afterwards. Never seed private storage or fetch any data.
"""
import argparse
import json
from pathlib import Path
import runpy
import secrets
import subprocess
import zipfile


GEO = runpy.run_path(str(Path(__file__).with_name('test-android-geo-import.py')))
CATALOG, LAB, UPGRADE = GEO['CATALOG'], GEO['LAB'], GEO['UPGRADE']
require, shell, check_store = GEO['require'], GEO['shell'], GEO['check_store']
ui, tap = GEO['ui'], GEO['tap']
IMPORT = 'Импорт геобаз из файла'
PROMPT = 'Установить наборы из файла?'


def bundle(files):
    total = CATALOG['TOTAL']
    require(len(files) == total, f'Expected {total} Geo files')
    items = ['velum-geo-v1', *(raw.decode('utf-8') for raw in files.values())]
    data = json.dumps(items, ensure_ascii=False, separators=(',', ':')).encode('utf-8')
    require(len(data) <= 2**21, 'Geo bundle exceeds 2 MiB')
    return data


def select_bundle(name):
    tap(ui(IMPORT, unique=True))
    CATALOG['SUBSCRIPTION']['pick_file'](name)


def import_bundle(data, *, cancel_first=True):
    total = CATALOG['TOTAL']
    install = f'Установить ({total})'
    name = f'vl-{secrets.token_hex(6)}.json'
    path = '/sdcard/Download/' + name
    shell(f'umask 077; set -C; : > {path}')
    try:
        shell(f'cat >> {path}', data=data)
        shell('am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE '
              f'-d file://{path} >/dev/null')
        if cancel_first:
            select_bundle(name)
            tap(ui('Отмена', PROMPT, install, unique=True, timeout=60))
            ui(IMPORT, 'Фильтр по состоянию')
            check_store({})
            print('PASS cancelled Geo bundle left storage empty', flush=True)

        select_bundle(name)
        tap(ui(install, PROMPT, 'Отмена', unique=True, timeout=60))
        ui(f'Установлено из файла — {total} из {total}.', timeout=180)
    finally:
        UPGRADE['guard'](installed=True)
        shell(f'rm -f {path} && test ! -e {path}')


def run(args):
    require(args.disposable, 'Requires --disposable')
    files = CATALOG['fixtures'](args.catalog, all_catalog=True)
    data = bundle(files)
    apk = args.apk.resolve(strict=True)
    UPGRADE['install'](apk, UPGRADE['version'](apk), replace=False)
    CATALOG['open_catalog']()
    check_store({})
    import_bundle(data)
    check_store(files)

    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    CATALOG['open_catalog']()
    CATALOG['exercise_all']()
    check_store(files)
    UPGRADE['guard'](installed=True)
    print(f'PASS all {len(files)} Geo files survived restart byte for byte', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--catalog', type=Path, required=True)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, catalog and APK inputs.\n')
