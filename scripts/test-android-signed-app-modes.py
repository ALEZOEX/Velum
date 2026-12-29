#!/usr/bin/env python3
"""Check device-wide All → Except → All → Only → All across cold starts.

Use a fresh disposable English AOSP 34 x86_64 VelumLab and the exact flags,
trusted APKs, live capture and isolation of test-android-signed-app-scope.py.
Scope Lab stands in for a game. The second UID is the Android shell.
Discard the AVD and pcap on any exit.
"""
from contextlib import contextmanager, ExitStack
import hashlib
from pathlib import Path
import runpy
import secrets
import signal
import socket
import socketserver
import subprocess
import tempfile
import threading
import zipfile
import zlib


APP = runpy.run_path(str(Path(__file__).with_name('test-android-signed-app-scope.py')))
SIGNED_VPN, PREP, LAB, SCOPE = (APP[key] for key in ('SIGNED_VPN', 'PREP', 'LAB', 'SCOPE'))
vpn, require, shell, ui, tap = (APP[key] for key in ('vpn', 'require', 'shell', 'ui', 'tap'))
ALL, EXCEPT, ONLY = SCOPE['ALL'], SCOPE['EXCEPT'], 'Только выбранные'
START = 'am start -W -n app.velum/.MainActivity'


def restart(uid):
    APP['check_guest'](uid)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'Velum did not stop')
    shell(START, timeout=45)
    ui('Подключить VPN', SIGNED_VPN.NAME, timeout=90)
    APP['check_guest'](uid)


def change_mode(previous, mode, uid):
    control = SCOPE['control']
    tap(ui('Настройки', 'Подключить VPN', unique=True))
    tap(ui('Приложения VPN', unique=True))
    tap(control(previous))
    tap(control(mode))
    if mode != ALL:
        row = SCOPE['find_probe']()
        require(row.get('checked') == 'false', 'Selection leaked between modes')
        tap(row)
        control('Выбрано 1 из 128')
    tap(ui('Сохранить', unique=True))
    ui('Приложения VPN', 'Настройки')
    restart(uid)
    tap(ui('Настройки', 'Подключить VPN', unique=True))
    tap(ui('Приложения VPN', unique=True))
    control(mode)
    if mode != ALL:
        row = SCOPE['find_probe']()
        control('Выбрано 1 из 128')
        require(row.get('checked') == 'true', 'Saved selection lost after restart')
    shell('input keyevent BACK')
    tap(ui('VPN', 'Приложения VPN', unique=True))
    ui('Подключить VPN', SIGNED_VPN.NAME, unique=True)


@contextmanager
def shell_probe(uid):
    # AOSP 34 toybox nc accepts -p on outbound connections but the live
    # Wi-Fi capture shows a different ephemeral source port. Bind once
    # and read it from the sending socket, just like the app control.
    APP['check_guest'](uid)
    require(shell('id -u').strip() == b'2000', 'Expected Android shell UID')
    builder = Path(__file__).resolve().parent / 'tests' / 'android-scope-lab' / 'build.py'
    with tempfile.TemporaryDirectory(prefix='scope-shell-') as tmp:
        dex = Path(tmp) / 'probe.dex'
        runpy.run_path(str(builder))['build'](dex, shell_probe=True)
        digest = hashlib.sha256(dex.read_bytes()).hexdigest().encode()
        remote = '/data/local/tmp/velum-shell-' + secrets.token_hex(16) + '.dex'
        shell(f'test ! -e {remote} && test ! -L {remote}')
        try:
            LAB['adb']('push', str(dex), remote, timeout=30)
            actual = shell(f'chmod 400 {remote} && sha256sum {remote}')
            require(actual.split() == [digest, remote.encode()], 'Shell probe copy mismatch')
            yield remote
        finally:
            shell(f'rm -f {remote} && test ! -e {remote}')


def only_selected(server, stream, uid, strict):
    # In Only the usual shell control itself MUST bypass VPN. Bracket
    # shell traffic with independent successful responses to the app UID.
    offset = len(server.hits)

    def app_control():
        server.nonce = secrets.token_hex(16).encode()
        SCOPE['probe'].check(server.nonce.decode(), 'allow', expected_uid=uid)
        shell(START, timeout=45)
        LAB['active'](SIGNED_VPN.NAME)
        return server.nonce

    with shell_probe(uid) as dex, connected(uid):
        start = app_control()
        result = shell(f'CLASSPATH={dex} app_process / app.velum.scopelab.ShellProbe',
                       timeout=20).strip()
        require(result.startswith(b'uid=2000 '), 'Unexpected probe UID')
        ports = SCOPE['probe'].source_ports(result.removeprefix(b'uid=2000 '), 'deny')
        expected = {(4, ports[0]), (6, ports[1])}
        end = app_control()
    observed = SCOPE['boundary'](stream, controls=(start, end))
    require(server.hits[offset:] == SCOPE['BOTH'] * 2, 'Unexpected Only SOCKS traffic')
    require(observed <= expected and any(f == 4 for f, _ in observed), 'Unexpected or missing shell SYN')
    require(not strict or observed == expected, 'Missing direct shell IPv6 SYN')
    print('PASS Only Scope Lab via SOCKS5, shell direct SYN IPv4'
          + ('+IPv6' if observed == expected else ', direct IPv6 unverified'), flush=True)


@contextmanager
def connected(uid, name=SIGNED_VPN.NAME):
    APP['check_guest'](uid)
    tap(ui('Подключить VPN', name, unique=True))
    LAB['active'](name)
    try:
        identity, before = SIGNED_VPN.ROUTES['connection']()
        yield
        current, after = SIGNED_VPN.ROUTES['connection']()
        require(current == identity and all(a > b for a, b in zip(after, before, strict=True)),
                'VPN changed or TUN counters did not advance in both directions')
    finally:
        shell(START, timeout=45)
        tap(ui('Отключить VPN', name, unique=True))
        ui('VPN выключен', 'Подключить VPN')
        APP['check_guest'](uid)


class DirectHTTP(socketserver.StreamRequestHandler):
    """A second responder, reachable on the simulated uplink only."""

    def handle(self):
        self.request.settimeout(4)
        if [self.rfile.readline(512) for _ in range(4)] != [
            b'GET / HTTP/1.1\r\n', b'Host: velum.test\r\n', b'Connection: close\r\n', b'\r\n',
        ]:
            return
        body = self.server.answer
        self.server.hits.append(self.server.server_address[0])
        self.wfile.write(b'HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: '
                         + str(len(body)).encode() + b'\r\n\r\n' + body)


class DirectIPv4(socketserver.TCPServer):
    allow_reuse_address = True


class DirectIPv6(DirectIPv4):
    address_family = socket.AF_INET6


@contextmanager
def direct_peers(answer):
    # Check namespace ownership (including /proc) and the exact loopback
    # inventory before adding lab aliases, then verify the original inventory.
    # Never use a wildcard listener or an existing address.
    isolate = PREP['PEER']['isolation']
    isolate()
    hits = []
    with ExitStack() as stack:
        stack.callback(isolate)
        for cls, addr, prefix in ((DirectIPv4, vpn.IPV4, '/32'), (DirectIPv6, vpn.IPV6, '/128')):
            alias = [addr + prefix, 'dev', 'lo']
            subprocess.run(['ip', 'addr', 'add', *alias], check=True, timeout=5)
            stack.callback(subprocess.run, ['ip', 'addr', 'del', *alias], check=True, timeout=5)
            listener = stack.enter_context(cls((addr, SCOPE['peer'].HTTP_PORT), DirectHTTP))
            listener.hits, listener.answer = hits, answer
            thread = threading.Thread(target=listener.serve_forever, args=(.05,), daemon=True)
            thread.start()
            stack.callback(thread.join)
            stack.callback(listener.shutdown)
        yield hits


def verify_delivery(server, stream, uid, *, app_direct):
    """Bracket fresh direct responses by distinct successful SOCKS requests."""
    offset = len(server.hits)
    both = SCOPE['BOTH']

    def app(answer):
        ports = SCOPE['probe'].check(answer.decode('ascii'), 'allow', expected_uid=uid)
        shell(START, timeout=45)
        LAB['active'](SIGNED_VPN.NAME)
        return ports

    def control():
        if app_direct:
            for target in both:
                server.nonce = secrets.token_hex(16).encode()
                vpn.http(target, server.nonce)
        else:
            server.nonce = secrets.token_hex(16).encode()
            app(server.nonce)
        return server.nonce

    answer = secrets.token_hex(16).encode()
    with direct_peers(answer) as hits, connected(uid):
        start = control()
        if app_direct:
            ports = app(answer)
        else:
            for target in both:
                vpn.http(target, answer)
        end = control()
    observed = SCOPE['boundary'](stream, controls=(start, end))
    require(server.hits[offset:] == both * 2 and hits == both, 'Wrong direct or proxy receiver')
    require(len(observed) == 2 and {family for family, _ in observed} == {4, 6},
            'Expected one direct TCP connection per family')
    if app_direct:
        require(observed == {(4, ports[0]), (6, ports[1])}, 'Wrong direct app sockets')
    print('PASS direct TCP responses IPv4+IPv6, SOCKS controls before and after, direct UID',
          uid if app_direct else '2000', flush=True)


def exercise(server, stream, uid, strict, *, transfer=False):
    def session(phase, expected_uid):
        if phase == 'initial':
            return APP['session'](phase, expected_uid)
        previous, mode = {'excluded': (ALL, EXCEPT), 'restored': (EXCEPT, ALL)}[phase]
        change_mode(previous, mode, expected_uid)
        return connected(expected_uid)

    SCOPE['exercise'](server, stream, uid, session=session, require_ipv6_direct=strict)
    offset = len(server.hits)
    change_mode(ALL, ONLY, uid)
    only_selected(server, stream, uid, strict)
    change_mode(ONLY, ALL, uid)
    require(not SCOPE['boundary'](stream), 'Late direct traffic during cleanup')
    require(server.hits[offset:] == SCOPE['BOTH'] * 2, 'Late SOCKS traffic during cleanup')
    if transfer:
        change_mode(ALL, EXCEPT, uid)
        verify_delivery(server, stream, uid, app_direct=True)
        change_mode(EXCEPT, ONLY, uid)
        verify_delivery(server, stream, uid, app_direct=False)
        change_mode(ONLY, ALL, uid)
        require(not SCOPE['boundary'](stream), 'Late direct traffic after delivery')
        require(server.hits[offset:] == SCOPE['BOTH'] * 6, 'Late SOCKS traffic after delivery')


def guarded_input(args):
    require(args.disposable, 'Requires --disposable')
    if args.hosted:
        require(args.official, 'Hosted app mode checks require the official APK pair')
    PREP['guard'](disposable_local=not args.hosted)
    return SIGNED_VPN.SIGNED['candidate'](args)


def run(args):
    apk, code = guarded_input(args)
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
        uid = APP['install_probe'](probe)
        APP['check_guest'](uid)
        exercise(server, stream, uid, args.require_ipv6_direct, transfer=args.direct_transfer)
    print(f'PASS signed versionCode={code} device app modes, disconnected', flush=True)


def app_parser(description):
    parser = SIGNED_VPN.SIGNED['SIGNED']['signed_parser'](description, allow_official=True)
    parser.add_argument('--hosted', action='store_true', help='Require hosted isolation and the official APK pair')
    parser.add_argument('--scope-apk', required=True, type=Path)
    parser.add_argument('--pcap', required=True, type=Path)
    parser.add_argument('--direct-transfer', action='store_true',
                        help='Also require real TCP responses on the two offline loopback aliases')
    parser.add_argument('--require-ipv6-direct', action='store_true',
                        help='require direct IPv6 SYNs without VPN and with the probe UID excluded')
    return parser


if __name__ == '__main__':
    parser = app_parser(__doc__)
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
