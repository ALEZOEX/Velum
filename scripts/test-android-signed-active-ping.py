#!/usr/bin/env python3
"""Check manual TCP ping during a signed Android VPN session.

Run python3 -IB scripts/test-android-signed-active-ping.py --disposable
--previous alpha5.apk --preview 5 --apk candidate.apk with trusted x86_64
release splits in a fresh English AOSP 34 VelumLab (test-android-prepare-ci.py).
The private lab must also have 192.0.2.37/32 on lo. Never add it on the host.
Only the candidate is installed. Discard the AVD on any exit.
"""
from contextlib import contextmanager
from pathlib import Path
import re
import runpy
import secrets
import subprocess
import threading
import zipfile
import zlib


VPN = runpy.run_path(str(Path(__file__).with_name('test-android-signed-vpn.py')))
SIGNED, SUB, UPGRADE = VPN['SIGNED'], VPN['SUB'], VPN['UPGRADE']
LAB, PREP, ROUTES = VPN['LAB'], VPN['PREP'], VPN['ROUTES']
require, shell, ui, tap = VPN['require'], VPN['shell'], VPN['ui'], VPN['tap']
peer = VPN['PEER']['peer']
HOST = PREP['PEER']['ACTIVE_PING_HOST']
NAME = VPN['NAME']
STOP = 'Отключить VPN'
ACTIVE = 'Туннель запущен'


class PingPeer(peer.Peer):
    """Serve one synthetic SOCKS destination. Never connect or forward."""
    timeout = 5

    def handle(self):
        if not peer.isolated() or self.client_address[0] not in (HOST, peer.HOST):
            return
        try:
            first = self.rfile.read(1)
            if first == b'':
                self.server.record('empty')
                return
            if first != b'\x05':
                return
            count = peer.take(self.rfile, 1)[0]
            if 0 not in peer.take(self.rfile, count):
                return
            self.wfile.write(b'\x05\0')
            if peer.take(self.rfile, 3) != b'\x05\x01\0':
                self.reply(7)
                return
            target = VPN['PEER']['destination'](self.rfile)
            if target == self.server.server_address:
                self.server.record('recursive')
            if target != (peer.IPV4, peer.HTTP_PORT):
                self.reply(2)
                return
            self.reply(0)
            self.http(peer.IPV4)
        except (ValueError, EOFError, OSError):
            return


class PingServer(peer.Server):
    daemon_threads = False

    def __init__(self):
        require(peer.isolated(), 'Expected private loopback')
        self.nonce = secrets.token_hex(16).encode()
        self.lock = threading.Lock()
        self.events = []
        self.arrived = threading.Event()
        super().__init__((HOST, 0), PingPeer)

    def record(self, event):
        with self.lock:
            self.events.append(event)
            self.arrived.set()

    def expect(self, events):
        with self.lock:
            require(self.events == events, 'Unexpected direct or recursive endpoint connection')


@contextmanager
def local_peer():
    with PingServer() as server:
        thread = threading.Thread(target=server.serve_forever, args=(.1,))
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join()


def ping_result():
    # Only report recognized UI states, never arbitrary profile text.
    states = {
        'Измеряем TCP до сервера…': 'pending',
        'Не удалось измерить TCP до сервера': 'failed',
        'Пинг TCP недоступен для этого подключения': 'unsupported',
        'Автоподбор доступен при выключенном VPN': 'idle',
    }
    observed = set()
    for nodes in SUB['app_screens']():
        lines = [line for node in nodes for line in SUB['label_lines'](node)]
        active = {NAME, STOP, ACTIVE} <= set(lines)
        if active:
            observed.add('active-card')
        for line in lines:
            if line in states:
                observed.add(states[line])
            match = re.fullmatch(r'Пинг TCP · ([1-9][0-9]{0,3}) мс', line)
            if match and int(match[1]) <= 2500:
                if active:
                    return int(match[1])
                observed.add('latency-without-card')
    raise LAB['Failure']('Missing valid manual TCP latency on the active home card. '
                         f'Observed {sorted(observed)}')


def measure(server):
    identity, before = ROUTES['connection']()
    LAB['http'](peer.IPV4, server.nonce)
    button = ui('Пинг', NAME, STOP, ACTIVE, 'Автоподбор доступен при выключенном VPN', unique=True)
    server.expect([])
    tap(button)
    try:
        elapsed = ping_result()
    except LAB['Failure'] as error:
        with server.lock:
            counts = {event: server.events.count(event) for event in ('empty', 'recursive')}
        raise LAB['Failure'](f'{error}. Peer events {counts}') from error
    require(server.arrived.wait(4), 'No direct connection to TCP peer')
    server.expect(['empty'])
    LAB['active'](NAME)
    LAB['http'](peer.IPV4, server.nonce)
    current, after = ROUTES['connection']()
    require(identity == current and all(a > b for a, b in zip(after, before, strict=True)),
            'VPN changed or TUN counters did not advance')
    return elapsed


def exercise(server):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    uri = f'socks5://{HOST}:{server.server_address[1]}#{NAME}'
    SUB['import_file'](data=uri.encode(), first=NAME, preview='Ссылки · новых профилей — 1 из 1')
    UPGRADE['guard'](installed=True)
    tap(ui('Подключить VPN', NAME, unique=True))
    system, confirm = PREP['system_ui'], PREP['confirm']
    confirm(system('com.android.vpndialogs', 'Connection request', 'CANCEL',
                   resource='android:id/button1'), 'OK')
    confirm(system('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                   resource=':id/permission_allow_button'), 'Allow')
    LAB['active'](NAME)
    try:
        return measure(server)
    finally:
        tap(ui(STOP, NAME, unique=True))
        ui('VPN выключен', 'Подключить VPN')
        LAB['expect_tunnels'](0)
        UPGRADE['guard'](installed=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=True, active_ping=True)
    apk, code = SIGNED['candidate'](args)
    with local_peer() as server:
        UPGRADE['install'](apk, code, replace=False)
        elapsed = exercise(server)
    # All handlers have finished. Reject extra or delayed recursive attempts.
    server.expect(['empty'])
    print(f'PASS signed versionCode={code} direct TCP {elapsed} ms, same VPN, disconnected', flush=True)


if __name__ == '__main__':
    parser = SIGNED['SIGNED']['signed_parser'](__doc__)
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], ROUTES['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
