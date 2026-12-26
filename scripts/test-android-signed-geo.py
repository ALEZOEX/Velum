#!/usr/bin/env python3
"""Check offline Geo JSON import and restart through the signed Android UI.

Run python3 -IB scripts/test-android-signed-geo.py --disposable --previous
alpha5.apk --apk candidate.apk --catalog DIR in a fresh isolated English AOSP
34 VelumLab as in test-android-preserve.py. Supply the two public SHA256.json
fixtures from test-android-geo-import.py. For --bundle FILE, supply all 45
files in DIR and the JSON exported by geoexport --bundle in catalog.go order.
With --bundle, add --routing-profile docs/examples/routing/games-proxy-ru-direct.json
to check the saved profile and active default after a further restart.
Add --apply-routing-profile to confirm direct access, check the selection
after restart and restore the default. This checks UI state only, not traffic.
Only the candidate is installed.
Use a trusted x86_64 alpha.5 release as the signing reference. Pass --preview
only for the private 19000 preview. No VPN or downloads. Discard the AVD.
"""
import argparse
import hashlib
import json
from pathlib import Path
import runpy
import subprocess
import zipfile
import zlib


SIGNED = runpy.run_path(str(Path(__file__).with_name('test-android-signed-subscription.py')))
ROUTING = runpy.run_path(str(Path(__file__).with_name('test-android-routing-file.py')))
BUNDLE = ROUTING['GEO']
GEO = BUNDLE['GEO']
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


def verified_bundle(path, directory):
    require(not path.is_symlink() and path.is_file(), 'Expected a local Geo bundle file')
    files = CATALOG['fixtures'](directory, all_catalog=True)
    expected = BUNDLE['bundle'](files)
    # Match the additional escapes produced by geoexport's Go json.Marshal.
    for char in '<>&\u2028\u2029':
        expected = expected.replace(char.encode(), f'\\u{ord(char):04x}'.encode())
    require(len(expected) <= 2**21, 'Geo bundle exceeds 2 MiB')
    with path.open('rb') as source:
        data = source.read(len(expected) + 1)
    require(data == expected, 'Geo bundle differs from the verified catalog in catalog order')
    return data


def verified_profile(path):
    # Only the reviewed public example may be staged in shared Downloads.
    require(not path.is_symlink() and path.is_file(), 'Expected a local routing example')
    with path.open('rb') as source:
        data = source.read(1025)
    require(len(data) <= 1024 and hashlib.sha256(data).hexdigest() == ROUTING['EXAMPLE_SHA'],
            'Unexpected routing example')
    return data


def exercise_selection(name):
    UPGRADE['guard'](installed=True)
    tap(ui(name, 'Выбор профиля', 'Основной', unique=True))
    CATALOG['control']('Правил в работе — 3. Напрямую — 1. Проверьте правила до подключения.')
    tap(ui('Выбрать профиль', 'Разрешить прямой выход?', 'Отмена', unique=True))
    CATALOG['control'](name, 'Выбор профиля · 2')

    # The shared restart_editor helper requires the default to be active.
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Настройки', 'Добавить сервер', unique=True, timeout=90))
    tap(ui('Профили маршрутизации', 'Приложения VPN', unique=True))
    ui('Действия с профилем', 'Готовые режимы', unique=True)
    tap(CATALOG['control'](name, 'Выбор профиля · 2'))
    tap(ui('Основной', 'Выбор профиля', name, unique=True))
    CATALOG['control']('Основной', 'Выбор профиля · 2')
    tap(ROUTING['restart_editor'](2))
    ui('Выбор профиля', 'Основной', name)


def run(args):
    require(args.disposable, 'Requires --disposable')
    profile = getattr(args, 'routing_profile', None)
    apply_profile = getattr(args, 'apply_routing_profile', False)
    require(not apply_profile or profile is not None, '--apply-routing-profile requires --routing-profile')
    if profile is not None:
        require(args.bundle is not None, '--routing-profile requires --bundle')
        profile_data = verified_profile(profile)
    if args.bundle is not None:
        data = verified_bundle(args.bundle, args.catalog)
    else:
        active = CATALOG['catalog_pins']()
        pins = GEO['PINS']
        require(all(active.get(key) == pins[key] for key, _, _ in DATASETS), 'Stale Geo fixtures')
        files = CATALOG['fixtures'](args.catalog)
    apk, code = candidate(args)
    UPGRADE['install'](apk, code, replace=False)
    CATALOG['open_catalog']()
    # The cancellation branches check private storage and are debug-only.
    if args.bundle is not None:
        BUNDLE['import_bundle'](data, cancel_first=False)
    else:
        for key, query, title in DATASETS:
            GEO['import_file'](query, title, files[pins[key]], cancel_first=False)

    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    CATALOG['open_catalog']()
    if args.bundle is not None:
        CATALOG['exercise_all']()
        result = '45 installed Geo datasets'
        if profile is not None:
            # Release builds expose the active profile and saved names via UI only.
            ROUTING['restart_editor'](1)
            ROUTING['import_profile'](profile_data)
            tap(ROUTING['restart_editor'](2))
            name = json.loads(profile_data)['name']
            ui('Выбор профиля', 'Основной', name)
            if apply_profile:
                exercise_selection(name)
                result += ' and Steam/Epic/RU UI selection persisted, default restored'
            else:
                result += ' and saved Steam/Epic/RU profile with default still active'
    else:
        check_installed()
        result = 'GeoIP ru and GeoSite epicgames'
    UPGRADE['guard'](installed=True)
    print(f'PASS signed versionCode={code} verified {result} after restart', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--previous', type=Path, required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--catalog', type=Path, required=True)
    parser.add_argument('--bundle', type=Path, help='Full geoexport JSON in active catalog order')
    parser.add_argument('--routing-profile', type=Path,
                        help='Pinned games-proxy-ru-direct.json example (requires --bundle)')
    parser.add_argument('--apply-routing-profile', action='store_true',
                        help='Select the imported profile offline and restore default (requires --routing-profile)')
    parser.add_argument('--preview', action='store_true', help='Require the private preview instead of alpha.6')
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, catalog and APK inputs.\n')
