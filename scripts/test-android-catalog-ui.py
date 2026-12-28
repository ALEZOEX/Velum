#!/usr/bin/env python3
"""Check the offline Android geo catalog in a fresh disposable VelumLab.

Run python3 -IB scripts/test-android-catalog-ui.py --disposable --apk debug.apk
--catalog DIR in the isolated API 34 lab described in test-android-preserve.py.
DIR contains SHA256.json files for the two default fixtures. With --all-catalog,
supply all files as SHA256.json or a snapshot's geo/{geoip,geosite}/NAME.json
tree (DIR points to geo). Discard the AVD afterwards.
Use --corrupt on a separate fresh AVD to check integrity errors.
Use --select with the two default fixtures to cancel a manual batch.
No profiles, VPN, downloads or app data resets are needed.
"""
import argparse
import hashlib
from pathlib import Path
import re
import runpy
import subprocess
import zipfile


SUBSCRIPTION = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-ui.py')))
UPGRADE = SUBSCRIPTION['UPGRADE']
LAB = UPGRADE['LAB']
require, shell = LAB['require'], LAB['shell']
ui, tap = LAB['wait_ui'], LAB['tap']
# Reuse the unique EditText selector. Android may omit the field's hint.
control = SUBSCRIPTION['control']
TOTAL = 47
PINS = {
    'geoip:ru': '96acc395e0631067ffc3e4a98b64698f3fc32388afb18066bcbb21eec51f1536',
    'geosite:epicgames': 'ad5cd738e35870e0badd74c19d663c8038bf5fe8e5d9bef0cc93558c273fb5e6',
}
MISSING = TOTAL - len(PINS)


def catalog_pins():
    # Ignore historical revisions. Reject layout changes or partial matches.
    source = Path(__file__).resolve().parents[1] / 'daemon/geodata/catalog.go'
    blocks = re.findall(r'^var catalog = \[\.\.\.\]source\{\n(.*?)^\}$',
                        source.read_text(encoding='utf-8'), re.M | re.S)
    require(len(blocks) == 1, 'Expected one active geo catalog')
    pins = {}
    for line in blocks[0].splitlines():
        row = re.fullmatch(r'\s*\{Entry\{"((?:geoip|geosite):[a-z][a-z0-9-]*)", Version, '
                           r'"([0-9a-f]{64})", [0-9]+, [0-9]+\}, [^{}]+\},', line)
        require(row is not None, 'Unrecognized geo catalog row')
        name, digest = row.groups()
        require(name not in pins and digest not in pins.values(), 'Duplicate geo catalog ID or SHA-256')
        pins[name] = digest
    require(len(pins) == TOTAL, f'Expected {TOTAL} active geo catalog entries')
    return pins


def fixtures(directory, all_catalog=False):
    pins = catalog_pins() if all_catalog else PINS
    snapshot = all_catalog and (directory / 'geoip').is_dir()
    files = {}
    for name, digest in pins.items():
        if snapshot:
            family, key = name.split(':')
            require(not (directory / family).is_symlink(), 'Expected a local catalog directory')
            path = directory / family / (key + '.json')
        else:
            path = directory / (digest + '.json')
        require(not path.is_symlink() and path.is_file() and path.stat().st_size <= 2**21,
                'Expected a local catalog file for ' + name)
        data = path.read_bytes()
        require(hashlib.sha256(data).hexdigest() == digest, 'Wrong SHA-256 for ' + name)
        files[digest] = data
    return files


def open_catalog(*, pending_subscription_home=None):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Настройки', pending_subscription_home or 'Добавить сервер', unique=True, timeout=90))

    def reveal_profiles(nodes):
        # The pending card can push the next tile below the fold. It also
        # appears on Home, so wait for the Settings section before scrolling.
        labels = [LAB['label'](node) for node in nodes]
        if (not {'Правила подписки', 'VPN'} <= set(labels)
                or not {'Подключение', 'Маршрутизация VPN'}.intersection(labels)):
            return False
        require(labels.count('VPN') == 1, 'Ambiguous settings navigation')
        x, y = LAB['control_center'](nodes[labels.index('VPN')])
        shell(f'input swipe {x} {3*y//4} {x} {y//3} 500')
        return True

    neighbor = 'Правила подписки' if pending_subscription_home else 'Приложения VPN'
    tap(ui('Профили маршрутизации', neighbor, unique=True,
           on_missing=reveal_profiles if pending_subscription_home else None))
    # On a compact display the profile editor extends below the fold.
    x, y = LAB['control_center'](ui('Готовые режимы', unique=True))
    shell(f'input swipe {x} {y} {x} {y // 2} 400')
    tap(ui('Геобазы', unique=True))
    ui('Наборы GeoIP и GeoSite', 'Фильтр по состоянию')


def select_status(status):
    tap(ui('Фильтр по состоянию', unique=True))
    tap(ui(status, 'Все наборы', 'С ошибками', unique=True))


def exercise():
    tap(control())
    shell('input text epicgames && input keyevent ENTER')
    ui(f'Все наборы · найдено 1 из {TOTAL}', 'GeoSite · epicgames', 'Установлен и проверен')
    select_status('Установлены')
    ui(f'Установлены · найдено 1 из {TOTAL}', 'GeoSite · epicgames')
    tap(ui('Очистить поиск', unique=True))
    ui(f'Установлены · найдено 2 из {TOTAL}', 'GeoIP · ru', 'Установлен и проверен')
    print('PASS 2 installed datasets: GeoIP ru and GeoSite epicgames', flush=True)

    select_status('Не скачаны')
    ui(f'Не скачаны · найдено {MISSING} из {TOTAL}')
    tap(control())
    shell('input text steam && input keyevent ENTER')
    download = ui('Скачать', f'Не скачаны · найдено 1 из {TOTAL}', 'GeoSite · steam', unique=True)
    require(download.get('enabled') == 'true', 'Expected an enabled download action')
    select_status('Установлены')
    ui(f'Установлены · найдено 0 из {TOTAL}')
    print(f'PASS {MISSING} missing datasets: Steam available to download and excluded by installed filter', flush=True)


def exercise_all():
    select_status('Установлены')
    ui(f'Установлены · найдено {TOTAL} из {TOTAL}')
    # A bare "ru" also matches geosite:category-ru.
    for query, title in [('geoip:ru', 'GeoIP · ru'), ('epicgames', 'GeoSite · epicgames'),
                         ('steam', 'GeoSite · steam'), ('category-ads', 'GeoSite · category-ads'),
                         ('win-spy', 'GeoSite · win-spy')]:
        tap(control())
        shell(f'input text {query} && input keyevent ENTER')
        ui(f'Установлены · найдено 1 из {TOTAL}', title, 'Установлен и проверен')
        tap(ui('Очистить поиск', unique=True))
        ui(f'Установлены · найдено {TOTAL} из {TOTAL}')
    select_status('С ошибками')
    ui(f'С ошибками · найдено 0 из {TOTAL}')
    print(f'PASS {TOTAL} installed, no errors: including category-ads and win-spy', flush=True)


def exercise_select():
    start = 'Выбрать наборы'
    exit_selection = 'Отменить выбор'
    header = 'Наборы GeoIP и GeoSite'
    all_entries = f'Все наборы · найдено {MISSING} из {MISSING}'
    single = f'Все наборы · найдено 1 из {MISSING}'
    empty = 'Скачать выбранные (0)'
    pair = 'Скачать выбранные (2)'

    tap(ui(start, header, unique=True))
    ui(empty, all_entries, exit_selection)
    for query, title, count in [('geoip:by', 'GeoIP · by', 1), ('steam', 'GeoSite · steam', 2)]:
        tap(control())
        shell(f'input text {query} && input keyevent ENTER')
        tap(ui(title, single, exit_selection, unique=True))
        tap(ui('Очистить поиск', f'Скачать выбранные ({count})', unique=True))
        ui(all_entries)
    tap(ui(pair, all_entries, unique=True))

    # Flutter exposes the entire message as one multiline accessibility node.
    title = 'Скачать выбранные наборы?'
    message = ui('Правила, режим и подключение не изменятся.', title, 'Отмена',
                 'Скачать наборы', unique=True)
    lines = (message.get('content-desc') or message.get('text') or '').splitlines()
    require(lines[1:6] == ['', 'GeoIP · by · Скачать · 21642 байт',
                            'GeoSite · steam · Скачать · 2081 байт',
                            'Всего — 23723 байт.', ''], 'Unexpected batch contents or total')
    tap(ui('Отмена', title, unique=True))
    tap(ui(exit_selection, pair, all_entries, unique=True))
    tap(ui(start, header, unique=True))
    button = ui(empty, all_entries, exit_selection, unique=True)
    require(button.get('enabled') == 'false', 'Expected a disabled empty selection')
    tap(ui(exit_selection, empty, unique=True))
    ui(header, start, 'Фильтр по состоянию')
    names = shell('run-as app.velum ls -1A no_backup/geo').splitlines()
    require(sorted(names) == sorted((digest + '.json').encode() for digest in PINS.values()),
            'Unexpected geo cache contents after cancellation')
    print('PASS cancelled GeoIP by and GeoSite steam, selection cleared, only two seeded files', flush=True)


def exercise_corrupt():
    select_status('Установлены')
    ui(f'Установлены · найдено 1 из {TOTAL}', 'GeoIP · ru', 'Установлен и проверен')
    select_status('Не скачаны')
    ui(f'Не скачаны · найдено {MISSING} из {TOTAL}')
    select_status('С ошибками')
    # Wait for the count, identity, reason and action in the same UI snapshot.
    retry = ui('Скачать заново', f'С ошибками · найдено 1 из {TOTAL}', 'GeoSite · epicgames',
               'Набор не прошёл проверку контрольной суммы или размера.', unique=True)
    require(retry.get('enabled') == 'true', 'Expected an enabled retry action')
    print(f'PASS corrupt GeoSite epicgames: retry available, GeoIP ru verified, {MISSING} missing', flush=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    files = fixtures(args.catalog, args.all_catalog)
    apk = args.apk.resolve(strict=True)
    UPGRADE['install'](apk, UPGRADE['version'](apk), replace=False)
    shell("run-as app.velum sh -c 'umask 077; mkdir -p no_backup && mkdir no_backup/geo'")
    for digest, data in files.items():
        if args.corrupt and digest == PINS['geosite:epicgames']:
            # Keep the byte count but invalidate the hash only in the AVD input.
            data = bytes([data[0] ^ 1]) + data[1:]
        shell(f"run-as app.velum sh -c 'umask 077; set -C; cat >no_backup/geo/{digest}.json'",
              data=data)
    open_catalog()
    if args.corrupt:
        exercise_corrupt()
    elif args.select:
        exercise_select()
    elif args.all_catalog:
        exercise_all()
    else:
        exercise()
    UPGRADE['guard'](installed=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--all-catalog', action='store_true',
                      help='Verify and seed all local files pinned by daemon/geodata/catalog.go')
    mode.add_argument('--select', action='store_true',
                      help='Select two missing datasets across searches and cancel before download')
    mode.add_argument('--corrupt', action='store_true',
                      help='Seed a damaged Epic Games copy on a fresh disposable AVD')
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--catalog', type=Path, required=True)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, catalog and APK inputs.\n')
