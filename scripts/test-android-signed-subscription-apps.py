#!/usr/bin/env python3
"""Exercise per-subscription Android UID routing on signed preview.10+.

Use the fresh isolated English AOSP 34 x86_64 VelumLab, live pcap and trusted
Scope Lab APK of test-android-signed-app-scope.py. Discard guest and capture
on every exit. The two offline subscriptions share one loopback-only SOCKS5
server. Their suggested rules require explicit in-app approval.
"""
import json
from pathlib import Path
import re
import runpy
import secrets
import signal
import subprocess
import zipfile
import zlib


HERE = Path(__file__).resolve().parent
MODES = runpy.run_path(str(HERE / 'test-android-signed-app-modes.py'))
APP, SIGNED_VPN, PREP, LAB, SCOPE = (MODES[k] for k in ('APP', 'SIGNED_VPN', 'PREP', 'LAB', 'SCOPE'))
vpn, require, shell, ui, tap = (MODES[k] for k in ('vpn', 'require', 'shell', 'ui', 'tap'))
SUB = SIGNED_VPN.SUB
GAME, CONTROL = SIGNED_VPN.NAME, 'VelumControl'
INHERIT, DIRECT, ONLY = 'Обход', 'Напрямую', 'Выбранные'
APPS = 'Приложения для этой подписки'
RULES = 'Правила подписки'


def backup():
    # Portable backups must carry neither consent nor Android app identities.
    policy = dict(name='Xray', routeMode='rules', rules=[
        dict(type='protocol', value=transport, action='proxy') for transport in ('tcp', 'udp')
    ])
    sources = []
    profiles = []
    for key, name in [('games', GAME), ('control', CONTROL)]:
        sources.append(dict(id=key, title=key, url=f'https://{key}.invalid/lab',
                            autoUpdate=False, suggestedRouting=policy))
        profiles.append(dict(subscriptionId=key, uri=f'socks5://10.0.2.2:19080#{name}'))
    return json.dumps(dict(format='velum-backup', version=2, selected=0, settings=dict(dns=SIGNED_VPN.DNS),
                           profiles=profiles, subscriptions=sources)).encode()


def reveal(label):
    # Flutter ListTiles can merge the title and subtitle. Restrict each
    # gesture to the current app's largest visible scrollable container.
    swipes = 0
    for nodes in SUB['app_screens']():
        matches = [node for node in nodes if label in SUB['label_lines'](node)]
        if matches:
            require(len(matches) == 1, 'Ambiguous subscription action')
            return matches[0]
        if swipes >= 7:
            break
        regions = [tuple(map(int, re.findall(r'\d+', node.get('bounds', ''))))
                   for node in nodes if node.get('scrollable') == 'true']
        regions = [(b - t, (l + r) // 2, t, b) for l, t, r, b in regions if b - t >= 240]
        if regions:
            height, x, top, bottom = max(regions)
            shell(f'input swipe {x} {bottom - height // 4} {x} {top + height // 4} 450')
            swipes += 1
    raise LAB['Failure']('Cannot reveal ' + label)


def restore_fixture():
    SIGNED_VPN.UPGRADE['guard'](installed=True)
    name = f'vl-{secrets.token_hex(6)}.json'
    path = '/sdcard/Download/' + name
    shell(f'umask 077; set -C; : > {path}')
    try:
        shell(f'cat >> {path}', data=backup())
        shell('am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE '
              f'-d file://{path} >/dev/null')
        tap(ui('Настройки', 'Добавить сервер', unique=True, timeout=90))
        tap(reveal('Резервная копия'))
        tap(ui('Восстановить из файла', 'Резервная копия', unique=True))
        SUB['pick_file'](name)
        tap(ui('Восстановить', 'Восстановить данные?', unique=True))
        ui('Резервная копия восстановлена', timeout=60)
        shell('input keyevent BACK')
        tap(ui('VPN', unique=True, timeout=60))
        ui(GAME, 'Подключить VPN', timeout=60)
    finally:
        SIGNED_VPN.UPGRADE['guard'](installed=True)
        shell(f'rm -f {path} && test ! -e {path}')


def choose(current, target):
    tap(ui(current, 'Подключить VPN', unique=True))
    ui('Выбор сервера')
    tap(SUB['control']())
    shell(f'input text {target} && input keyevent ENTER')
    tap(SUB['control'](target))
    ui(target, 'Подключить VPN', unique=True)


def open_review(name):
    tap(ui('Настройки', name, 'Подключить VPN', unique=True))
    tap(reveal(RULES))
    ui('Закрыть', RULES, unique=True)


def approve(name):
    open_review(name)
    action = reveal('Принять правила')
    require(action.get('enabled') == 'true', 'Fixture proposal unavailable')
    tap(action)
    SUB['control'](RULES, 'Сохранены правила подписки')
    tap(ui('VPN', unique=True))
    ui('Подключить VPN', name)


def picker(mode):
    open_review(GAME)
    row = reveal(APPS)
    summary = {INHERIT: 'Обход · общий выбор приложений Android',
               DIRECT: 'Напрямую · вне VPN 1', ONLY: 'Выбранные · через VPN 1'}[mode]
    require(summary in SUB['label_lines'](row), 'Unexpected saved subscription mode')
    tap(row)
    ui('Приложения подписки')
    SCOPE['control'](mode)


def save(previous, mode, uid):
    picker(previous)
    tap(SCOPE['control'](previous))
    tap(SCOPE['control'](mode))
    if mode != INHERIT:
        row = SCOPE['find_probe']()
        require(row.get('checked') == 'false', 'Stale package choice in new mode')
        tap(row)
        SCOPE['control']('Выбрано 1 из 128')
    tap(ui('Сохранить', unique=True))
    tap(ui('Согласен, применить', f'Применить режим «{mode}»?', unique=True))
    SUB['control'](RULES, 'Сохранены правила подписки')
    MODES['restart'](uid)
    picker(mode)
    if mode != INHERIT:
        require(SCOPE['find_probe']().get('checked') == 'true', 'Package lost after restart')
        SCOPE['control']('Выбрано 1 из 128')
    shell('input keyevent BACK')
    tap(ui('VPN', 'Настройки', unique=True))
    ui(GAME, 'Подключить VPN')


def verify_control(server, stream, uid):
    # Keep the first source's exclusion committed across this connection.
    choose(GAME, CONTROL)
    before = len(server.hits)
    with MODES['connected'](uid, CONTROL):
        controls = []
        for address in SCOPE['BOTH']:
            server.nonce = secrets.token_hex(16).encode()
            controls.append(server.nonce)
            vpn.http(address, server.nonce)
            if address == vpn.IPV4:
                server.nonce = secrets.token_hex(16).encode()
                SCOPE['probe'].check(server.nonce.decode(), 'allow', expected_uid=uid)
                shell(MODES['START'], timeout=45)
                LAB['active'](CONTROL)
    require(not SCOPE['boundary'](stream, controls=controls), 'Direct SYN on unrelated subscription')
    require(server.hits[before:] == [vpn.IPV4, *SCOPE['BOTH'], vpn.IPV6],
            'Unexpected traffic after unrelated subscription disconnect')
    choose(CONTROL, GAME)
    MODES['restart'](uid)
    print('PASS second subscription still tunnels the same UID over IPv4+IPv6', flush=True)


def exercise(server, stream, uid, strict):
    def session(phase, expected_uid):
        if phase == 'initial':
            return APP['session'](phase, expected_uid)
        if phase == 'excluded':
            save(INHERIT, DIRECT, expected_uid)
        else:
            save(DIRECT, INHERIT, expected_uid)
        return MODES['connected'](expected_uid)

    SCOPE['exercise'](server, stream, uid, session=session, require_ipv6_direct=strict)
    save(INHERIT, DIRECT, uid)
    verify_control(server, stream, uid)
    offset = len(server.hits)
    save(DIRECT, ONLY, uid)
    MODES['only_selected'](server, stream, uid, strict)
    save(ONLY, INHERIT, uid)
    require(not SCOPE['boundary'](stream), 'Late direct traffic during cleanup')
    require(server.hits[offset:] == SCOPE['BOTH'] * 2, 'Late SOCKS traffic during cleanup')


def run(args):
    require(args.disposable, 'Requires --disposable')
    require(args.preview >= 10, 'Requires preview.10 or later')
    PREP['guard'](disposable_local=True)
    apk, code = SIGNED_VPN.SIGNED['candidate'](args)
    probe = args.scope_apk.resolve(strict=True)
    with SCOPE['capture'](args.pcap) as (server, stream):
        SIGNED_VPN.UPGRADE['install'](apk, code, replace=False)
        shell('am start -W -n app.velum/.MainActivity', timeout=45)
        restore_fixture()
        approve(GAME)
        choose(GAME, CONTROL)
        approve(CONTROL)
        choose(CONTROL, GAME)
        SIGNED_VPN.UPGRADE['guard'](installed=True)
        uid = APP['install_probe'](probe)
        APP['check_guest'](uid)
        exercise(server, stream, uid, args.require_ipv6_direct)
    print(f'PASS signed versionCode={code} subscription app modes, disconnected', flush=True)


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
