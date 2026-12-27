#!/usr/bin/env python3
"""Exercise the built-in five-game preset offline on a signed Android release.

Run python3 -IB scripts/test-android-signed-geo-preset.py --disposable
--previous alpha5.apk --apk candidate.apk --preview 4 --catalog DIR --bundle FILE
on a fresh isolated English AOSP 34 VelumLab as in test-android-preserve.py.
Use trusted x86_64 releases and the public files and geoexport JSON from
test-android-signed-geo.py. Only the candidate is installed. No routing file,
VPN traffic or downloads. Add --selected-import on preview.4 to open the
file picker with all six missing datasets selected. Discard the AVD afterwards.
"""
from pathlib import Path
import runpy
import subprocess
import zipfile
import zlib


MISSING = runpy.run_path(str(Path(__file__).with_name('test-android-geo-missing.py')))
SIGNED = MISSING['SIGNED']
BUNDLE, ROUTING = SIGNED['BUNDLE'], SIGNED['ROUTING']
LAB, UPGRADE, CATALOG = SIGNED['LAB'], SIGNED['UPGRADE'], SIGNED['CATALOG']
require, shell = LAB['require'], LAB['shell']
ui, tap = LAB['wait_ui'], LAB['tap']
PRESET = 'Пять игровых сервисов через VPN'
PROFILE_NAME = 'Домены пяти игровых сервисов через VPN. GeoIP RU напрямую'
OTHER_PRESETS = {
    'Весь трафик через VPN', 'Выбранные напрямую', 'Только выбранные через VPN',
    'Правила из списка', 'GeoIP RU напрямую', 'Steam и Epic через VPN',
}


def choose_preset():
    tap(ui('Готовые режимы', 'Действия с профилем', unique=True))
    # Start gestures inside the bottom sheet even when it occupies only
    # part of the display. Flutter may omit off-screen rows from the tree.
    swipes = 0
    for nodes in CATALOG['SUBSCRIPTION']['app_screens']():
        matches = [node for node in nodes if LAB['label'](node) == PRESET]
        if matches:
            require(len(matches) == 1, 'Ambiguous five-game preset')
            tap(matches[0])
            return
        rows = [node for node in nodes if LAB['label'](node) in OTHER_PRESETS]
        if rows:
            require(swipes < 6, 'Five-game preset not found after scrolling')
            x, y = max(map(LAB['control_center'], rows), key=lambda point: point[1])
            shell(f'input swipe {x} {y} {x} {y // 2} 400')
            swipes += 1
    raise LAB['Failure']('Timed out waiting for the five-game preset')


def open_geo():
    notice = MISSING['NOTICE']
    message = ui(notice, 'Нужны геобазы', 'Открыть геобазы', 'Отмена',
                 unique=True, timeout=60)
    lines = CATALOG['SUBSCRIPTION']['label_lines'](message)
    require(lines[1:2] == [''] and sorted(lines[2:8]) == sorted(MISSING['REQUIRED'].values())
            and lines[8:9] == [''], 'Unexpected missing Geo datasets')
    tap(ui('Открыть геобазы', 'Нужны геобазы', notice, unique=True))
    return ui(MISSING['SELECT'], MISSING['HEADER'], BUNDLE['IMPORT'], unique=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    LAB['isolation']()
    bundle = SIGNED['verified_bundle'](args.bundle, args.catalog)
    apk, code = SIGNED['candidate'](args)
    UPGRADE['install'](apk, code, replace=False)

    ROUTING['restart_editor'](1)
    choose_preset()
    select = open_geo()
    if args.selected_import:
        tap(select)
        # Require the file action and the active six-row selection together.
        ui(BUNDLE['IMPORT'], MISSING['COUNT'], MISSING['CANCEL'], unique=True)
    UPGRADE['guard'](installed=True)
    BUNDLE['import_bundle'](bundle, cancel_first=False)
    tap(ui('Продолжить импорт профиля', BUNDLE['IMPORT'], unique=True))
    tap(ui('Сохранить', 'Имя нового профиля', 'Отмена', unique=True, timeout=60))
    CATALOG['control']('Основной', 'Выбор профиля · 2')

    tap(ROUTING['restart_editor'](2))
    ui('Выбор профиля', 'Основной', PROFILE_NAME)
    SIGNED['exercise_selection'](PROFILE_NAME, 6)
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    CATALOG['open_catalog']()
    CATALOG['exercise_all']()
    UPGRADE['guard'](installed=True)
    mode = ' (file import with six selected)' if args.selected_import else ''
    print(f'PASS signed versionCode={code}{mode} built-in five-game preset saved inactive, '
          f'selection persisted, default restored and {CATALOG["TOTAL"]} Geo datasets installed', flush=True)


if __name__ == '__main__':
    parser = SIGNED['SIGNED']['signed_parser'](__doc__)
    parser.add_argument('--catalog', type=Path, required=True)
    parser.add_argument('--bundle', type=Path, required=True)
    parser.add_argument('--selected-import', action='store_true',
                        help='Select the six missing datasets before importing the full file.')
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, catalog and APK inputs.\n')
