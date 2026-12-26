#!/usr/bin/env python3
"""Check all → except → all on signed Velum in a disposable English AOSP 34 lab.

Use a fresh private VelumLab as for test-android-signed-vpn.py, with live
Ethernet or netsimd WIFI pcap and port 19080 free. Supply trusted APKs.
Build scripts/tests/android-scope-lab/build.py --output scope.apk first.
Do not preinstall either package. Discard the AVD and capture on any exit.

python3 -IB scripts/test-android-signed-app-scope.py --disposable --previous
alpha5.apk --apk candidate.apk --preview 3 --scope-apk scope.apk --pcap
lab.pcap --require-ipv6-direct
"""
from contextlib import contextmanager
import os
from pathlib import Path
import runpy
import signal
import subprocess
import zipfile
import zlib


HERE = Path(__file__).resolve().parent
SCOPE = runpy.run_path(str(HERE / 'test-android-app-scope.py'))
SIGNED_VPN = SCOPE['load']('signed_vpn', 'test-android-signed-vpn.py')
PREP, LAB = SIGNED_VPN.PREP, SIGNED_VPN.LAB
vpn = SCOPE['vpn']
require, shell = LAB['require'], LAB['shell']
ui, tap = LAB['wait_ui'], LAB['tap']


def install_probe(path):
    tools = Path(os.environ['ANDROID_HOME']) / 'build-tools' / os.getenv('BUILD_TOOLS', '36.0.0')
    info = subprocess.check_output([tools / 'aapt', 'dump', 'badging', path],
                                   stderr=subprocess.DEVNULL, timeout=30)
    require(info.startswith(b"package: name='app.velum.scopelab' versionCode='1' ")
            and b"launchable-activity: name='app.velum.scopelab.ProbeActivity'" in info,
            'Expected the Scope Lab APK')
    result = LAB['adb']('install', '-t', '-R', str(path), timeout=120)
    require(b'Success' in result.splitlines(), 'Scope Lab installation not confirmed')
    return SCOPE['probe_uid']()


def check_guest(uid):
    LAB['isolation']()
    LAB['emulator']()
    require(sorted(shell('pm list packages -3 -u').splitlines()) ==
            [b'package:app.velum', b'package:app.velum.scopelab']
            and SCOPE['probe_uid']() == uid and PREP['no_policy'](),
            'Unexpected package, UID or VPN policy')
    LAB['expect_tunnels'](0)
    PREP['guest_links']()


def set_exclusion(exclude):
    SCOPE['save_exclusion'](exclude)
    # Reopen the saved choice. The traffic probe checks the actual UID.
    tap(ui('Приложения VPN', unique=True))
    SCOPE['control'](SCOPE['EXCEPT'] if exclude else SCOPE['ALL'])
    if exclude:
        row = SCOPE['find_probe']()
        SCOPE['control']('Выбрано 1 из 128')
        require(row.get('checked') == 'true', 'Saved exclusion does not select Scope Lab')
    shell('input keyevent BACK')
    tap(ui('VPN', 'Приложения VPN', unique=True))
    ui('Подключить VPN', SIGNED_VPN.NAME, unique=True)


@contextmanager
def session(phase, uid):
    check_guest(uid)
    if phase != 'initial':
        set_exclusion(phase == 'excluded')
    tap(ui('Подключить VPN', SIGNED_VPN.NAME, unique=True))
    if phase == 'initial':
        system, confirm = PREP['system_ui'], PREP['confirm']
        confirm(system('com.android.vpndialogs', 'Connection request', 'CANCEL',
                       resource='android:id/button1'), 'OK')
        confirm(system('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                       resource=':id/permission_allow_button'), 'Allow')
    LAB['active'](SIGNED_VPN.NAME)
    try:
        identity, before = SIGNED_VPN.ROUTES['connection']()
        yield
        current, after = SIGNED_VPN.ROUTES['connection']()
        require(current == identity and all(a > b for a, b in zip(after, before, strict=True)),
                'VPN changed or TUN counters did not advance in both directions')
    finally:
        # A failed probe may still be in the foreground.
        shell('am start -W -n app.velum/.MainActivity', timeout=45)
        tap(ui('Отключить VPN', SIGNED_VPN.NAME, unique=True))
        ui('VPN выключен', 'Подключить VPN')
        check_guest(uid)


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=True)
    apk, code = SIGNED_VPN.SIGNED['candidate'](args)
    probe = args.scope_apk.resolve(strict=True)
    with SCOPE['capture'](args.pcap) as (server, stream):
        SIGNED_VPN.UPGRADE['install'](apk, code, replace=False)
        shell('am start -W -n app.velum/.MainActivity', timeout=45)
        tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
        SIGNED_VPN.SUB['import_file'](data=b'socks5://10.0.2.2:19080#VelumLab', first=SIGNED_VPN.NAME,
                                  preview='Ссылки · новых профилей — 1 из 1')
        SIGNED_VPN.configure_dns()
        # The signed installation and import guards require Velum alone.
        SIGNED_VPN.UPGRADE['guard'](installed=True)
        uid = install_probe(probe)
        check_guest(uid)
        SCOPE['exercise'](server, stream, uid, session=session,
                          require_ipv6_direct=args.require_ipv6_direct)
    print(f'PASS signed versionCode={code} app scope, disconnected', flush=True)


if __name__ == '__main__':
    parser = SIGNED_VPN.SIGNED['SIGNED']['signed_parser'](__doc__)
    parser.add_argument('--scope-apk', required=True, type=Path)
    parser.add_argument('--pcap', required=True, type=Path)
    parser.add_argument('--require-ipv6-direct', action='store_true',
                        help='require direct IPv6 SYNs without VPN and with the probe UID excluded')
    signal.signal(signal.SIGTERM, vpn.interrupt)
    try:
        run(parser.parse_args())
    except (vpn.Failure, LAB['Failure'], SIGNED_VPN.SIGNED['LAB']['Failure'],
            SIGNED_VPN.ROUTES['LAB']['Failure'], PREP['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, capture and APK inputs.\n')
