#!/usr/bin/env python3
"""Resume the five-game routing import offline on a signed Android release.

Run python3 -IB scripts/test-android-signed-geo-resume.py --disposable
--previous alpha5.apk --apk candidate.apk --catalog DIR --bundle FILE on a
fresh isolated English AOSP 34 VelumLab as in test-android-preserve.py.
Use trusted x86_64 releases and the public files and geoexport JSON from
test-android-signed-geo.py. Only the candidate is installed. This checks UI
state without VPN traffic or downloads. Discard the AVD afterwards.
"""
import json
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


def run(args):
    require(args.disposable, 'Requires --disposable')
    LAB['isolation']()
    data = SIGNED['verified_profile'](MISSING['PROFILE'])
    profile = json.loads(data)
    rules = profile['rules']
    require(sorted(f"{r['type']}:{r['value']}" for r in rules) == sorted(MISSING['REQUIRED']),
            'Expected the reviewed five-game routing profile')
    bundle = SIGNED['verified_bundle'](args.bundle, args.catalog)
    apk, code = SIGNED['candidate'](args)
    UPGRADE['install'](apk, code, replace=False)

    ROUTING['restart_editor'](1)
    # Check all six missing titles and remove the route file before opening Geo.
    MISSING['open_profile'](data)
    ui(MISSING['SELECT'], MISSING['HEADER'], BUNDLE['IMPORT'], unique=True)
    UPGRADE['guard'](installed=True)
    BUNDLE['import_bundle'](bundle, cancel_first=False)
    tap(ui('Продолжить импорт профиля', BUNDLE['IMPORT'], unique=True))
    tap(ui('Сохранить', 'Имя нового профиля', 'Отмена', unique=True, timeout=60))
    CATALOG['control']('Основной', 'Выбор профиля · 2')

    # Verify the default before and after restart, then explicitly switch and restore it.
    tap(ROUTING['restart_editor'](2))
    ui('Выбор профиля', 'Основной', profile['name'])
    SIGNED['exercise_selection'](profile['name'], len(rules))
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    CATALOG['open_catalog']()
    CATALOG['exercise_all']()
    UPGRADE['guard'](installed=True)
    print(f'PASS signed versionCode={code} five-game import resumed and saved inactive, '
          f'selection persisted, default restored and {CATALOG["TOTAL"]} Geo datasets installed', flush=True)


if __name__ == '__main__':
    parser = SIGNED['SIGNED']['signed_parser'](__doc__)
    parser.add_argument('--catalog', type=Path, required=True)
    parser.add_argument('--bundle', type=Path, required=True)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, catalog and APK inputs.\n')
