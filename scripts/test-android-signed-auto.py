#!/usr/bin/env python3
"""Exercise the named provider Auto row on signed Android preview.10.

Run python3 -IB scripts/test-android-signed-auto.py --disposable --previous
preview9.apk --apk preview10.apk --preview 10 --official in a fresh English
AOSP 34 x86_64 VelumLab as in test-android-prepare-ci.py. Use --hosted only
inside the isolated dispatch job. Keep host loopback ports 19080/19081 and
guest loopback port 19080 free. Only preview.10 is installed. Discard the AVD
on any exit. The local SOCKS5 responder never forwards requests.
"""
import hashlib
import json
from pathlib import Path
import re
import runpy
import secrets
import select
import signal
import socket
import subprocess
import threading
import zipfile
import zlib


APPS = runpy.run_path(str(Path(__file__).with_name('test-android-signed-subscription-apps.py')))
VPN, PREP, LAB, SUB = (APPS[key] for key in ('SIGNED_VPN', 'PREP', 'LAB', 'SUB'))
UPGRADE, SIGNED, ROUTES = VPN.UPGRADE, VPN.SIGNED, VPN.ROUTES
require, shell, ui, tap = (APPS[key] for key in ('require', 'shell', 'ui', 'tap'))
peer = APPS['SCOPE']['peer']
GROUP = 'Название | Авто'
DETAILS = 'Разовый выбор в группе Auto провайдера'
OUTSIDE, CLOSED, WINNER = 'VelumOutside', 'VelumClosed', VPN.NAME
POWER, OFF = 'Подключить VPN', 'VPN выключен'
RESULT = re.compile(r'Выбран лучший · TCP · (<1|[1-9][0-9]{0,3}) мс')
OTHER_PORT = 19081


def backup():
    # The current server is reachable but outside Auto. One Auto member
    # targets closed *guest* loopback, the other the emulator's host alias.
    links = [f'socks5://10.0.2.2:{OTHER_PORT}#{OUTSIDE}',
             f'socks5://127.0.0.1:19080#{CLOSED}',
             f'socks5://10.0.2.2:19080#{WINNER}']
    members = [hashlib.sha256(link.partition('#')[0].encode()).hexdigest() for link in links[1:]]
    # Deliberately different from the title used for fallback Auto labels.
    sub = dict(id='lab', title='VelumFeed', url='https://lab.invalid/feed', autoUpdate=False,
               autoTitle=GROUP, autoTransports=members)
    profiles = [dict(subscriptionId=sub['id'], uri=link) for link in links]
    return json.dumps(dict(format='velum-backup', version=2, selected=0, settings=dict(dns=VPN.DNS),
                           profiles=profiles, subscriptions=[sub])).encode()


def restore():
    UPGRADE['guard'](installed=True)
    name = f'vl-{secrets.token_hex(6)}.json'
    path = '/sdcard/Download/' + name
    shell(f'umask 077; set -C; : > {path}')
    try:
        shell(f'cat >> {path}', data=backup())
        shell('am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE '
              f'-d file://{path} >/dev/null')
        tap(ui('Настройки', 'Добавить сервер', unique=True, timeout=90))
        tap(APPS['reveal']('Резервная копия'))
        tap(ui('Восстановить из файла', 'Резервная копия', unique=True))
        SUB['pick_file'](name)
        tap(ui('Восстановить', 'Восстановить данные?', unique=True))
        ui('Резервная копия восстановлена', timeout=60)
        shell('input keyevent BACK')
        tap(ui('VPN', unique=True, timeout=60))
    finally:
        UPGRADE['guard'](installed=True)
        shell(f'rm -f {path} && test ! -e {path}')


def home(selected, *, measured=False):
    # Other visible profiles have numbered labels. Require the exact title,
    # transport and host on the same tile, not three unrelated matches.
    for nodes in SUB['app_screens'](timeout=60):
        labels = [LAB['label'](node) for node in nodes]
        require('Отключить VPN' not in labels, 'Unexpected active VPN on Home')
        if any(labels.count(label) != 1 for label in (selected, GROUP, POWER, OFF)):
            continue
        card = nodes[labels.index(selected)]
        group = nodes[labels.index(GROUP)]
        if (not {'SOCKS5', '10.0.2.2'} <= set(SUB['label_lines'](card))
                or DETAILS not in SUB['label_lines'](group)):
            continue
        lines = [line for node in nodes for line in SUB['label_lines'](node)]
        if measured:
            matches = [m[1] for line in lines if (m := RESULT.fullmatch(line))]
            if len(matches) != 1 or (matches[0] != '<1' and int(matches[0]) > 3000):
                continue
        else:
            require(not any('Последний замер TCP' in line or line.startswith(('Выбран лучший', 'Пинг TCP ·'))
                            for line in lines), 'Unexpected saved or premature TCP result')
        require(group.get('enabled') == group.get('clickable') == 'true', 'Auto row unavailable')
        return group
    raise LAB['Failure']('Missing selected SOCKS5 card, named Auto row or TCP result on idle Home')


def failed_member():
    # A narrow layout appends the measurement to the transport. Wider
    # screens expose the latency as a separate accessibility node.
    title = f'№2 · {CLOSED}'
    APPS['reveal'](title)
    failure = 'Последний замер TCP · нет соединения'
    for nodes in SUB['app_screens']():
        rows = [node for node in nodes if LAB['label'](node) == title]
        failures = [node for node in nodes if any(line in (failure, 'SOCKS5 · ' + failure)
                    for line in SUB['label_lines'](node))]
        if len(rows) == len(failures) == 1:
            if rows[0] is failures[0]:
                return
            # The side latency is a separate node. Its centre must lie
            # within the vertical extent of the closed server's row.
            bounds = re.fullmatch(r'\[\d+,(\d+)\]\[\d+,(\d+)\]', rows[0].get('bounds', ''))
            if bounds and int(bounds[1]) <= LAB['control_center'](failures[0])[1] < int(bounds[2]):
                return
    raise LAB['Failure']('No failed TCP measurement for the closed group member')


def idle():
    require(not LAB['tunnels']() and 'VPN' not in LAB['uplinks'](), 'Unexpected VPN during Auto')


def quiet(*listeners):
    require(not select.select(listeners, [], [], 0)[0], 'Unexpected connection to a fixture endpoint')


def choose(server, outside):
    print('STEP verify initial selection and open named Auto group', flush=True)
    row = home(OUTSIDE)
    UPGRADE['guard'](installed=True)
    quiet(server, outside)
    tap(row)
    button = ui('Только TCP', 'Серверов в группе Auto провайдера · 2',
                'Выберем сервер без запуска VPN.', 'Проверить через серверы', unique=True)
    idle()
    quiet(server, outside)
    print('STEP start TCP-only measurement', flush=True)
    tap(button)
    require(select.select([server, outside], [], [], 5)[0] == [server],
            'Missing Auto connection or attempted out-of-group connection')
    idle()
    server.socket.settimeout(4)
    connection, address = server.get_request()
    with connection:
        server.socket.settimeout(None)
        connection.settimeout(4)
        require(address[0] == peer.HOST and connection.recv(1) == b'', 'Unexpected TCP probe payload or peer')
    print('STEP verify winner and failed group member', flush=True)
    home(WINNER, measured=True)
    failed_member()
    UPGRADE['guard'](installed=True)
    quiet(server, outside)
    print('PASS named Auto, two members, one empty TCP probe, selected VelumLab without VPN', flush=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'Velum did not stop')
    UPGRADE['launch'](WINNER)
    home(WINNER)
    UPGRADE['guard'](installed=True)
    quiet(server, outside)
    print('PASS cold restart preserved selection and cleared latency', flush=True)


def traffic(server):
    tap(ui(POWER, WINNER, OFF, unique=True))
    system, confirm = PREP['system_ui'], PREP['confirm']
    confirm(system('com.android.vpndialogs', 'Connection request', 'CANCEL',
                   resource='android:id/button1'), 'OK')
    confirm(system('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                   resource=':id/permission_allow_button'), 'Allow')
    LAB['active'](WINNER)
    try:
        identity, before = ROUTES['connection']()
        LAB['http'](peer.IPV4, server.nonce)
        current, after = ROUTES['connection']()
        require(current == identity and all(a > b for a, b in zip(after, before, strict=True)),
                'VPN changed or TUN counters did not advance in both directions')
    finally:
        tap(ui('Отключить VPN', WINNER, unique=True))
        ui(OFF, POWER)
        LAB['expect_tunnels'](0)
        UPGRADE['guard'](installed=True)


def run(args):
    require(args.disposable and args.official and args.preview == 10,
            'Requires --disposable --preview 10 --official')
    PREP['guard'](disposable_local=not args.hosted)
    apk, code = SIGNED['candidate'](args)
    require(peer.isolated(), 'Expected private loopback')
    # Leave both accept queues observable until the explicit VPN phase.
    with socket.create_server((peer.HOST, OTHER_PORT)) as outside, \
            peer.Server(peer.SOCKS, APPS['SCOPE']['Observer']) as server:
        UPGRADE['install'](apk, code, replace=False)
        shell('am start -W -n app.velum/.MainActivity', timeout=45)
        print('STEP restore portable backup through Downloads', flush=True)
        restore()
        choose(server, outside)
        server.nonce = secrets.token_hex(16).encode()
        server.hits = []
        thread = threading.Thread(target=server.serve_forever, args=(.1,))
        thread.start()
        try:
            traffic(server)
        finally:
            server.shutdown()
            thread.join()
        quiet(outside)
        require(server.hits == [peer.IPV4], 'Unexpected SOCKS5 destinations')
    print(f'PASS signed versionCode={code} Auto winner carried IPv4/TCP, disconnected', flush=True)


def parser():
    cli = SIGNED['SIGNED']['signed_parser'](__doc__, allow_official=True)
    cli.add_argument('--hosted', action='store_true', help='Require hosted isolation')
    return cli


if __name__ == '__main__':
    cli = parser()
    signal.signal(signal.SIGTERM, APPS['vpn'].interrupt)
    try:
        run(cli.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], ROUTES['LAB']['Failure'],
            PREP['LAB']['Failure'], PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        cli.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        cli.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
