#!/usr/bin/env python3
"""Check an in-place debug APK upgrade on a fresh, disposable VelumLab.

Run python3 -IB scripts/test-android-preserve.py --disposable --previous old.apk
--apk new.apk in the private user/network namespaces of the unlocked AOSP 34
x86_64 emulator (port 5560, only lo up, adb on PATH, ANDROID_HOME set).
Use trusted debug builds with one signing key and increasing version codes.
The new build must have the home favorites picker. No peer or VPN is needed.
Discard the AVD afterwards. The script never uninstalls or clears app data.
"""
import argparse
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import zipfile


LAB = runpy.run_path(str(Path(__file__).with_name('test-android-vpn.py')))
require, shell = LAB['require'], LAB['shell']
ui, tap = LAB['wait_ui'], LAB['tap']
FAVORITE, SELECTED = 'VelumLab', 'VelumBackup'
ROWS = [
    {'name': FAVORITE, 'uri': 'socks5://10.0.2.2:19080#VelumLab', 'favorite': True},
    {'name': SELECTED, 'uri': 'socks5://10.0.2.2:19081#VelumBackup', 'favorite': False},
]


def guard(installed):
    LAB['isolation']()
    require(LAB['adb']('devices').strip().splitlines() ==
            [b'List of devices attached', b'emulator-5560\tdevice'],
            'Expected one online emulator')
    LAB['emulator']()
    require(shell('id -u').strip() == b'2000' and shell('am get-current-user').strip() == b'0'
            and shell('getprop sys.boot_completed').strip() == b'1'
            and shell('getprop ro.build.version.sdk').strip() == b'34'
            and shell('getprop ro.product.cpu.abi').strip() == b'x86_64',
            'Expected a booted API 34 x86_64 AVD with Android shell, user 0')
    packages = shell('pm list packages -u').splitlines()
    expected = [b'package:app.velum'] if installed else []
    require(b'package:android' in packages and b'package:com.google.android.gms' not in packages
            and (b'package:app.velum' in packages) == installed
            and shell('pm list packages -3 -u').splitlines() == expected,
            'Unexpected AOSP package state')
    require(shell('settings get secure always_on_vpn_app').strip() == b'null'
            and shell('settings get secure always_on_vpn_lockdown').strip() in (b'null', b'0')
            and not LAB['tunnels']() and 'VPN' not in LAB['uplinks'](),
            'Unexpected VPN or policy')


def version(apk):
    tools = Path(os.environ['ANDROID_HOME']) / 'build-tools' / os.getenv('BUILD_TOOLS', '36.0.0')
    info = subprocess.check_output([tools / 'aapt', 'dump', 'badging', apk],
                                   stderr=subprocess.DEVNULL, timeout=30)
    match = re.match(rb"package: name='app\.velum' versionCode='([1-9][0-9]*)' ", info)
    with zipfile.ZipFile(apk) as archive:
        require(match and b'application-debuggable' in info.splitlines()
                and {'assets/flutter_assets/kernel_blob.bin', 'lib/x86_64/libvelum.so',
                     'lib/x86_64/libflutter.so'} <= set(archive.namelist()),
                'Expected a Velum x86_64 debug APK')
    return int(match[1])


def install(apk, code, *, replace):
    guard(installed=replace)
    flags = ['-r'] if replace else ['-R']
    result = LAB['adb']('install', '-t', *flags, str(apk), timeout=120)
    require(b'Success' in result.splitlines(), 'Installation not confirmed')
    guard(installed=True)
    require(shell('pm list packages --show-versioncode app.velum').splitlines() ==
            [f'package:app.velum versionCode:{code}'.encode()], 'Unexpected installed version')


def check_store():
    state = json.loads(shell('run-as app.velum cat no_backup/profiles.json'))
    rows = state['profiles']
    require(state['version'] == 2 and type(state['selected']) is int and state['selected'] == 1
            and len(rows) == len(ROWS) and all(
                row['name'] == expected['name'] and row['uri'] == expected['uri']
                and row['favorite'] is expected['favorite']
                for row, expected in zip(rows, ROWS)), 'Unexpected saved profiles or selection')
    ids = tuple(row['id'] for row in rows)
    require(all(isinstance(value, str) and value for value in ids)
            and len(set(ids)) == len(ids), 'Invalid profile identities')
    return ids


def launch(name):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    ui(name, 'Подключить VPN', unique=True, timeout=90)


def run(args):
    require(args.disposable, 'Requires --disposable')
    previous, current = args.previous.resolve(strict=True), args.apk.resolve(strict=True)
    old, new = version(previous), version(current)
    require(old < new, 'Expected increasing version codes')
    install(previous, old, replace=False)
    # Seed only the old app. Selecting a different server forces the old
    # client to serialize its own profile store before package replacement.
    payload = {'version': 1, 'profiles': ROWS, 'selected': 0, 'settings': {'mode': 'tun'}}
    shell("run-as app.velum sh -c 'umask 077; mkdir -p no_backup && "
          "test ! -e no_backup/profiles.json && test ! -e no_backup/vpn-session.json && "
          "cat >no_backup/profiles.json'", data=json.dumps(payload).encode())
    launch(FAVORITE)
    tap(ui('Серверы', 'Подключить VPN', unique=True))
    tap(ui(SELECTED, unique=True))
    ui(SELECTED, 'Подключить VPN', unique=True)
    ids = check_store()
    print(f'PASS previous versionCode={old} saved selection and favorite', flush=True)
    install(current, new, replace=True)
    launch(SELECTED)
    require(check_store() == ids, 'Profile identities changed during upgrade')
    # The current row is always included in the picker. Only the other
    # server proves that a favorite actually survived the upgrade.
    tap(ui('Избранное', SELECTED, 'Подключить VPN', unique=True))
    ui(FAVORITE, unique=True)
    print(f'PASS upgrade {old} -> {new}: profiles, selection and favorite', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--previous', type=Path, required=True)
    parser.add_argument('--apk', type=Path, required=True)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
