#!/usr/bin/env python3
"""Exercise Vision/REALITY endpoint re-resolution on disposable Android.

Use a fresh English AOSP 34 x86_64 VelumLab as in test-android-prepare-ci.py
--disposable-local. Boot with -dns-server 127.0.0.1. In that private network
namespace only, add local routes (not interface addresses) before this test:
ip route add local 192.0.2.37/32 dev lo table local
ip route add local 198.51.100.10/32 dev lo table local
Run python3 -IB scripts/test-android-vision-rotation.py --disposable
--apk app-debug.apk --core /path/to/sing-box [--ipv6-endpoint].
Use trusted inputs and OpenSSL. Discard the lab on every exit. The optional
mode requires a guest uplink that can reach 2001:db8:aaaa::1 on private lo.
"""
import argparse
from contextlib import contextmanager
import http.server
import ipaddress
import json
import os
from pathlib import Path
import runpy
import secrets
import socketserver
import struct
import subprocess
import tempfile
import threading
import time
import zipfile


HERE = Path(__file__).resolve().parent
PREP = runpy.run_path(str(HERE / 'test-android-prepare-ci.py'))
UPGRADE = runpy.run_path(str(HERE / 'test-android-preserve.py'))
LAB = UPGRADE['LAB']
XHTTP = runpy.run_path(str(HERE / 'test-android-xhttp.py'))
peer = XHTTP['lab']
require, shell, ui, tap = (LAB[k] for k in ('require', 'shell', 'wait_ui', 'tap'))
HOST = 'endpoint.rotation.test'
QNAME = b'\x08endpoint\x08rotation\x04test\0'
SECOND = '192.0.2.37'
SECOND6 = '2001:db8:aaaa::1'
NAME = 'Vision'


def answer(data, address):
    # A and AAAA are independent. Return authoritative NODATA for the
    # other family. A single positive address prevents fallback ambiguity.
    end = 12 + len(QNAME)
    if len(data) < end + 4 or data[12:end].lower() != QNAME:
        return None
    ident, flags, questions, answers, authority, _ = struct.unpack_from('!6H', data)
    kind, qclass = struct.unpack_from('!HH', data, end)
    if flags & 0xf800 or (questions, answers, authority, qclass) != (1, 0, 0, 1) or kind not in (1, 28):
        return None
    ip = ipaddress.ip_address(address)
    positive = kind == (1 if ip.version == 4 else 28)
    header = struct.pack('!6H', ident, 0x8480 | (flags & 0x100), 1, int(positive), 0, 0)
    record = struct.pack('!HHHIH', 0xc00c, kind, 1, 0, len(ip.packed)) + ip.packed if positive else b''
    return positive, header + data[12:end + 4] + record


class Resolver(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        with self.server.lock:
            if peer.vision_dns_reply(data):
                self.server.leak.set()
            result = answer(data, self.server.address)
            if result:
                positive, response = result
                sock.sendto(response, self.client_address)
                if positive:
                    self.server.answered.set()


def rotate(dns, address):
    with dns.lock:
        dns.address = address
        dns.answered.clear()


class Origin(XHTTP['Origin']):
    def do_GET(self):
        if self.path == '/transition':
            self.server.dns.transition.set()
            return
        if self.path == '/hold':
            self.server.dns.started.set()
            if not self.server.dns.release.wait(105):
                return
        super().do_GET()


class Direct(XHTTP['Origin']):
    def setup(self):
        self.server.leak.set()
        super().setup()


def config(inbounds, second, ports, dns_port):
    # Both listeners use exactly the same user, key, SNI, flow and port.
    # Only the inbound selected by the destination IP changes the HTTP body.
    _, handshake, first = inbounds
    other = dict(first, tag='second', listen=second)
    result = peer.server_config([handshake, first, other], *ports, dns_port)
    _, alternate, dns, _ = result['route']['rules']
    alternate['inbound'] = ['second']
    dns['inbound'] = ['vision', 'second']
    return result


@contextmanager
def fixtures(core, folder, second):
    nonces = [secrets.token_hex(16) for _ in range(3)]
    profiles, inbounds = peer.credentials(core, folder, nonces[0])
    uri, _ = LAB['reality_fixture'](profiles, 'vision')
    uri = uri.replace('@' + peer.EMULATOR + ':', '@' + HOST + ':')
    dns = socketserver.UDPServer((peer.LOCAL, 53), Resolver)
    dns.lock = threading.Lock()
    dns.answered = threading.Event()
    dns.leak = threading.Event()
    dns.transition = threading.Event()
    dns.started = threading.Event()
    dns.release = threading.Event()
    rotate(dns, peer.EMULATOR)
    with peer.serve(dns), peer.serve(socketserver.UDPServer((peer.LOCAL, 0), peer.VisionDNS)) as port:
        def origin(label, nonce, handler=Origin):
            endpoint = (LAB['IPV4'], peer.HTTP_PORT) if handler is Direct else (peer.LOCAL, 0)
            server = http.server.ThreadingHTTPServer(endpoint, handler)
            server.dns = dns
            server.transport, server.nonce, server.leak = label, nonce.encode(), dns.leak
            return peer.serve(server)

        with origin('direct', nonces[2], Direct), origin('first', nonces[0]) as a, origin('second', nonces[1]) as b:
            settings = config(inbounds, second, (a, b), port)
            with peer.engine(core, folder, 'rotation', settings, peer.VISION) as child:
                LAB['http'](LAB['IPV4'], nonces[2].encode(), xhttp=True)
                require(dns.leak.is_set(), 'Direct HTTP control unavailable')
                dns.leak.clear()
                yield uri, dns, [value.encode() for value in nonces[:2]]
                require(child.poll() is None, 'Vision fixture exited')
                require(not dns.leak.is_set(), 'Direct HTTP or guest DNS escaped the VPN')


def session(uri):
    network, tunnels, request = LAB['vision_state'](uri)
    links = LAB['uplinks']()
    pid = shell('pidof app.velum').strip()
    require(pid.isdigit() and 'WIFI' in links and links.get('VPN') == network and links.get('under') == '[' + links['WIFI'] + ']',
            'Expected one Velum process on the Wi-Fi uplink')
    return network, tunnels[0].decode(), request, links['WIFI'], pid


def traffic(uri, dns, nonce, original):
    require(dns.answered.is_set(), 'Missing fresh positive endpoint DNS response')
    require(session(uri) == original, 'Vision session changed before traffic')
    for address in (LAB['IPV4'], LAB['IPV6'], secrets.token_hex(8) + '.vision.test'):
        before = LAB['counters']()[original[1]]
        LAB['http'](address, nonce, xhttp=True)
        after = LAB['counters']()[original[1]]
        require(all(a > b for a, b in zip(after, before, strict=True)), 'Missing bidirectional TUN traffic')
        require(not dns.leak.is_set(), 'Direct HTTP or guest DNS escaped the VPN')
    require(session(uri) == original, 'Vision session changed during traffic')


@contextmanager
def connected(uri, *, first=False):
    tap(ui('Подключить VPN', NAME, unique=True, timeout=90))
    if first:
        system, confirm = PREP['system_ui'], PREP['confirm']
        confirm(system('com.android.vpndialogs', 'Connection request', 'CANCEL',
                       resource='android:id/button1'), 'OK')
        confirm(system('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                       resource=':id/permission_allow_button'), 'Allow')
    LAB['active'](NAME)
    try:
        yield session(uri)
    finally:
        tap(ui('Отключить VPN', NAME, unique=True))
        ui('VPN выключен', 'Подключить VPN')
        LAB['expect_tunnels'](0)
        UPGRADE['guard'](installed=True)


def refresh(uri, dns, original, address):
    rotate(dns, address)
    # VelumVpnService schedules its own 60s refresh. No UI action,
    # physical network change or manual reconnect may trigger this step.
    deadline = time.monotonic() + 85
    while not dns.answered.wait(3):
        require(time.monotonic() < deadline, 'Missing active endpoint DNS refresh')
        require(session(uri) == original, 'VPN or uplink changed before DNS refresh')
    if address == peer.EMULATOR:
        time.sleep(2)  # DNS reply precedes the service decision.
    else:
        # Exercise the direct trap while the reader may be replaced. An
        # individual TCP flow can reset here. Require fresh positive HTTP
        # separately once stable, and never accept a hit at the direct sink.
        shell("for i in 1 2 3 4 5 6 7 8; do "
              "printf 'GET /transition HTTP/1.0\\r\\n\\r\\n' | "
              f"toybox nc -w 2 {LAB['IPV4']} {peer.HTTP_PORT} >/dev/null; "
              "sleep 0.25; done", timeout=25)
        require(not dns.leak.is_set(), 'Direct HTTP or guest DNS escaped during rotation')
        require(dns.transition.is_set(), 'No transition request reached either Vision origin')
    require(session(uri) == original, 'VPN or uplink changed on DNS refresh')


def same_ip(uri, dns, original, nonce):
    # A new engine can pass a fresh HTTP probe on the very same IP.
    # Hold a single GET at the authenticated origin across re-resolution.
    command = f"toybox nc -w 115 {LAB['IPV4']} {peer.HTTP_PORT}"
    with subprocess.Popen(['adb', '-s', LAB['SERIAL'], 'shell', '-T', command],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as client:
        try:
            client.stdin.write(b'GET /hold HTTP/1.1\r\nHost: velum.test\r\nConnection: close\r\n\r\n')
            client.stdin.flush()
            require(dns.started.wait(10), 'No pending GET at Vision origin')
            refresh(uri, dns, original, peer.EMULATOR)
            dns.release.set()
            require(client.wait(timeout=12) == 0, 'Pending TCP connection failed')
            header, sep, body = client.stdout.read().partition(b'\r\n\r\n')
            require(header.startswith(b'HTTP/1.0 200 ') and sep and body == nonce,
                    'Lost pending Vision request on same-IP refresh')
        finally:
            dns.release.set()
            if client.poll() is None:
                client.kill()
                client.wait()
    print('PASS open Vision TCP stream survived same-IP DNS refresh', flush=True)


def exercise(uri, dns, nonces, second):
    data = json.loads(LAB['profiles'](None)[0])
    data['profiles'] = [{'name': NAME, 'uri': uri}]
    shell("run-as app.velum sh -c 'umask 077; mkdir -p no_backup && "
          "test ! -e no_backup/profiles.json && test ! -e no_backup/vpn-session.json && "
          "cat >no_backup/profiles.json'", data=json.dumps(data).encode())
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    with connected(uri, first=True) as original:
        traffic(uri, dns, nonces[0], original)
        same_ip(uri, dns, original, nonces[0])
        refresh(uri, dns, original, second)
        traffic(uri, dns, nonces[1], original)
        print('PASS active Vision endpoint changed on original VPN and Wi-Fi', flush=True)
    time.sleep(12)  # Allow the Android process address cache to expire.
    rotate(dns, peer.EMULATOR)
    with connected(uri) as current:
        require(current[0] != original[0], 'No new VPN on explicit reconnect')
        traffic(uri, dns, nonces[0], current)
    print('PASS explicit reconnect resolved the original Vision endpoint again', flush=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    links = PREP['guard'](disposable_local=True)
    require('WIFI' in links, 'Expected Wi-Fi before installation')
    second = SECOND6 if args.ipv6_endpoint else SECOND
    for address in (second, LAB['IPV4']):
        row, = json.loads(subprocess.check_output(
            ['ip', '-j', 'route', 'get', address], timeout=5, stderr=subprocess.DEVNULL))
        require(row.get('type') == 'local' and row.get('dev') == 'lo', 'Expected private local route')
    core = args.core.resolve(strict=True)
    require(subprocess.check_output([core, 'version', '--name'], text=True, timeout=10).strip() == '1.12.12',
            'Expected sing-box 1.12.12')
    apk = args.apk.resolve(strict=True)
    code = UPGRADE['version'](apk)
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as tmp, fixtures(core, Path(tmp), second) as inputs:
        UPGRADE['install'](apk, code, replace=False)
        exercise(*inputs, second)
    print('PASS Vision/REALITY', 'A → AAAA → A' if args.ipv6_endpoint else 'A → A → A', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--core', type=Path, required=True)
    parser.add_argument('--ipv6-endpoint', action='store_true')
    try:
        run(parser.parse_args())
    except (LAB['Failure'], PREP['LAB']['Failure'], PREP['PEER']['Failure'],
            PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check isolated lab and fixtures.\n')
