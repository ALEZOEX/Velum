#!/usr/bin/env python3
"""Check the signed five-game profile's missing Geo selection offline.

Run python3 -IB scripts/test-android-geo-missing.py --disposable --previous
alpha5.apk --apk candidate.apk on a fresh isolated English AOSP 34 VelumLab
as in test-android-preserve.py. Use trusted x86_64 releases. Only the candidate
is installed. No catalog fixtures, downloads, VPN or profile activation.
Discard the AVD afterwards.
"""
import json
from pathlib import Path
import runpy
import secrets
import subprocess
import zipfile
import zlib


SIGNED = runpy.run_path(str(Path(__file__).with_name('test-android-signed-geo.py')))
LAB, UPGRADE, CATALOG = SIGNED['LAB'], SIGNED['UPGRADE'], SIGNED['CATALOG']
ROUTING = SIGNED['ROUTING']
TOTAL = CATALOG['TOTAL']
require, shell = LAB['require'], LAB['shell']
ui, tap = LAB['wait_ui'], LAB['tap']
PROFILE = ROUTING['EXAMPLE'].with_name('five-games-proxy-ru-direct.json')
REQUIRED = {
    'geoip:ru': 'GeoIP · ru',
    **{f'geosite:{name}': f'GeoSite · {name}'
       for name in ('epicgames', 'steam', 'riot', 'xbox', 'playstation')},
}
NOTICE = 'Профиль не импортирован. Активный профиль не изменён.'
HEADER = 'Наборы GeoIP и GeoSite'
SELECT = 'Выбрать для импорта (6)'
COUNT = 'Скачать выбранные (6)'
ALL = f'Все наборы · найдено {TOTAL} из {TOTAL}'
CANCEL = 'Отменить выбор'


def open_profile(data):
    UPGRADE['guard'](installed=True)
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
        message = ui(NOTICE, 'Нужны геобазы', 'Открыть геобазы', 'Отмена',
                     unique=True, timeout=60)
        lines = CATALOG['SUBSCRIPTION']['label_lines'](message)
        require(lines[1:2] == [''] and sorted(lines[2:8]) == sorted(REQUIRED.values())
                and lines[8:9] == [''], 'Unexpected missing Geo datasets')
    finally:
        UPGRADE['guard'](installed=True)
        shell(f'rm -f {path} && test ! -e {path}')
    tap(ui('Открыть геобазы', 'Нужны геобазы', NOTICE, unique=True))


def check_selection():
    tap(ui(SELECT, HEADER, unique=True))
    ui(ALL, COUNT, CANCEL)
    # The list is virtualized. Verify each distinct checked row and the global
    # total in the same snapshot without ever tapping the download action.
    for query, title in REQUIRED.items():
        LAB['isolation']()
        tap(CATALOG['control']())
        shell(f'input text {query} && input keyevent ENTER')
        row = ui(title, f'Все наборы · найдено 1 из {TOTAL}', COUNT, CANCEL, unique=True)
        require(row.get('checkable') == 'true' and row.get('checked') == 'true',
                'Missing checked dataset ' + query)
        tap(ui('Очистить поиск', COUNT, CANCEL, unique=True))
        ui(ALL, COUNT, CANCEL)
    tap(ui(CANCEL, ALL, COUNT, unique=True))
    ui(HEADER, SELECT)
    CATALOG['select_status']('Не скачаны')
    ui(f'Не скачаны · найдено {TOTAL} из {TOTAL}', SELECT)


def run(args):
    require(args.disposable, 'Requires --disposable')
    LAB['isolation']()
    data = SIGNED['verified_profile'](PROFILE)
    rules = json.loads(data)['rules']
    require(sorted(f"{r['type']}:{r['value']}" for r in rules) == sorted(REQUIRED),
            'Expected the reviewed five-game routing profile')
    apk, code = SIGNED['candidate'](args)
    UPGRADE['install'](apk, code, replace=False)
    ROUTING['restart_editor'](1)
    open_profile(data)
    check_selection()
    ROUTING['restart_editor'](1)
    UPGRADE['guard'](installed=True)
    print(f'PASS signed versionCode={code} exactly six missing Geo datasets selected, '
          f'{TOTAL} still missing, default profile unchanged after restart', flush=True)


if __name__ == '__main__':
    parser = SIGNED['SIGNED']['signed_parser'](__doc__)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
