#!/usr/bin/env python3
"""Verify signed Velum traffic in a fresh English AOSP 34 x86_64 VelumLab.

Use the private namespaces, paths and loopback addresses of the local
test-android-prepare-ci.py lab, with an unlocked guest and port 19080 free.
Run python3 -IB scripts/test-android-signed-vpn.py --disposable --previous
alpha5.apk --apk candidate.apk --ndk "$NDK" [--preview [2]]. Supply trusted APKs.
For beta.1 → beta.2 supply beta1.apk as --previous and append
--preview 14 --official --text-disconnect. This checks both signing
certificates, the visible «Отключить» button and Android tunnel removal.
Only the candidate is installed. Discard the AVD on any exit. The built-in
SOCKS peer replies locally and never forwards requests.
"""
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
    # The import SnackBar can intercept taps on an already visible tab.
    print('STEP open Settings for VPN DNS', flush=True)
    tap(ui('Настройки', NAME, unique=True,
           absent=('Импортировано 1 из 1. Пропущено дублей 0.',)))

    def scroll(x, y):
        shell(f'input swipe {x} {3*y//4} {x} {y//3} 500')

    def reveal_apps(nodes):
        # On compact phones the subscription routing card can push the
        # app picker below the fold. The home tab also shows this card.
        labels = [LAB['label'](node) for node in nodes]
        if ('VPN' not in labels or 'Правила подписки' not in labels
                or not {'Подключение', 'Маршрутизация VPN', 'Профили маршрутизации'}.intersection(labels)):
            return False
        require(labels.count('VPN') == 1, 'Ambiguous settings navigation')
        scroll(*LAB['control_center'](nodes[labels.index('VPN')]))
        return True

    print('STEP verify VPN app picker in Settings', flush=True)
    tab = ui('VPN', 'Приложения VPN', unique=True, on_missing=reveal_apps)
    print('STEP find DNS editor', flush=True)
    x, y = LAB['control_center'](tab)
    for _ in range(6):
        # The scrollable body precedes the fixed navigation bar.
        item = ui('Сервер DNS', alternative_targets=('VPN',))
        if LAB['label'](item) == 'Сервер DNS':
            break
        scroll(x, y)
    tap(ui('Сервер DNS', unique=True))
    ui('Сохранить', 'Отмена', unique=True)
    require(SUB['control']().get('focused') == 'true', 'DNS editor has no focus')
    shell('input keyevent MOVE_END' + ' DEL' * 32 + f' && input text {DNS}')
    require(SUB['control']().get('text') == DNS, 'Unexpected DNS input')
    print('STEP save and verify DNS', flush=True)
    tap(ui('Сохранить', unique=True))
    SUB['control']('Сервер DNS', DNS)
    tap(ui('VPN', unique=True))


def exercise(snapshot, traffic, *, data=b'socks5://10.0.2.2:19080#VelumLab',
             preview='Ссылки · новых профилей — 1 из 1', text_disconnect=False):
    print('STEP launch signed VPN app', flush=True)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    print('STEP import VPN fixture', flush=True)
    SUB['import_file'](data=data, first=NAME, preview=preview)
    exercise_imported(snapshot, traffic, text_disconnect=text_disconnect)


def exercise_imported(snapshot, traffic, *, text_disconnect=False):
    configure_dns()
    UPGRADE['guard'](installed=True)
    print('STEP connect VPN', flush=True)
    tap(ui('Подключить VPN', NAME, unique=True))
    system, confirm = PREP['system_ui'], PREP['confirm']
    print('STEP confirm VPN consent', flush=True)
    confirm(system('com.android.vpndialogs', 'Connection request', 'CANCEL',
                   resource='android:id/button1'), 'OK')
    print('STEP confirm notifications', flush=True)
    confirm(system('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                   resource=':id/permission_allow_button'), 'Allow')
    print('STEP verify active VPN', flush=True)
    LAB['active'](NAME)
    try:
        identity, before = ROUTES['connection']()
        print('STEP verify VPN traffic', flush=True)
        traffic(snapshot)
        current, after = ROUTES['connection']()
        require(current == identity and all(a > b for a, b in zip(after, before, strict=True)),
                'VPN changed or TUN counters did not advance in both directions')
    finally:
        if text_disconnect:
            print('STEP disconnect VPN via home text button', flush=True)
            button = ui('Отключить', 'Отключить VPN', NAME, unique=True)
            require(button.get('clickable') == 'true', 'Home disconnect button is not clickable')
            tap(button)
        else:
            print('STEP disconnect VPN', flush=True)
            tap(ui('Отключить VPN', NAME, unique=True))
        ui('VPN выключен', 'Подключить VPN')
        LAB['expect_tunnels'](0)
        UPGRADE['guard'](installed=True)


def run_probe(args, *, source, peer_factory, traffic):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=True)
    apk, code = SIGNED['candidate'](args)
    clang = args.ndk / 'toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android34-clang'
    PEER['TARGETS'].update(ROUTES['ALIASES'])
    with tempfile.TemporaryDirectory() as tmp, peer_factory() as snapshot:
        probe = Path(tmp) / 'probe'
        subprocess.run([clang, '-std=c17', '-O2', '-Werror', '-Wall', '-Wextra',
                        '-x', 'c', '-', '-o', probe], input=source.encode(),
                       check=True, timeout=60)
        UPGRADE['install'](apk, code, replace=False)
        path = ROUTES['CLIENT']
        shell(f'umask 077; set -C; : > {path}')
        try:
            shell(f'cat >> {path} && chmod 700 {path}', data=probe.read_bytes())
            exercise(snapshot, traffic, text_disconnect=getattr(args, 'text_disconnect', False))
        finally:
            LAB['isolation']()
            LAB['emulator']()
            shell(f'rm -f {path} && test ! -e {path}')
    return code


def run(args):
    def traffic(snapshot):
        ROUTES['traffic'](snapshot, PEER['DOMAINS'], False, {})

    code = run_probe(args, source=ROUTES['SOURCE'], peer_factory=PEER['route_peer'], traffic=traffic)
    print(f'PASS signed versionCode={code} TCP/UDP IPv4+IPv6, DNS A+AAAA, disconnected', flush=True)


def vpn_parser():
    parser = SIGNED['SIGNED']['signed_parser'](__doc__, allow_official=True)
    parser.add_argument('--ndk', type=Path, required=True)
    parser.add_argument('--text-disconnect', action='store_true',
                        help='Require the home Отключить text button (beta.2) and verify TUN removal')
    return parser


if __name__ == '__main__':
    parser = vpn_parser()
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], ROUTES['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, NDK and APK inputs.\n')
