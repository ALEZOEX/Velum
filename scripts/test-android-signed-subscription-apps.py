#!/usr/bin/env python3
"""Exercise per-subscription Android UID routing on signed preview.10+.

Use the fresh isolated English AOSP 34 x86_64 VelumLab, live pcap and trusted
Scope Lab APK of test-android-signed-app-scope.py. Discard guest and capture
on every exit. The two offline subscriptions share one loopback-only SOCKS5
server. Their suggested rules require explicit in-app approval.
"""
from functools import partial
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


def reveal(label, *, full_row=False):
    # Flutter ListTiles can merge the title and subtitle. Restrict each
    # gesture to the current app's largest visible scrollable container.
    swipes = 0
    for nodes in SUB['app_screens']():
        matches = [node for node in nodes if label in SUB['label_lines'](node)]
        if matches:
            require(len(matches) == 1, 'Ambiguous subscription action')
            if not full_row:
                return matches[0]
        regions = [tuple(map(int, re.findall(r'\d+', node.get('bounds', ''))))
                   for node in nodes if node.get('scrollable') == 'true']
        regions = [(b - t, (l + r) // 2, t, b) for l, t, r, b in regions if b - t >= 240]
        if matches:
            # UiAutomator can already report a title at the lower edge,
            # even though its measurement is still below the viewport.
            bounds = re.fullmatch(r'\[\d+,\d+\]\[\d+,(\d+)\]', matches[0].get('bounds', ''))
            require(bounds is not None, 'Missing subscription row bounds')
            if not regions or int(bounds[1]) < max(regions)[3]:
                return matches[0]
        if swipes >= 7:
            break
        if regions:
            height, x, top, bottom = max(regions)
            shell(f'input swipe {x} {bottom - height // 4} {x} {top + height // 4} 450')
            swipes += 1
    raise LAB['Failure']('Cannot reveal ' + label)


def restore_fixture(*, data=None, first=GAME):
    """Import one synthetic backup into this fresh, guarded guest."""
    SIGNED_VPN.UPGRADE['guard'](installed=True)
    name = f'vl-{secrets.token_hex(6)}.json'
    path = '/sdcard/Download/' + name
    shell(f'umask 077; set -C; : > {path}')
    try:
        shell(f'cat >> {path}', data=backup() if data is None else data)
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
        ui(first, 'Подключить VPN', timeout=60)
    finally:
        SIGNED_VPN.UPGRADE['guard'](installed=True)
        shell(f'rm -f {path} && test ! -e {path}')


def choose(current, target):
    tap(ui(current, 'Подключить VPN', unique=True))
    ui('Выбор сервера')
    tap(SUB['control']())
    shell(f'input text {target} && input keyevent ENTER')
    # The search field itself also contains the exact target name.
    tap(SUB['control'](target, 'SOCKS5'))
    ui(target, 'Подключить VPN', unique=True)


def open_review(name, *, home_routes=False):
    if home_routes:
        tap(ui('Маршруты', name, 'Подключить VPN', unique=True))
        tap(reveal(RULES))
        ui('Закрыть', RULES, {GAME: 'games', CONTROL: 'control'}[name], unique=True)
        return
    tap(ui('Настройки', name, 'Подключить VPN', unique=True))
    tap(reveal(RULES))
    ui('Закрыть', RULES, unique=True)


def return_home(home_routes):
    if home_routes:
        SUB['control'](RULES)
        shell('input keyevent BACK')
    else:
        tap(ui('VPN', 'Настройки', unique=True))


def approve(name, *, home_routes=False):
    open_review(name, home_routes=home_routes)
    action = reveal('Принять правила')
    require(action.get('enabled') == 'true', 'Fixture proposal unavailable')
    tap(action)
    SUB['control'](RULES, 'Сохранены правила подписки')
    if home_routes:
        return_home(True)
    else:
        tap(ui('VPN', unique=True))
    ui('Подключить VPN', name)


def check_summary(mode):
    row = reveal(APPS, full_row=True)
    summary = {INHERIT: 'Обход · общий выбор приложений Android',
               DIRECT: 'Напрямую · вне VPN 1', ONLY: 'Выбранные · через VPN 1'}[mode]
    require(summary in SUB['label_lines'](row), 'Unexpected saved subscription mode')
    return row


def picker(mode, *, home_routes=False):
    open_review(GAME, home_routes=home_routes)
    tap(check_summary(mode))
    ui('Приложения подписки')
    SCOPE['control'](mode)


def save(previous, mode, uid, *, home_routes=False):
    picker(previous, home_routes=home_routes)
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
    picker(mode, home_routes=home_routes)
    if mode != INHERIT:
        require(SCOPE['find_probe']().get('checked') == 'true', 'Package lost after restart')
        SCOPE['control']('Выбрано 1 из 128')
    shell('input keyevent BACK')
    # Leaving the picker without saving keeps the review dialog open.
    tap(ui('Закрыть', unique=True))
    return_home(home_routes)
    ui(GAME, 'Подключить VPN')


def verify_inherited(server, stream, uid, name):
    before = len(server.hits)
    with MODES['connected'](uid, name):
        controls = []
        for address in SCOPE['BOTH']:
            server.nonce = secrets.token_hex(16).encode()
            controls.append(server.nonce)
            vpn.http(address, server.nonce)
            if address == vpn.IPV4:
                server.nonce = secrets.token_hex(16).encode()
                SCOPE['probe'].check(server.nonce.decode(), 'allow', expected_uid=uid)
                shell(MODES['START'], timeout=45)
                LAB['active'](name)
    require(not SCOPE['boundary'](stream, controls=controls), 'Direct SYN in inherited mode')
    require(server.hits[before:] == [vpn.IPV4, *SCOPE['BOTH'], vpn.IPV6],
            'Unexpected traffic after inherited mode disconnect')


def verify_control(server, stream, uid, *, home_routes=False):
    choose(GAME, CONTROL)
    # The shared restart helper always expects GAME. Check the home screen
    # and the selected subscription's review before opening any server list.
    APP['check_guest'](uid)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'Velum did not stop')
    shell(MODES['START'], timeout=45)
    ui(CONTROL, 'Подключить VPN', unique=True, timeout=90)
    APP['check_guest'](uid)
    open_review(CONTROL, home_routes=home_routes)
    ui('control', 'Выбрана одобренная вами версия', RULES, unique=True)
    check_summary(INHERIT)
    tap(ui('Закрыть', unique=True))
    return_home(home_routes)
    ui(CONTROL, 'Подключить VPN', unique=True)
    verify_inherited(server, stream, uid, CONTROL)
    choose(CONTROL, GAME)
    MODES['restart'](uid)
    print('PASS second subscription still tunnels the same UID over IPv4+IPv6', flush=True)


def exercise(server, stream, uid, strict, *, transfer=False, home_routes=False):
    change = partial(save, home_routes=home_routes)

    def session(phase, expected_uid):
        if phase == 'initial':
            return APP['session'](phase, expected_uid)
        if phase == 'excluded':
            change(INHERIT, DIRECT, expected_uid)
        else:
            change(DIRECT, INHERIT, expected_uid)
        return MODES['connected'](expected_uid)

    SCOPE['exercise'](server, stream, uid, session=session, require_ipv6_direct=strict)
    change(INHERIT, DIRECT, uid)
    verify_control(server, stream, uid, home_routes=home_routes)
    if transfer:
        MODES['verify_delivery'](server, stream, uid, app_direct=True)
    offset = len(server.hits)
    change(DIRECT, ONLY, uid)
    MODES['only_selected'](server, stream, uid, strict)
    if transfer:
        require(server.hits[offset:] == SCOPE['BOTH'] * 2, 'Late SOCKS traffic before delivery')
        MODES['verify_delivery'](server, stream, uid, app_direct=False)
    change(ONLY, INHERIT, uid)
    expected = SCOPE['BOTH'] * (4 if transfer else 2) + [vpn.IPV4, *SCOPE['BOTH'], vpn.IPV6]
    verify_inherited(server, stream, uid, GAME)
    require(not SCOPE['boundary'](stream), 'Late direct traffic during cleanup')
    require(server.hits[offset:] == expected, 'Late SOCKS traffic during cleanup')


def run(args):
    require(args.disposable, 'Requires --disposable')
    require(args.preview >= 10, 'Requires preview.10 or later')
    apk, code = MODES['guarded_input'](args)
    probe = args.scope_apk.resolve(strict=True)
    with SCOPE['capture'](args.pcap) as (server, stream):
        SIGNED_VPN.UPGRADE['install'](apk, code, replace=False)
        shell('am start -W -n app.velum/.MainActivity', timeout=45)
        restore_fixture()
        approve(GAME, home_routes=args.home_routes)
        choose(GAME, CONTROL)
        approve(CONTROL, home_routes=args.home_routes)
        choose(CONTROL, GAME)
        SIGNED_VPN.UPGRADE['guard'](installed=True)
        uid = APP['install_probe'](probe)
        APP['check_guest'](uid)
        exercise(server, stream, uid, args.require_ipv6_direct, transfer=args.direct_transfer,
                 home_routes=args.home_routes)
    print(f'PASS signed versionCode={code} subscription app modes, disconnected', flush=True)


if __name__ == '__main__':
    parser = MODES['app_parser'](__doc__)
    parser.add_argument('--home-routes', action='store_true',
                        help='Open subscription rules via the Android Home Маршруты button')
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
