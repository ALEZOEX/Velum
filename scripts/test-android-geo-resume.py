#!/usr/bin/env python3
"""Resume the five-game routing import offline after installing Geo via DocumentsUI.

Run python3 -IB scripts/test-android-geo-resume.py --disposable --apk debug.apk
--catalog DIR on fresh English AOSP 34 VelumLab under test-android-preserve.py
isolation. Supply all local files as in test-android-catalog-ui.py --all-catalog.
Use a trusted x86_64 debug build. No VPN, test CA, downloads or data reset.
Discard the AVD afterwards with the imported profile selected.
"""
import argparse
import json
from pathlib import Path
import runpy
import subprocess
import zipfile


MISSING = runpy.run_path(str(Path(__file__).with_name('test-android-geo-missing.py')))
ROUTING = MISSING['ROUTING']
GEO = ROUTING['GEO']
LAB, UPGRADE, CATALOG = GEO['LAB'], GEO['UPGRADE'], GEO['CATALOG']
require, shell = LAB['require'], LAB['shell']
ui, tap = LAB['wait_ui'], LAB['tap']
RESUME = 'Продолжить импорт профиля'


def check_active(expected):
    state = json.loads(shell('run-as app.velum cat no_backup/profiles.json'))
    settings = state['settings']
    require(state['profiles'] == [] and state['subscriptions'] == [] and
            settings['routeFeeds'] == {}, 'Unexpected servers or feeds')
    require(settings['routeProfile'] == expected['name'] and
            settings['routeMode'] == expected['routeMode'] and
            settings['rules'] == expected['rules'] and
            settings['routeProfiles'] == [dict(name='Основной', routeMode='global', rules=[])],
            'Unexpected active routing profile, rule order or saved default')


def activate(expected):
    name = expected['name']
    card = ROUTING['restart_editor'](2)
    ROUTING['check_profile'](expected)
    tap(card)
    tap(ui(name, 'Выбор профиля', 'Основной', unique=True))
    CATALOG['control']('Правил в работе — 6. Напрямую — 1. Проверьте правила до подключения.')
    tap(ui('Выбрать профиль', 'Разрешить прямой выход?', 'Отмена', unique=True))
    CATALOG['control'](name, 'Выбор профиля · 2')
    check_active(expected)

    # restart_editor requires the default profile to be active.
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Настройки', 'Добавить сервер', unique=True, timeout=90))
    tap(ui('Профили маршрутизации', 'Приложения VPN', unique=True))
    CATALOG['control'](name, 'Выбор профиля · 2')
    check_active(expected)


def run(args):
    require(args.disposable, 'Requires --disposable')
    LAB['isolation']()
    data = MISSING['SIGNED']['verified_profile'](MISSING['PROFILE'])
    expected = json.loads(data)
    expected.pop('format')
    require(sorted(f"{r['type']}:{r['value']}" for r in expected['rules']) ==
            sorted(MISSING['REQUIRED']), 'Expected the reviewed five-game routing profile')
    files = CATALOG['fixtures'](args.catalog, all_catalog=True)
    bundle = GEO['bundle'](files)
    apk = args.apk.resolve(strict=True)
    UPGRADE['install'](apk, UPGRADE['version'](apk), replace=False)

    ROUTING['restart_editor'](1)
    GEO['check_store']({})
    # open_profile removes the original file before entering the catalog.
    MISSING['open_profile'](data)
    ui(MISSING['SELECT'], MISSING['HEADER'], GEO['IMPORT'], unique=True)
    UPGRADE['guard'](installed=True)
    GEO['import_bundle'](bundle, cancel_first=False)
    GEO['check_store'](files)
    tap(ui(RESUME, GEO['IMPORT'], unique=True))
    tap(ui('Сохранить', 'Имя нового профиля', 'Отмена', unique=True, timeout=60))
    CATALOG['control']('Основной', 'Выбор профиля · 2')
    ROUTING['check_profile'](expected)
    activate(expected)
    GEO['check_store'](files)
    UPGRADE['guard'](installed=True)
    print('PASS five-game import resumed, saved inactive, then selected. '
          f'All six rules and {len(files)} Geo files survived restart.', flush=True)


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
