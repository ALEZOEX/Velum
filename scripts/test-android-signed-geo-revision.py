#!/usr/bin/env python3
"""Compare GeoIP RU before opt-in, after activation and after rollback.

Use a fresh disposable English AOSP 34 VelumLab as in test-android-signed-geo-traffic.py.
Inside its loopback-only network namespace provision three synthetic routes
with "ip route add local IP/32 dev lo table local" for 2.16.21.17, 2.27.74.17
and 31.40.201.17. Do not assign interface addresses or forward any traffic.
Discard the AVD and namespaces on exit. Only the signed candidate is installed.

python3 -IB scripts/test-android-signed-geo-revision.py --disposable
--previous alpha5.apk --apk candidate.apk --preview 8 --ndk "$NDK"
--snapshots DIR (containing both REVISION/geo/geoip/ru.json files).

For consecutive published previews use --previous preview10.apk
--apk preview11.apk --preview 11 --official to check the pinned signer on both.
"""
from contextlib import ExitStack, contextmanager
import hashlib
from pathlib import Path
import runpy
import secrets
import subprocess
import zipfile
import zlib


HERE = Path(__file__).resolve().parent
TRAFFIC = runpy.run_path(str(HERE / 'test-android-signed-geo-traffic.py'))
PRESET = runpy.run_path(str(HERE / 'test-android-signed-geo-preset.py'))
VPN, SIGNED, LAB = TRAFFIC['VPN'], TRAFFIC['SIGNED'], TRAFFIC['LAB']
ROUTES, PREP, PEER = TRAFFIC['ROUTES'], TRAFFIC['PREP'], TRAFFIC['PEER']
CATALOG, UPGRADE = SIGNED['CATALOG'], SIGNED['UPGRADE']
require, shell, ui, tap = (VPN[key] for key in ('require', 'shell', 'ui', 'tap'))
OLD = 'Стандартная · 45a96d80'
NEW = 'Обновлённая · 3136ff10'
PINS = (
    ('45a96d80ce08dff8da0a4b8e3832ca5c6ebf0088', CATALOG['PINS']['geoip:ru']),
    ('3136ff1071dc3189e43f31912dce6e48b63610ad',
     '6e7bda810fa8b55c3cad3c7fe635a3349e31112a3bfc4fe887c4381e18b1f407'),
)
PROFILE = 'GeoIP RU напрямую'
STAGE = 'Подготовить из файла'
ERROR = 'Файл не совпадает с выбранной версией геобаз. Проверьте версию и целостность файла.'
# 2.27.74.0/24 was added. 31.40.201.0/24 was removed from 31.40.200.0/22.
ADDED, REMOVED = '2.27.74.17', '31.40.201.17'
INSIDE, OUTSIDE = PEER['GEOIP'][0]


def fixtures(directory):
    files = []
    for version, digest in PINS:
        path = directory / version / 'geo/geoip/ru.json'
        require(not path.is_symlink() and path.is_file(), 'Expected a local GeoIP RU file')
        with path.open('rb') as source:
            data = source.read(2**21 + 1)
        require(len(data) <= 2**21 and hashlib.sha256(data).hexdigest() == digest,
                'Wrong GeoIP RU file for ' + version[:8])
        files.append(data)
    old, new = files
    damaged = new.replace(b'2.27.74.0/24', b'2.27.75.0/24', 1)
    require(damaged != new and len(damaged) == len(new), 'Missing GeoIP RU test prefix')
    return old, new, damaged


@contextmanager
def pick(action, data):
    UPGRADE['guard'](installed=True)
    name = f'vl-{secrets.token_hex(6)}.json'
    path = '/sdcard/Download/' + name
    shell(f'umask 077; set -C; : > {path}')
    try:
        shell(f'cat >> {path}', data=data)
        shell('am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE '
              f'-d file://{path} >/dev/null')
        tap(ui(action, unique=True))
        CATALOG['SUBSCRIPTION']['pick_file'](name)
        yield
    finally:
        UPGRADE['guard'](installed=True)
        shell(f'rm -f {path} && test ! -e {path}')


def stop():
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')


def active(version):
    return 'Версия геобаз · ' + version


def install_profile(old, damaged):
    CATALOG['open_catalog']()
    # A fresh install has no databases to upgrade. The file activation
    # control must only become available after we install the baseline.
    ui(active(OLD), SIGNED['BUNDLE']['IMPORT'], 'Подготовить обновление')
    with pick(SIGNED['BUNDLE']['IMPORT'], old):
        tap(ui('Установить (1)', SIGNED['BUNDLE']['PROMPT'], 'Отмена', unique=True, timeout=60))
        ui('Установлено из файла — 1 из 1.', active(OLD), STAGE, timeout=60)
    with pick(STAGE, damaged):
        ui(ERROR, active(OLD), STAGE, timeout=60)
    # A cold start and an actual connection below check the retained old file.
    SIGNED['ROUTING']['restart_editor'](1)
    PRESET['choose_preset'](PROFILE)
    tap(ui('Сохранить', 'Имя нового профиля', 'Отмена', unique=True, timeout=60))
    tap(CATALOG['control']('Основной', 'Выбор профиля · 2'))
    tap(ui(PROFILE, 'Выбор профиля', 'Основной', unique=True))
    CATALOG['control']('Правил в работе — 1. Напрямую — 1. Проверьте правила до подключения.')
    tap(ui('Выбрать профиль', 'Разрешить прямой выход?', 'Отмена', unique=True))
    CATALOG['control'](PROFILE, 'Выбор профиля · 2')
    stop()
    print('PASS damaged update refused, original RU profile selected', flush=True)


def restart_catalog(version):
    stop()
    UPGRADE['launch'](VPN['NAME'])
    tap(ui('Настройки', VPN['NAME'], unique=True))
    tap(ui('Профили маршрутизации', 'Приложения VPN', unique=True))
    CATALOG['control'](PROFILE, 'Выбор профиля · 2')
    x, y = LAB['control_center'](ui('Готовые режимы', unique=True))
    shell(f'input swipe {x} {y} {x} {y // 2} 400')
    tap(ui('Геобазы', unique=True))
    ui(active(version), STAGE, timeout=60)


def choose(source, target, *, cancel=False):
    tap(ui(f'Выбрать «{target}»', active(source), unique=True, timeout=60))
    button = ui('Применить версию', 'Сменить версию геобаз?', 'Отмена',
                f'{target}. Проверено наборов — 1.', unique=True)
    if cancel:
        tap(ui('Отмена', 'Сменить версию геобаз?', unique=True))
        ui(active(source), f'Выбрать «{target}»')
    else:
        tap(button)
        ui(active(target), STAGE, timeout=60)


def switch_cached(source, target):
    button = 'Подготовить обновление' if target == NEW else 'Подготовить возврат к стандартной версии'
    tap(ui(button, active(source), unique=True))
    tap(ui('Подготовить', 'Подготовить другую версию?', 'Отмена',
           f'{target}. Установленных наборов — 1.', unique=True))
    choose(source, target)
    restart_catalog(target)
    print('PASS persisted version', target, flush=True)


def traffic(snapshot, markers, version):
    PREP['PEER']['isolation']()
    direct = {INSIDE, ADDED if version == NEW else REMOVED}
    for address in (OUTSIDE, INSIDE, ADDED, REMOVED):
        TRAFFIC['http'](snapshot, address, address, markers[address] if address in direct else None)


def reconnect(snapshot, markers, version):
    stop()
    UPGRADE['launch'](VPN['NAME'])
    tap(ui('Подключить VPN', VPN['NAME'], unique=True))
    LAB['active'](VPN['NAME'])
    try:
        identity, before = ROUTES['connection']()
        traffic(snapshot, markers, version)
        current, after = ROUTES['connection']()
        require(current == identity and all(a > b for a, b in zip(after, before, strict=True)),
                'VPN changed or TUN counters did not advance in both directions')
    finally:
        tap(ui('Отключить VPN', VPN['NAME'], unique=True))
        ui('VPN выключен', 'Подключить VPN')
        LAB['expect_tunnels'](0)
        UPGRADE['guard'](installed=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=True)
    apk, code = SIGNED['candidate'](args)
    old, new, damaged = fixtures(args.snapshots)
    PEER['enable_geo']()
    PEER['GEO_TCP'].update((ADDED, REMOVED))
    with ExitStack() as stack:
        markers = {ip: stack.enter_context(TRAFFIC['direct_sink'](address=ip))
                   for ip in (INSIDE, ADDED, REMOVED)}
        snapshot = stack.enter_context(PEER['route_peer']())
        stack.enter_context(TRAFFIC['guest_probe'](args.ndk))
        for ip, marker in markers.items():
            TRAFFIC['http'](snapshot, ip, ip, marker, preflight=True)
        UPGRADE['install'](apk, code, replace=False)
        install_profile(old, damaged)
        VPN['exercise'](snapshot, lambda counter: traffic(counter, markers, OLD))
        restart_catalog(OLD)
        with pick(STAGE, new):
            tap(ui('Подготовить', 'Подготовить из файла?', 'Отмена',
                   f'{NEW}. Проверены размер и SHA-256. Установим из файла следующие наборы',
                   unique=True, timeout=60))
            choose(OLD, NEW, cancel=True)
        restart_catalog(OLD)
        reconnect(snapshot, markers, OLD)
        print('PASS staged update and cancelled activation kept old routes', flush=True)
        restart_catalog(OLD)
        switch_cached(OLD, NEW)
        reconnect(snapshot, markers, NEW)
        restart_catalog(NEW)
        switch_cached(NEW, OLD)
        reconnect(snapshot, markers, OLD)
    print(f'PASS signed versionCode={code} GeoIP RU offline opt-in and rollback, disconnected', flush=True)


def snapshot_parser(description):
    parser = SIGNED['SIGNED']['signed_parser'](description, allow_official=True)
    for option in ('--ndk', '--snapshots'):
        parser.add_argument(option, type=Path, required=True)
    return parser


if __name__ == '__main__':
    parser = snapshot_parser(__doc__)
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], PRESET['LAB']['Failure'], ROUTES['LAB']['Failure'],
            PREP['LAB']['Failure'], PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, snapshots, NDK and APK inputs.\n')
