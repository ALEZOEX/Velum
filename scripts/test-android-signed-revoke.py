#!/usr/bin/env python3
"""Forget the signed preview VPN in Settings and reauthorize it after a cold start.

Run python3 -uIB scripts/test-android-signed-revoke.py --disposable
--previous alpha5.apk --apk preview8.apk --preview 8 with trusted x86_64 splits
in a fresh private English AOSP 34 VelumLab as for signed-recovery. Leave
port 19080 free. Use default autoConnect off, no Always-on or Lockdown.
For hosted dispatch use --hosted --official --previous preview8.apk with
--apk preview9.apk --preview 9. Discard the AVD on any exit. No claim about continuous traffic isolation.
"""
from pathlib import Path
import runpy
import secrets
import subprocess
import threading
import zipfile
import zlib

REC = runpy.run_path(str(Path(__file__).with_name('test-android-signed-recovery.py')))
LAB, PREP, LOCK, SIGNED = REC['LAB'], REC['PREP'], REC['LOCK'], REC['SIGNED']
require, shell, ui, tap = REC['require'], REC['shell'], REC['ui'], REC['tap']
peer = REC['peer']
APP_OP = 'cmd appops get app.velum ACTIVATE_VPN'


def same_guest(original, code):
    require(REC['guest']('normal', code) == original, 'Guest or package UID changed')


def grant(mode):
    return shell(APP_OP).startswith(b'ACTIVATE_VPN: ' + mode + b';')


def idle():
    links = LAB['uplinks']()
    return (bool({'WIFI', 'MOBILE'} & links.keys()) and 'VPN' not in links
            and not LAB['tunnels']())


def revoked(original, code):
    same_guest(original, code)
    require(grant(b'ignore') and idle(), 'Expected revoked VPN and no tunnel')


def forget(original, code, previous):
    system = PREP['system_ui']
    settings = PREP['SETTINGS']
    shell('am start -W -a android.settings.VPN_SETTINGS', timeout=30)
    tap(system(settings, 'Velum', 'Connected', resource=':id/settings_button'))
    tap(system(settings, 'Forget VPN', 'Velum', 'Always-on VPN', 'Block connections without VPN'))
    button = system(settings, 'FORGET', 'Velum', 'DISMISS', resource='android:id/button2')
    same_guest(original, code)
    require(grant(b'allow') and REC['owner'](original[1]) == previous[0]
            and REC['ROUTES']['connection']()[0] == previous[1], 'VPN changed before Forget')
    PREP['confirm'](button, 'FORGET')
    LOCK['wait_until'](lambda: grant(b'ignore') and idle(), 20, 'VPN not revoked by Settings')
    revoked(original, code)
    print('PASS Settings revoked ACTIVATE_VPN and released VPN network and TUN', flush=True)


def consent(original, code, action, resource):
    button = PREP['system_ui']('com.android.vpndialogs', 'Connection request', 'CANCEL', 'OK',
                               resource=resource)
    revoked(original, code)
    PREP['confirm'](button, action)


def exercise(server, original, code):
    same_guest(original, code)
    require(grant(b'allow'), 'Missing initial grant')
    previous = REC['traffic'](server, original[1])
    forget(original, code, previous)

    # A cold start could hide stale Flutter state in the original process.
    require(REC['process']() == previous[0], 'Velum exited during Forget')
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    # onRevoke publishes an error with the permission reason. A plain idle
    # state is only expected after the next cold start.
    ui('Подключить VPN', 'Ошибка подключения', 'Разрешение VPN отозвано.',
       'VelumLab', unique=True, timeout=15,
       absent=('Отключить VPN', 'Туннель запущен', 'Соединение проверено',
               'Подключение…', 'Повторное подключение…', 'Туннель приостановлен',
               'Статус VPN неизвестен', 'Отключение…', 'Смена сервера…'))
    revoked(original, code)
    require(REC['process']() == previous[0], 'Velum restarted on resume')
    print('PASS original process showed the revoked permission and a reconnect action for VelumLab', flush=True)
    shell(LOCK['STOP_COMMANDS']['force-stop'])
    LOCK['wait_until'](lambda: not REC['process'](), 15, 'Velum did not stop')
    revoked(original, code)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    connect = ui('Подключить VPN', 'VPN выключен', 'VelumLab', unique=True, timeout=90)
    pid = REC['process']()
    require(pid and pid != previous[0], 'Expected a new GUI process')
    revoked(original, code)
    tap(connect)
    consent(original, code, 'CANCEL', 'android:id/button2')
    connect = ui('Подключить VPN', 'VPN выключен', 'VelumLab',
                 'Android не разрешил подключение VPN.', unique=True)
    revoked(original, code)
    print('PASS cold start and CANCEL kept the saved profile disconnected', flush=True)

    tap(connect)
    consent(original, code, 'OK', 'android:id/button1')
    LAB['active']('VelumLab')
    same_guest(original, code)
    require(grant(b'allow'), 'No explicit VPN re-grant')
    current = REC['traffic'](server, original[1], previous)
    same_guest(original, code)
    require(current[0] == pid and grant(b'allow'), 'Process or permission changed during traffic')
    print(f'PASS signed versionCode {code} re-granted, new VPN with fresh IPv4+IPv6 HTTP', flush=True)
    tap(ui('Отключить VPN', 'VelumLab', unique=True, absent=('Android не разрешил подключение VPN.',)))
    ui('VPN выключен', 'Подключить VPN')
    LOCK['wait_until'](idle, 20, 'VPN remained connected')
    same_guest(original, code)
    require(grant(b'allow'), 'Ordinary disconnect lost VPN permission')
    print('PASS ordinary disconnect retained permission', flush=True)


def run(args):
    candidates = SIGNED['SIGNED']['CANDIDATES']
    require(args.disposable and args.preview in candidates and args.preview >= 8,
            'Requires --disposable --preview 8 or later')
    require(not args.hosted or args.official, '--hosted requires --official')
    PREP['guard'](disposable_local=not args.hosted)
    apk, code = SIGNED['candidate'](args)
    require(code == candidates[args.preview][1], 'Unexpected preview code')
    require(peer.isolated(), 'Expected private loopback')
    with peer.Server(peer.SOCKS, peer.Peer) as server:
        server.nonce = secrets.token_hex(16).encode()
        thread = threading.Thread(target=server.serve_forever, args=(.1,))
        thread.start()
        try:
            REC['UPGRADE']['install'](apk, code, replace=False)
            original = REC['guest']('normal', code)
            REC['configure']('normal')
            exercise(server, original, code)
        finally:
            server.shutdown()
            thread.join()


def revoke_parser():
    parser = SIGNED['SIGNED']['signed_parser'](__doc__, allow_official=True)
    parser.add_argument('--hosted', action='store_true',
                        help='Require the hosted Velum Android dispatch job and --official')
    return parser


if __name__ == '__main__':
    parser = revoke_parser()
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], REC['ROUTES']['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure'], LOCK['lab']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
