#!/usr/bin/env python3
"""Exercise all → except → all on an isolated Android 14 VelumLab.

Install scripts/tests/android-scope-lab's test APK first. Start the AVD with
-tcpdump /private/lab.pcap, leave 19080 free, then pass --disposable --pcap
/private/lab.pcap --apk app-debug.apk. Only Velum itself is installed/removed.
Direct routing is witnessed by an outbound SYN, never by external connectivity.
"""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import secrets
import signal
import socket
import socketserver
import struct
import subprocess
import threading
import time
import xml.etree.ElementTree as ET
import zipfile


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).resolve().parent / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


probe = load('probe', 'tests/android-scope-lab/check.py')
vpn = probe.vpn
peer = load('peer', 'test-android-peer.py')
require = vpn.require
BOTH = [vpn.IPV4, vpn.IPV6]
ALL, EXCEPT = 'Все приложения', 'Все, кроме выбранных'


class Observer(peer.Peer):
    def http(self, host):
        # Record even a CONNECT that never completes its HTTP request.
        self.server.hits.append(host)
        super().http(host)


class Marker(socketserver.BaseRequestHandler):
    def handle(self):
        # Advance even a buffered emulator capture beyond the phase boundary.
        self.request.settimeout(4)
        self.request.sendall(self.server.token * 4096)


def direct_syn(frame):
    if len(frame) < 54 or frame[12:14] != b'\x08\x00' or frame[14] >> 4 != 4:
        return False
    ihl = (frame[14] & 15) * 4
    tcp = frame[14 + ihl:]
    return (ihl >= 20 and frame[23] == 6 and frame[20] & 31 == 0 and frame[21] == 0
            and frame[30:34] == socket.inet_aton(vpn.IPV4) and len(tcp) >= 20
            and int.from_bytes(tcp[2:4], 'big') == peer.HTTP_PORT
            and tcp[13] & 0x17 == 2)


def read_phase(stream, token):
    # Classic little-endian Ethernet pcap from the x86_64 emulator. A short
    # read, stale capture or missing marker is never a negative observation.
    if stream.tell() == 0:
        header = stream.read(24)
        require(header[:4] == b'\xd4\xc3\xb2\xa1' and header[20:] == b'\x01\0\0\0',
                'Expected a live Ethernet pcap from emulator -tcpdump')
    syn = False
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        pos = stream.tell()
        record = stream.read(16)
        if len(record) == 16:
            size, original = struct.unpack('<II', record[8:])
            require(0 < size == original <= 262144, 'Invalid or truncated emulator packet')
            frame = stream.read(size)
            if len(frame) == size:
                if token in frame:
                    return syn
                syn |= direct_syn(frame)
                continue
        stream.seek(pos)
        time.sleep(.1)
    raise vpn.Failure('Missing live capture marker')


def boundary(stream):
    vpn.expect_tunnels(0)
    with socketserver.TCPServer((peer.HOST, 0), Marker) as server:
        server.token = secrets.token_bytes(32)
        server.timeout = 6
        worker = threading.Thread(target=server.handle_request, daemon=True)
        worker.start()
        port = server.server_address[1]
        received = vpn.shell(f'sleep 2 | toybox nc -w 4 10.0.2.2 {port} | wc -c')
        worker.join(timeout=6)
        require(received.strip() == b'131072', 'Capture marker transfer failed')
        return read_phase(stream, server.token)


def control(*names, edit=False):
    # Flutter may merge a dropdown's label and current selection, or the
    # launcher label and package name, into one accessibility description.
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        path = vpn.UI_FILE
        xml = vpn.shell(f'uiautomator dump {path} >/dev/null && cat {path}; rm -f {path}')
        try:
            root = ET.fromstring(xml)
        except ET.ParseError:
            time.sleep(.3)
            continue
        matches = [node for node in root.iter('node') if node.get('package') == vpn.PACKAGE
                   and (node.get('class') == 'android.widget.EditText' if edit else
                        set(names) <= set((node.get('content-desc') or node.get('text') or '').splitlines()))]
        if matches:
            require(len(matches) == 1, 'Ambiguous scope control')
            return matches[0]
    raise vpn.Failure('Missing scope control ' + names[0])


def set_exclusion(exclude, uid):
    vpn.tap(vpn.wait_ui('Настройки', 'Подключить VPN', unique=True))
    vpn.tap(vpn.wait_ui('Приложения VPN', unique=True))
    vpn.tap(control(ALL if exclude else EXCEPT))
    vpn.tap(control(EXCEPT if exclude else ALL))
    if exclude:
        vpn.tap(control('Имя или пакет', edit=True))
        vpn.shell('input text scopelab && input keyevent ENTER')
        vpn.tap(control('Velum Scope Lab', probe.PACKAGE))
    vpn.tap(vpn.wait_ui('Сохранить', unique=True))
    vpn.wait_ui('Приложения VPN', 'Настройки')
    saved = json.loads(vpn.shell('run-as app.velum cat no_backup/vpn-apps-v1.json'))
    ids = saved['identities']
    require(saved['mode'] == ('except' if exclude else 'all')
            and (set(ids) == {probe.PACKAGE} and ids[probe.PACKAGE].startswith(uid + ':')
                 if exclude else ids == {}), 'Unexpected saved Android package policy')
    vpn.shell('input keyevent BACK')
    vpn.wait_ui('Подключить VPN', 'VelumLab')


def connect(first):
    vpn.tap(vpn.wait_ui('Подключить VPN', 'VelumLab'))
    if first:
        vpn.tap(vpn.wait_ui('Connection request', resource='android:id/button1', system=True,
                            package='com.android.vpndialogs', unique=True))
        button = vpn.wait_ui(resource=':id/permission_allow_button', system=True, unique=True)
        require(button.get('package') in ('com.android.permissioncontroller',
                                          'com.google.android.permissioncontroller'),
                'Unexpected permission dialog')
        vpn.tap(button)
    vpn.active('VelumLab')


def probe_uid():
    result = vpn.shell('pm list packages -U app.velum.scopelab').decode().strip()
    match = re.fullmatch(r'package:app\.velum\.scopelab uid:(1[0-9]{4})', result)
    require(match, 'Install the Scope Lab APK first')
    return match[1]


def exercise(server, stream, uid):
    def check(tunneled):
        require(probe_uid() == uid, 'Scope Lab UID changed')
        before = len(server.hits)
        probe.check(server.nonce.decode(), 'allow' if tunneled else 'deny')
        require(server.hits[before:] == (BOTH if tunneled else []), 'Unexpected probe SOCKS traffic')
        vpn.shell('am start -W -n app.velum/.MainActivity', timeout=45)

    def shell_control():
        before = len(server.hits)
        for address in BOTH:
            vpn.http(address, server.nonce)
        require(server.hits[before:] == BOTH, 'Missing shell SOCKS traffic')

    boundary(stream)
    check(False)
    require(boundary(stream), 'Missing direct IPv4 SYN without VPN')
    require(not server.hits, 'Unexpected SOCKS traffic without VPN')
    total = 0
    for phase in ('initial', 'excluded', 'restored'):
        excluded = phase == 'excluded'
        if phase != 'initial':
            set_exclusion(excluded, uid)
        connect(phase == 'initial')
        shell_control()
        check(not excluded)
        vpn.active('VelumLab')
        shell_control()
        vpn.tap(vpn.wait_ui('Отключить VPN'))
        vpn.wait_ui('VPN выключен', 'Подключить VPN')
        require(boundary(stream) == excluded, f'Unexpected direct IPv4 SYN evidence during {phase}')
        total += 4 if excluded else 6
        require(len(server.hits) == total, 'Unexpected late SOCKS traffic')
        print(f'PASS {phase} direct IPv4 SYN={excluded}, shell via SOCKS5', flush=True)


def run(args):
    vpn.isolation()
    vpn.emulator()
    require(vpn.shell('getprop ro.build.version.sdk').strip() == b'34'
            and vpn.shell('getprop ro.product.cpu.abi').strip() == b'x86_64'
            and vpn.shell('am get-current-user').strip() == b'0'
            and vpn.shell('id -u').strip() == b'2000', 'Expected Android 14 x86_64 shell, user 0')
    uid = probe_uid()
    require(args.pcap.is_file(), 'Expected an emulator capture file')
    with args.pcap.open('rb') as stream, peer.Server(peer.SOCKS, Observer) as server:
        server.nonce = secrets.token_hex(16).encode()
        server.hits = []
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        original = vpn.exercise
        try:
            # Keep the existing install guards, synthetic profile and cleanup.
            vpn.exercise = lambda *a, **kw: exercise(server, stream, uid)
            vpn.run(argparse.Namespace(apk=args.apk, transports=None, hy2=False, xhttp=None,
                                       wifi_cycle=False, cellular_cycle=False))
        finally:
            vpn.exercise = original
            server.shutdown()
            worker.join()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--pcap', type=Path, required=True)
    signal.signal(signal.SIGTERM, vpn.interrupt)
    try:
        run(parser.parse_args())
    except vpn.Failure as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, AttributeError,
            subprocess.SubprocessError, zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check disposable AVD and lab fixtures.\n')
