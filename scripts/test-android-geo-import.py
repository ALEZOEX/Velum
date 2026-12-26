#!/usr/bin/env python3
"""Exercise offline Geo imports in a fresh disposable English AOSP 34 VelumLab.

Run python3 -IB scripts/test-android-geo-import.py --disposable --apk debug.apk
--catalog DIR under the isolation rules of test-android-preserve.py. Supply the
same two SHA256.json fixtures as test-android-catalog-ui.py. Discard the AVD
afterwards. Only publish verified public fixtures to Downloads. Never seed the
app's private store, fetch data, modify VPN settings or clear existing data.
"""
import argparse
from pathlib import Path
import runpy
import secrets
import subprocess
import zipfile


CATALOG = runpy.run_path(str(Path(__file__).with_name('test-android-catalog-ui.py')))
LAB, UPGRADE = CATALOG['LAB'], CATALOG['UPGRADE']
require, shell = LAB['require'], LAB['shell']
ui, tap = LAB['wait_ui'], LAB['tap']
PINS = CATALOG['PINS']
SINGLE = 'Все наборы · найдено 1 из 45'


def check_store(expected):
    names = shell("run-as app.velum sh -c 'if [ -e no_backup/geo ]; then ls -1A no_backup/geo; fi'")
    require(sorted(names.splitlines()) == sorted((digest + '.json').encode() for digest in expected),
            'Unexpected installed Geo files')
    for digest, data in expected.items():
        require(shell(f'run-as app.velum cat no_backup/geo/{digest}.json') == data,
                'Installed Geo bytes differ from the selected file')


def open_picker(title):
    tap(ui('Из файла', SINGLE, title, 'Скачать', unique=True))
    tap(ui('Выбрать JSON', unique=True))


def import_file(query, title, data, *, cancel_first=False):
    tap(CATALOG['control']())
    shell(f'input text {query} && input keyevent ENTER')
    # Reveal both actions on compact displays.
    x, y = LAB['control_center'](ui(title, SINGLE, unique=True))
    shell(f'input swipe {x} {y} {x} {y // 2} 400')
    if cancel_first:
        open_picker(title)
        ui('Downloads', alternative_targets=('Recent',), system=True, package='com.android.documentsui')
        shell('input keyevent BACK')
        ui('Из файла', SINGLE, title, 'Скачать')
        check_store({})
        print('PASS cancelled Android picker left Geo storage empty', flush=True)

    name = f'vl-{secrets.token_hex(6)}.json'
    path = '/sdcard/Download/' + name
    shell(f'umask 077; set -C; : > {path}')
    try:
        shell(f'cat >> {path}', data=data)
        shell('am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE '
              f'-d file://{path} >/dev/null')
        open_picker(title)
        CATALOG['SUBSCRIPTION']['pick_file'](name)
        ui('Установлен и проверен', SINGLE, title, timeout=60)
    finally:
        UPGRADE['guard'](installed=True)
        shell(f'rm -f {path} && test ! -e {path}')
    tap(ui('Очистить поиск', SINGLE, title, unique=True))
    print('PASS offline file import ' + title, flush=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    active = CATALOG['catalog_pins']()
    require(all(active.get(key) == digest for key, digest in PINS.items()), 'Stale Geo fixtures')
    files = CATALOG['fixtures'](args.catalog)
    apk = args.apk.resolve(strict=True)
    UPGRADE['install'](apk, UPGRADE['version'](apk), replace=False)
    CATALOG['open_catalog']()
    check_store({})
    ru = PINS['geoip:ru']
    import_file('geoip:ru', 'GeoIP · ru', files[ru], cancel_first=True)
    check_store({ru: files[ru]})
    import_file('epicgames', 'GeoSite · epicgames', files[PINS['geosite:epicgames']])
    check_store(files)

    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    CATALOG['open_catalog']()
    CATALOG['exercise']()
    check_store(files)
    UPGRADE['guard'](installed=True)
    print('PASS both verified Geo files survived restart byte for byte', flush=True)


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
