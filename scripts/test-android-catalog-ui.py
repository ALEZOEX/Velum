#!/usr/bin/env python3
"""Check the offline Android geo catalog in a fresh disposable VelumLab.

Run python3 -IB scripts/test-android-catalog-ui.py --disposable --apk debug.apk
--catalog DIR in the isolated API 34 lab described in test-android-preserve.py.
DIR must contain the two pinned SHA256.json fixtures below. Discard the AVD
afterwards. Use --corrupt on a separate fresh AVD to check integrity errors.
No profiles, VPN, downloads or app data resets are needed.
"""
import argparse
import hashlib
from pathlib import Path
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
PINS = {
    'geoip:ru': '96acc395e0631067ffc3e4a98b64698f3fc32388afb18066bcbb21eec51f1536',
    'geosite:epicgames': 'ad5cd738e35870e0badd74c19d663c8038bf5fe8e5d9bef0cc93558c273fb5e6',
}


def fixtures(directory):
    files = {}
    for name, digest in PINS.items():
        path = directory / (digest + '.json')
        require(not path.is_symlink() and path.is_file() and path.stat().st_size <= 2**21,
                'Expected a local catalog file for ' + name)
        data = path.read_bytes()
        require(hashlib.sha256(data).hexdigest() == digest, 'Wrong SHA-256 for ' + name)
        files[digest] = data
    return files


def open_catalog():
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Настройки', 'Добавить сервер', unique=True, timeout=90))
    tap(ui('Профили маршрутизации', 'Приложения VPN', unique=True))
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
    ui('Все наборы · найдено 1 из 45', 'GeoSite · epicgames', 'Установлен и проверен')
    select_status('Установлены')
    ui('Установлены · найдено 1 из 45', 'GeoSite · epicgames')
    tap(ui('Очистить поиск', unique=True))
    ui('Установлены · найдено 2 из 45', 'GeoIP · ru', 'Установлен и проверен')
    print('PASS 2 installed datasets: GeoIP ru and GeoSite epicgames', flush=True)

    select_status('Не скачаны')
    ui('Не скачаны · найдено 43 из 45')
    tap(control())
    shell('input text steam && input keyevent ENTER')
    download = ui('Скачать', 'Не скачаны · найдено 1 из 45', 'GeoSite · steam', unique=True)
    require(download.get('enabled') == 'true', 'Expected an enabled download action')
    select_status('Установлены')
    ui('Установлены · найдено 0 из 45')
    print('PASS 43 missing datasets: Steam available to download and excluded by installed filter', flush=True)


def exercise_corrupt():
    select_status('Установлены')
    ui('Установлены · найдено 1 из 45', 'GeoIP · ru', 'Установлен и проверен')
    select_status('Не скачаны')
    ui('Не скачаны · найдено 43 из 45')
    select_status('С ошибками')
    # Wait for the count, identity, reason and action in the same UI snapshot.
    retry = ui('Скачать заново', 'С ошибками · найдено 1 из 45', 'GeoSite · epicgames',
               'Набор не прошёл проверку контрольной суммы или размера.', unique=True)
    require(retry.get('enabled') == 'true', 'Expected an enabled retry action')
    print('PASS corrupt GeoSite epicgames: retry available, GeoIP ru verified, 43 missing', flush=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    files = fixtures(args.catalog)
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
    else:
        exercise()
    UPGRADE['guard'](installed=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--corrupt', action='store_true',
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
