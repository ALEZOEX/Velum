#!/usr/bin/env python3
"""Remove an excluded lab app while disconnected, then repair the signed VPN.

Use a fresh private English AOSP 34 VelumLab as for test-android-signed-app-scope.py,
port 19080 free, trusted APKs, live Ethernet or netsimd WIFI pcap. Neither package
may be preinstalled. Only the Scope Lab APK installed here is uninstalled.
Discard the AVD and capture on any exit.

python3 -IB scripts/test-android-signed-app-change.py --disposable --previous
alpha5.apk --apk candidate.apk --preview 8 --scope-apk scope.apk --pcap
lab.pcap --require-ipv6-direct
"""
from pathlib import Path
import runpy
import secrets
import signal
import subprocess
import zipfile
import zlib


APP = runpy.run_path(str(Path(__file__).with_name('test-android-signed-app-scope.py')))
SIGNED, PREP, LAB, SCOPE = (APP[key] for key in ('SIGNED_VPN', 'PREP', 'LAB', 'SCOPE'))
vpn, require, shell, ui, tap = (APP[key] for key in ('vpn', 'require', 'shell', 'ui', 'tap'))
ERROR = 'Список приложений изменился. Отключите VPN и заново выберите приложения.'
HINT = 'Проверьте выбор приложений в настройках после отключения VPN.'
INVALID = ('Не удалось проверить сохранённый выбор. Возможно, приложение изменилось или удалено. '
           'Обновите список или укажите приложения заново.')
START = 'am start -W -n app.velum/.MainActivity'


def reject_missing(server, stream, uid):
    APP['check_guest'](uid)
    ui('VPN выключен', 'Подключить VPN', SIGNED.NAME)
    require(not LAB['tunnels'](), 'Unexpected TUN before probe removal')
    result = LAB['adb']('uninstall', 'app.velum.scopelab', timeout=45)
    require(result.splitlines() == [b'Success'], 'Scope Lab removal not confirmed')
    # This guard requires Velum alone, no TUN and no registered VPN.
    SIGNED.UPGRADE['guard'](installed=True)
    before = len(server.hits)
    tap(ui('Подключить VPN', 'VPN выключен', SIGNED.NAME, unique=True))
    ui('Ошибка подключения', HINT, 'Подключить VPN', ERROR)
    SIGNED.UPGRADE['guard'](installed=True)
    require(not SCOPE['boundary'](stream), 'Direct fixture SYN during rejected connection')
    ui('Ошибка подключения', HINT, 'Подключить VPN')
    SIGNED.UPGRADE['guard'](installed=True)
    require(len(server.hits) == before, 'Unexpected SOCKS fixture traffic during rejection')
    print('PASS missing excluded package, explicit scope error, no TUN or VPN network', flush=True)


def repair():
    tap(ui('Настройки', 'Подключить VPN', unique=True))
    tap(ui('Приложения VPN', unique=True))
    save = ui('Сохранить', INVALID, unique=True)
    require(save.get('enabled') == 'false', 'Invalid policy can be saved without a new choice')
    tap(SCOPE['control']('Кто использует VPN'))
    tap(SCOPE['control'](SCOPE['ALL']))
    tap(ui('Сохранить', unique=True))
    tap(ui('Приложения VPN', 'Настройки', unique=True))
    SCOPE['control'](SCOPE['ALL'])
    shell('input keyevent BACK')
    tap(ui('VPN', 'Приложения VPN', unique=True))
    # The previous scope error hides the profile name until a successful connection.
    ui('Подключить VPN', unique=True)
    SIGNED.UPGRADE['guard'](installed=True)
    print('PASS invalid saved selection, explicitly saved and reopened All apps', flush=True)


def traffic(server, uid, *, excluded):
    # Fresh shell responses bracket the probe in the capture even when its
    # UID is outside the tunnel. A shell-only success cannot pass this test.
    def control(address):
        server.nonce = secrets.token_hex(16).encode()
        vpn.http(address, server.nonce)
        return server.nonce

    offset = len(server.hits)
    start = control(vpn.IPV4)
    server.nonce = secrets.token_hex(16).encode()
    ports = SCOPE['probe'].check(server.nonce.decode(), 'deny' if excluded else 'allow',
                                 expected_uid=uid)
    shell(START, timeout=45)
    LAB['active'](SIGNED.NAME)
    end = control(vpn.IPV6)
    expected = [vpn.IPV4, *([] if excluded else SCOPE['BOTH']), vpn.IPV6]
    require(server.hits[offset:] == expected, 'Unexpected IPv4/IPv6 SOCKS probe traffic')
    return ports, (start, end)


def exercise(server, stream, probe, strict):
    uid = APP['install_probe'](probe)
    SCOPE['boundary'](stream)
    with APP['session']('initial', uid):
        _, controls = traffic(server, uid, excluded=False)
    require(not SCOPE['boundary'](stream, controls=controls), 'Initial direct fixture SYN')
    with APP['session']('excluded', uid):
        ports, controls = traffic(server, uid, excluded=True)
    direct = SCOPE['boundary'](stream, controls=controls)
    require((4, ports[0]) in direct and direct <= {(4, ports[0]), (6, ports[1])},
            'Missing or unexpected direct SYN from excluded app')
    require(not strict or (6, ports[1]) in direct, 'Missing excluded IPv6 SYN')
    require(len(server.hits) == 6, 'Unexpected late fixture traffic')
    print('PASS saved exclusion, direct SYN for IPv4' + ('+IPv6' if strict else ''), flush=True)

    reject_missing(server, stream, uid)
    repair()
    # Do not let a reinstall repair the policy implicitly. Re-read the new
    # UID only after saving All while the old package is still absent.
    restored = APP['install_probe'](probe)
    APP['check_guest'](restored)
    tap(ui('Подключить VPN', unique=True))
    LAB['active'](SIGNED.NAME)
    try:
        identity, before = SIGNED.ROUTES['connection']()
        _, controls = traffic(server, restored, excluded=False)
        current, after = SIGNED.ROUTES['connection']()
        require(current == identity and all(a > b for a, b in zip(after, before, strict=True)),
                'VPN changed or TUN counters did not advance in both directions')
    finally:
        shell(START, timeout=45)
        tap(ui('Отключить VPN', SIGNED.NAME, unique=True))
        ui('VPN выключен', 'Подключить VPN')
        APP['check_guest'](restored)
    require(not SCOPE['boundary'](stream, controls=controls), 'Direct fixture SYN after recovery')
    require(len(server.hits) == 10, 'Unexpected late SOCKS traffic after recovery')


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=True)
    apk, code = SIGNED.SIGNED['candidate'](args)
    probe = args.scope_apk.resolve(strict=True)
    with SCOPE['capture'](args.pcap) as (server, stream):
        SIGNED.UPGRADE['install'](apk, code, replace=False)
        shell(START, timeout=45)
        tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
        SIGNED.SUB['import_file'](data=b'socks5://10.0.2.2:19080#VelumLab', first=SIGNED.NAME,
                                  preview='Ссылки · новых профилей — 1 из 1')
        SIGNED.configure_dns()
        SIGNED.UPGRADE['guard'](installed=True)
        exercise(server, stream, probe, args.require_ipv6_direct)
    print(f'PASS signed versionCode={code} restored IPv4+IPv6 via SOCKS5, disconnected', flush=True)


if __name__ == '__main__':
    parser = SIGNED.SIGNED['SIGNED']['signed_parser'](__doc__)
    parser.add_argument('--scope-apk', required=True, type=Path)
    parser.add_argument('--pcap', required=True, type=Path)
    parser.add_argument('--require-ipv6-direct', action='store_true',
                        help='also require a direct IPv6 SYN from the excluded UID')
    signal.signal(signal.SIGTERM, vpn.interrupt)
    try:
        run(parser.parse_args())
    except (vpn.Failure, LAB['Failure'], SIGNED.SIGNED['LAB']['Failure'],
            SIGNED.ROUTES['LAB']['Failure'], PREP['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, capture and APK inputs.\n')
