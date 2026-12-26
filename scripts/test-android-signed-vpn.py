#!/usr/bin/env python3
"""Verify signed Velum traffic in a fresh English AOSP 34 x86_64 VelumLab.

Use the private namespaces, paths and loopback addresses of the local
test-android-prepare-ci.py lab, with an unlocked guest and port 19080 free.
Run python3 -IB scripts/test-android-signed-vpn.py --disposable --previous
alpha5.apk --apk candidate.apk --ndk "$NDK" [--preview]. Supply trusted APKs.
Only the candidate is installed. Discard the AVD on any exit. The built-in
SOCKS peer replies locally and never forwards requests.
"""
import argparse
from pathlib import Path
import runpy
import subprocess
import tempfile
import zipfile
import zlib


HERE = Path(__file__).resolve().parent
SIGNED = runpy.run_path(str(HERE / 'test-android-signed-geo.py'))
SUB = SIGNED['SIGNED']['SUB']
UPGRADE, LAB = SUB['UPGRADE'], SUB['LAB']
ROUTES = runpy.run_path(str(HERE / 'test-android-routes.py'))
PREP = ROUTES['PREP']
PEER = runpy.run_path(str(HERE / 'test-android-route-peer.py'))
require, shell = LAB['require'], LAB['shell']
ui, tap = LAB['wait_ui'], LAB['tap']
NAME = 'VelumLab'
DNS = '192.0.2.53'


def configure_dns():
    # The release defaults to DoH. A numeric DNS setting selects UDP on
    # port 53, which the local SOCKS fixture answers for test names only.
    tap(ui('Настройки', NAME, unique=True))
    x, y = LAB['control_center'](ui('VPN', 'Приложения VPN', unique=True))
    for _ in range(6):
        # The scrollable body precedes the fixed navigation bar.
        item = ui('Сервер DNS', alternative_targets=('VPN',))
        if LAB['label'](item) == 'Сервер DNS':
            break
        shell(f'input swipe {x} {3*y//4} {x} {y//3} 500')
    tap(ui('Сервер DNS', unique=True))
    ui('Сохранить', 'Отмена', unique=True)
    require(SUB['control']().get('focused') == 'true', 'DNS editor has no focus')
    shell('input keyevent MOVE_END' + ' DEL' * 32 + f' && input text {DNS}')
    require(SUB['control']().get('text') == DNS, 'Unexpected DNS input')
    tap(ui('Сохранить', unique=True))
    SUB['control']('Сервер DNS', DNS)
    tap(ui('VPN', unique=True))


def exercise(snapshot):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    SUB['import_file'](data=b'socks5://10.0.2.2:19080#VelumLab', first=NAME,
                       preview='Ссылки · новых профилей — 1 из 1')
    configure_dns()
    UPGRADE['guard'](installed=True)
    tap(ui('Подключить VPN', NAME, unique=True))
    system, confirm = PREP['system_ui'], PREP['confirm']
    confirm(system('com.android.vpndialogs', 'Connection request', 'CANCEL',
                   resource='android:id/button1'), 'OK')
    confirm(system('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                   resource=':id/permission_allow_button'), 'Allow')
    LAB['active'](NAME)
    try:
        identity, before = ROUTES['connection']()
        # The global-mode probes check random echo payloads, DNS transactions
        # and a corresponding SOCKS counter change for every exchange.
        ROUTES['traffic'](snapshot, PEER['DOMAINS'], False, {})
        current, after = ROUTES['connection']()
        require(current == identity and all(a > b for a, b in zip(after, before, strict=True)),
                'VPN changed or TUN counters did not advance in both directions')
    finally:
        tap(ui('Отключить VPN', NAME, unique=True))
        ui('VPN выключен', 'Подключить VPN')
        LAB['expect_tunnels'](0)
        UPGRADE['guard'](installed=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=True)
    apk, code = SIGNED['candidate'](args)
    clang = args.ndk / 'toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android34-clang'
    PEER['TARGETS'].update(ROUTES['ALIASES'])
    with tempfile.TemporaryDirectory() as tmp, PEER['route_peer']() as snapshot:
        probe = Path(tmp) / 'probe'
        subprocess.run([clang, '-std=c17', '-O2', '-Werror', '-Wall', '-Wextra',
                        '-x', 'c', '-', '-o', probe], input=ROUTES['SOURCE'].encode(),
                       check=True, timeout=60)
        UPGRADE['install'](apk, code, replace=False)
        path = ROUTES['CLIENT']
        shell(f'umask 077; set -C; : > {path}')
        try:
            shell(f'cat >> {path} && chmod 700 {path}', data=probe.read_bytes())
            exercise(snapshot)
        finally:
            LAB['isolation']()
            LAB['emulator']()
            shell(f'rm -f {path} && test ! -e {path}')
    print(f'PASS signed versionCode={code} TCP/UDP IPv4+IPv6, DNS A+AAAA, disconnected', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--previous', type=Path, required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--ndk', type=Path, required=True)
    parser.add_argument('--preview', action='store_true')
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], ROUTES['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, NDK and APK inputs.\n')
