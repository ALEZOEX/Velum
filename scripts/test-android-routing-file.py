#!/usr/bin/env python3
"""Import the documented Steam/Epic/RU routing profile without activating it.

Run python3 -IB scripts/test-android-routing-file.py --disposable --apk debug.apk
--catalog DIR on fresh English AOSP 34 under test-android-preserve.py isolation.
Supply the local fixtures accepted by test-android-geo-bundle.py. Discard
the AVD afterwards. No VPN, network fetch, private store writes or data reset.
"""
import argparse
import hashlib
import json
from pathlib import Path
import runpy
import secrets
import subprocess
import zipfile


HERE = Path(__file__).resolve().parent
GEO = runpy.run_path(str(HERE / 'test-android-geo-bundle.py'))
CATALOG, LAB, UPGRADE = GEO['CATALOG'], GEO['LAB'], GEO['UPGRADE']
require, shell = LAB['require'], LAB['shell']
ui, tap = LAB['wait_ui'], LAB['tap']
EXAMPLE = HERE.parent / 'docs/examples/routing/games-proxy-ru-direct.json'
EXAMPLE_SHA = 'b44ec0931f497998a396fd72f644cc3970be897274897e3c8bc44b9dba2b3afe'


def restart_editor(count, *, home='Добавить сервер'):
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Настройки', home, unique=True, timeout=90))
    tap(ui('Профили маршрутизации', 'Приложения VPN', unique=True))
    ui('Действия с профилем', 'Готовые режимы', unique=True)
    return CATALOG['control']('Основной', f'Выбор профиля · {count}')


def import_profile(data):
    name = f'vl-{secrets.token_hex(6)}.json'
    path = '/sdcard/Download/' + name
    shell(f'umask 077; set -C; : > {path}')
    try:
        shell(f'cat >> {path}', data=data)
        shell('am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE '
              f'-d file://{path} >/dev/null')
        tap(ui('Действия с профилем', unique=True))
        tap(ui('Импорт из файла', unique=True))
        CATALOG['SUBSCRIPTION']['pick_file'](name)
        tap(ui('Сохранить', 'Имя нового профиля', 'Отмена', unique=True, timeout=60))
        CATALOG['control']('Основной', 'Выбор профиля · 2')
    finally:
        UPGRADE['guard'](installed=True)
        shell(f'rm -f {path} && test ! -e {path}')


def check_profile(expected):
    state = json.loads(shell('run-as app.velum cat no_backup/profiles.json'))
    settings = state['settings']
    require(state['profiles'] == [] and state['subscriptions'] == [] and
            settings['routeProfile'] == 'Основной' and settings['routeMode'] == 'global'
            and settings['rules'] == [] and settings['routeFeeds'] == {},
            'Default routing profile changed or unexpected servers or feeds')
    require(settings['routeProfiles'] == [expected],
            'Unexpected inactive routing profile or rule order')


def run(args):
    require(args.disposable, 'Requires --disposable')
    # Only the reviewed public example may be staged in shared Downloads.
    require(EXAMPLE.is_file() and not EXAMPLE.is_symlink() and EXAMPLE.stat().st_size <= 1024,
            'Expected the local routing example')
    data = EXAMPLE.read_bytes()
    require(hashlib.sha256(data).hexdigest() == EXAMPLE_SHA, 'Unexpected routing example')
    expected = json.loads(data)
    expected.pop('format')
    files = CATALOG['fixtures'](args.catalog, all_catalog=True)
    bundle = GEO['bundle'](files)
    apk = args.apk.resolve(strict=True)
    UPGRADE['install'](apk, UPGRADE['version'](apk), replace=False)
    CATALOG['open_catalog']()
    GEO['check_store']({})
    GEO['import_bundle'](bundle, cancel_first=False)
    GEO['check_store'](files)

    restart_editor(1)
    import_profile(data)
    check_profile(expected)
    tap(restart_editor(2))
    ui('Выбор профиля', 'Основной', expected['name'])
    check_profile(expected)
    UPGRADE['guard'](installed=True)
    print('PASS Steam proxy, Epic proxy, RU direct persisted in order. Default still active.', flush=True)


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
