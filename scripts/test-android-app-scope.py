#!/usr/bin/env python3
"""Exercise all → except → all on an isolated Android 14 VelumLab.

Install scripts/tests/android-scope-lab's test APK first. Start the AVD with
-tcpdump /private/lab.pcap, leave 19080 free, then pass --disposable --pcap
/private/lab.pcap --apk app-debug.apk. Only Velum itself is installed/removed.
For emulator builds with an empty -tcpdump, use -netsim-args "--pcap"
and pass the live netsimd WIFI pcap instead (DLT 127, unencrypted QoS).
Direct routing is witnessed by an outbound SYN, never by external connectivity.
Use --require-ipv6-direct on a dual-stack AVD to require both SYNs.
"""
import argparse
from contextlib import contextmanager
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


def network_packet(frame, link):
    if link == 1:
        require(len(frame) >= 14, 'Truncated Ethernet frame')
        return frame[12:]
    # Only the observed netsimd radiotap layout (channel + signal) and
    # infrastructure Wi-Fi data. Do not guess offsets for other layouts.
    require(link == 127 and len(frame) >= 15
            and struct.unpack_from('<BBHI', frame) == (0, 0, 13, 0x28),
            'Unsupported netsimd radiotap header')
    mac = frame[13:]
    kind = mac[0] & 15
    if kind in (0, 4):  # Management or control, including ACK.
        require(len(mac) >= (24 if kind == 0 else 10), 'Truncated Wi-Fi header')
        return None
    require(len(mac) >= 26 and mac[0] in (0x88, 0xc8)
            and mac[1] & 0xc7 in (1, 2) and not mac[22] & 15 and not mac[24] & 128,
            'Unsupported or truncated Wi-Fi data frame')
    if mac[0] == 0xc8:
        require(len(mac) == 26, 'Unexpected QoS null payload')
        return None
    require(len(mac) >= 34 and mac[26:32] == b'\xaa\xaa\x03\0\0\0',
            'Unsupported or truncated LLC/SNAP')
    return mac[32:]


def observe(frame, link, token, *, control=False):
    packet = network_packet(frame, link)
    if packet is None or packet[:2] in (b'\x08\x06', b'\x88\x8e'):
        return None, False  # ARP or EAPOL
    ip = packet[2:]
    if packet[:2] == b'\x86\xdd':
        require(len(ip) >= 40 and ip[0] >> 4 == 6, 'Invalid IPv6 header')
        length = 40 + int.from_bytes(ip[4:6], 'big')
        require(length <= len(ip), 'Truncated IPv6 packet')
        if ip[24:40] != socket.inet_pton(socket.AF_INET6, vpn.IPV6):
            return None, False
        # The lab uses plain TCP. Never skip a fragment or extension header
        # to this destination as proof of the absence of a SYN.
        if ip[6] in (17, 58):
            return None, False
        require(ip[6] == 6, 'Unsupported IPv6 fixture header')
        family, ihl = 6, 40
    else:
        require(packet[:2] == b'\x08\x00', 'Unsupported capture EtherType')
        require(len(ip) >= 20 and ip[0] >> 4 == 4, 'Invalid IPv4 header')
        ihl = (ip[0] & 15) * 4
        length = int.from_bytes(ip[2:4], 'big')
        require(20 <= ihl <= length <= len(ip), 'Truncated IPv4 packet')
        if ip[9] != 6:
            return None, False
        require(not int.from_bytes(ip[6:8], 'big') & 0x3fff, 'Fragmented TCP capture')
        family = 4 if ip[16:20] == socket.inet_aton(vpn.IPV4) else None
    tcp = ip[ihl:length]
    require(len(tcp) >= 20 and 20 <= (tcp[12] >> 4) * 4 <= len(tcp), 'Invalid TCP header')
    source, destination = struct.unpack_from('!HH', tcp)
    outbound = link == 1 or frame[14] & 3 == 1
    if control:
        require(packet[:2] == b'\x08\x00' and ip[12:16] == socket.inet_aton(peer.EMULATOR_ALIAS)
                and source == peer.SOCKS[1] and (link == 1 or not outbound),
                'Unexpected SOCKS control source')
    syn = outbound and family and destination == peer.HTTP_PORT and tcp[13] & 0x17 == 2
    return (family, source) if syn else None, token in tcp[(tcp[12] >> 4) * 4:]


def read_phase(stream, token, *, controls=()):
    # Re-read the global header on each phase, preserving the packet cursor.
    pos = stream.tell()
    stream.seek(0)
    header = stream.read(24)
    link = int.from_bytes(header[20:], 'little')
    require(len(header) == 24 and header[:8] == b'\xd4\xc3\xb2\xa1\x02\0\x04\0'
            and link in (1, 127), 'Expected live Ethernet or netsimd radiotap pcap')
    if pos:
        stream.seek(pos)
    syns = set()
    seen = 0
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        pos = stream.tell()
        record = stream.read(16)
        if len(record) == 16:
            size, original = struct.unpack('<II', record[8:])
            require(0 < size == original <= 262144, 'Invalid or truncated emulator packet')
            frame = stream.read(size)
            if len(frame) == size:
                direct, marker = observe(frame, link, token)
                # A phase includes setup and teardown with no VPN. Only count
                # direct attempts between the two fresh shell replies.
                if seen < len(controls) and controls[seen] in frame:
                    require(observe(frame, link, controls[seen], control=True)[1],
                            'Invalid SOCKS control payload')
                    seen += 1
                if direct:
                    require(not controls or seen == 1, 'Direct SYN outside active probe window')
                    syns.add(direct)
                if marker:
                    require(seen == len(controls), 'Missing SOCKS control in capture')
                    return syns
                continue
        stream.seek(pos)
        time.sleep(.1)
    raise vpn.Failure('Missing live capture marker')


def boundary(stream, *, controls=()):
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
        return read_phase(stream, server.token, controls=controls)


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


def find_probe():
    vpn.tap(control('Имя или пакет', edit=True))
    vpn.shell('input text scopelab && input keyevent ENTER')
    return control('Velum Scope Lab', probe.PACKAGE)


def save_exclusion(exclude):
    vpn.tap(vpn.wait_ui('Настройки', 'Подключить VPN', unique=True))
    vpn.tap(vpn.wait_ui('Приложения VPN', unique=True))
    vpn.tap(control(ALL if exclude else EXCEPT))
    vpn.tap(control(EXCEPT if exclude else ALL))
    if exclude:
        vpn.tap(find_probe())
    vpn.tap(vpn.wait_ui('Сохранить', unique=True))
    vpn.wait_ui('Приложения VPN', 'Настройки')


def set_exclusion(exclude, uid):
    save_exclusion(exclude)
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


@contextmanager
def debug_session(phase, uid):
    if phase != 'initial':
        set_exclusion(phase == 'excluded', uid)
    connect(phase == 'initial')
    yield
    vpn.tap(vpn.wait_ui('Отключить VPN'))
    vpn.wait_ui('VPN выключен', 'Подключить VPN')


def exercise(server, stream, uid, *, require_ipv6_direct=False, session=debug_session):
    def verify_direct(ports, phase, controls=()):
        observed = boundary(stream, controls=controls)
        if phase in ('initial', 'restored'):
            require(not observed, f'Unexpected direct fixture SYN during {phase}')
            return
        expected = {(4, ports[0]), (6, ports[1])}
        require(observed <= expected, f'Unexpected direct source port during {phase}')
        require((4, ports[0]) in observed, f'Missing direct IPv4 SYN during {phase}')
        if require_ipv6_direct:
            require((6, ports[1]) in observed, f'Missing direct IPv6 SYN during {phase}')

    def check(tunneled):
        before = len(server.hits)
        ports = probe.check(server.nonce.decode(), 'allow' if tunneled else 'deny', expected_uid=uid)
        require(server.hits[before:] == (BOTH if tunneled else []), 'Unexpected probe SOCKS traffic')
        vpn.shell('am start -W -n app.velum/.MainActivity', timeout=45)
        return ports

    def shell_control():
        before = len(server.hits)
        probe_nonce = server.nonce
        tokens = []
        try:
            for address in BOTH:
                server.nonce = secrets.token_hex(16).encode()
                tokens.append(server.nonce)
                vpn.http(address, server.nonce)
        finally:
            server.nonce = probe_nonce
        require(server.hits[before:] == BOTH, 'Missing shell SOCKS traffic')
        return tokens

    boundary(stream)
    verify_direct(check(False), 'baseline')
    require(not server.hits, 'Unexpected SOCKS traffic without VPN')
    total = 0
    for phase in ('initial', 'excluded', 'restored'):
        excluded = phase == 'excluded'
        with session(phase, uid):
            start = shell_control()[-1]
            ports = check(not excluded)
            vpn.active('VelumLab')
            end = shell_control()[0]
        verify_direct(ports, phase, (start, end))
        total += 4 if excluded else 6
        require(len(server.hits) == total, 'Unexpected late SOCKS traffic')
        families = 'IPv4+IPv6' if require_ipv6_direct else 'IPv4'
        print(f'PASS {phase} direct {families} SYN={excluded}, shell via SOCKS5', flush=True)
    if not require_ipv6_direct:
        print('UNVERIFIED direct IPv6 (use --require-ipv6-direct)', flush=True)


@contextmanager
def capture(pcap):
    require(pcap.is_file(), 'Expected an emulator capture file')
    with pcap.open('rb') as stream, peer.Server(peer.SOCKS, Observer) as server:
        server.nonce = secrets.token_hex(16).encode()
        server.hits = []
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield server, stream
        finally:
            server.shutdown()
            worker.join()


def run(args):
    vpn.isolation()
    vpn.emulator()
    require(vpn.shell('getprop ro.build.version.sdk').strip() == b'34'
            and vpn.shell('getprop ro.product.cpu.abi').strip() == b'x86_64'
            and vpn.shell('am get-current-user').strip() == b'0'
            and vpn.shell('id -u').strip() == b'2000', 'Expected Android 14 x86_64 shell, user 0')
    uid = probe_uid()
    with capture(args.pcap) as (server, stream):
        original = vpn.exercise
        try:
            # Keep the existing install guards, synthetic profile and cleanup.
            vpn.exercise = lambda *a, **kw: exercise(
                server, stream, uid, require_ipv6_direct=args.require_ipv6_direct)
            vpn.run(argparse.Namespace(apk=args.apk, transports=None, hy2=False, xhttp=None,
                                       wifi_cycle=False, cellular_cycle=False))
        finally:
            vpn.exercise = original


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--require-ipv6-direct', action='store_true',
                        help='require direct IPv6 SYNs without VPN and with the probe UID excluded')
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
