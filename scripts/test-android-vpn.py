#!/usr/bin/env python3
"""Exercise the debug APK on the disposable VelumLab emulator only."""
import argparse
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import signal
import ssl
import subprocess
import sys
import time
from urllib.parse import parse_qs, urlsplit
import xml.etree.ElementTree as ET
import zipfile

PACKAGE = 'app.velum'
SERIAL = 'emulator-5560'
NONCE = b'velum-android-test'
IPV4, IPV6 = '198.51.100.10', '2001:db8::10'
UI_FILE = f'/data/local/tmp/vl-{secrets.token_hex(8)}.xml'
TRANSPORT_ROWS = ('Vision', 'VelumXHTTP', 'VelumHY2')
UI_MARKERS = ('Серверы', 'Отключить VPN', 'Сортировка', 'Пинг TCP',
              'VPN', 'Настройки', 'Подключить VPN', 'Подключение',
              'Профили маршрутизации', 'Приложения VPN', 'Сервер DNS',
              'Rejected', 'VelumBackup', 'VelumLab', *TRANSPORT_ROWS)


class Failure(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Failure(reason)


def isolation():
    # USER_NS_INIT_INO and NET_NS_INIT_INO from Linux uapi/linux/nsfs.h.
    require(sys.platform == 'linux'
            and os.stat('/proc/self/ns/user').st_ino != 0xEFFFFFFD
            and os.stat('/proc/self/ns/net').st_ino != 0xEFFFFFF9,
            'Refusing to run outside private Linux user and network namespaces')
    require(not any(key.startswith(('ADB_SERVER_', 'ANDROID_ADB_SERVER_'))
                    or key in ('ANDROID_SERIAL', 'ADBHOST', 'ADB_HOST', 'ADB_PORT', 'ADB_SOCKET')
                    for key in os.environ), 'Refusing ADB environment overrides')
    interfaces = json.loads(subprocess.check_output(
        ['ip', '-j', 'link', 'show'], timeout=5, stderr=subprocess.DEVNULL))
    require([link['ifname'] for link in interfaces] == ['lo'] and 'UP' in interfaces[0]['flags'],
            'Expected an isolated network with only an active lo')


def adb(*args, data=b'', timeout=15):
    # No shell on the host. Do not copy stderr, UI dumps or profile payloads to logs.
    result = subprocess.run(['adb', '-s', SERIAL, *args], input=data, capture_output=True,
                            timeout=timeout)
    require(result.returncode == 0, f'adb {args[0]} failed (exit {result.returncode})')
    return result.stdout


def shell(command, **kwargs):
    return adb('shell', '-T', command, **kwargs)


def emulator():
    require(shell('getprop ro.kernel.qemu').strip() == b'1' and
            shell('getprop ro.boot.qemu.avd_name').strip() == b'VelumLab',
            'Expected a disposable VelumLab emulator on port 5560')


def lab_ca(value):
    # Never follow a host path supplied by the fixture or send private keys.
    require(len(value) <= 8192 and re.fullmatch(
        r'-----BEGIN CERTIFICATE-----\n[A-Za-z0-9+/=\n]+\n-----END CERTIFICATE-----\n', value),
        'Expected exactly one PEM certificate')
    store = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    store.load_verify_locations(cadata=value)
    roots = store.get_ca_certs(binary_form=True)
    require(len(roots) == 1, 'Expected one lab CA')
    return ssl.DER_cert_to_PEM_cert(roots[0]).encode('ascii')


def reality_fixture(fixture, name):
    uri = fixture.get(name)
    port = 19447 if name == 'xhttp' else 19444
    require(isinstance(uri, str) and re.fullmatch(
        r'vless://[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}'
        rf'@10\.0\.2\.2:{port}\?[!-~]+', uri), 'Expected a local Reality fixture')
    endpoint = urlsplit(uri)
    require('#' not in uri, 'Unexpected fragment in fixture')
    try:
        query = parse_qs(endpoint.query, keep_blank_values=True, strict_parsing=True, max_num_fields=10)
    except ValueError:
        raise Failure('Invalid lab query') from None
    key = query.pop('pbk', [])
    short_id = query.pop('sid', [])
    require(len(key) == 1 and re.fullmatch(r'[A-Za-z0-9_-]{43}', key[0])
            and len(short_id) == 1 and re.fullmatch(r'(?:[a-fA-F0-9]{2}){1,8}', short_id[0]),
            'Invalid Reality fixture parameters')
    expected = {'security': ['reality'], 'sni': ['localhost'], 'fp': ['chrome']}
    if name == 'xhttp':
        expected.update(type=['xhttp'], mode=['auto'], path=['/xhttp-test'])
    else:
        expected.update(type=['tcp'], flow=['xtls-rprx-vision'])
    require(query.pop('encryption', ['none']) == ['none'] and query == expected,
            'Unexpected lab transport, SNI or flow')
    nonce = fixture.get('nonce')
    require(isinstance(nonce, str) and re.fullmatch(r'[A-Za-z0-9._-]{1,128}', nonce)
            and nonce.encode('ascii') != NONCE, 'Each transport must have its own HTTP response')
    return uri, nonce.encode('ascii')


def xhttp_fixture(path):
    fixture = json.loads(path.read_bytes())
    require(set(fixture) == {'xhttp', 'nonce'}, 'Expected XHTTP fixture and nonce')
    return reality_fixture(fixture, 'xhttp')


def profiles(transports, hy2=False, xhttp=None):
    items = [{'name': name, 'uri': f'socks5://10.0.2.2:19080#{name}'}
             for name in ('VelumLab', 'VelumBackup')]
    items.append({'name': 'Rejected', 'uri': 'socks5://172.28.0.1:19080#Rejected'})
    nonce = NONCE
    lab = None
    require(not hy2 or transports, '--hy2 requires --transports')
    if xhttp:
        require(not transports, 'Run XHTTP separately from Vision and Hysteria2')
        uri, nonce = xhttp_fixture(xhttp)
        items.append({'name': 'VelumXHTTP', 'uri': uri})
    if transports:
        fixture = json.loads(transports.read_bytes())
        uri, nonce = reality_fixture(fixture, 'vision')
        items.append({'name': 'Vision', 'uri': uri})
        if hy2:
            uri = fixture['hy2']
            require(re.fullmatch(r'hy2://[a-f0-9]{40}@10\.0\.2\.2:19443\?sni=localhost', uri),
                    'Expected the local Hysteria2 fixture')
            token = fixture.get('hy2_nonce')
            require(isinstance(token, str) and re.fullmatch(r'hy2-[a-f0-9]{32}', token),
                    'Expected a Hysteria2 fixture nonce')
            expected = token.encode('ascii')
            require(expected not in (NONCE, nonce),
                    'Hysteria2 must have its own HTTP response')
            ca, control = lab_ca(fixture['ca_pem']), lab_ca(fixture['control_pem'])
            require(ca != control, 'Expected distinct test roots')
            lab = (ca, control, expected)
            items.append({'name': 'VelumHY2', 'uri': uri})
    settings = {'mode': 'tun', 'mtu': 1400, 'ipv6': True, 'dns': 'udp://192.0.2.53:53'}
    return json.dumps({'version': 1, 'profiles': items, 'selected': 0,
                       'settings': settings}).encode(), nonce, lab


def tunnels():
    devices = shell('cat /proc/net/dev')
    require(re.search(rb'(?m)^\s*lo:', devices), 'Cannot read Android interfaces')
    # /proc/net/dev also includes interfaces that are down.
    return re.findall(rb'(?m)^\s*(tun[0-9]+):', devices)


def expect_tunnels(count):
    deadline = time.monotonic() + 12
    while len(tunnels()) != count:
        require(time.monotonic() < deadline, f'Expected {count} TUN interface(s)')
        time.sleep(.3)


def http(address, expected=NONCE, *, wrong_ca=False, offline_tun=False, xhttp=False):
    # Keep nc's status separate from adb transport failures for the negative control.
    challenge = secrets.token_hex(16).encode('ascii') if xhttp else b''
    path = b'/probe/' + challenge if xhttp else b'/'
    request = b'GET ' + path + b' HTTP/1.1\r\nHost: velum.test\r\nConnection: close\r\n\r\n'
    # Keep stdin open until the HTTP server closes the connection.
    # communicate(input=...) sends an early TCP FIN. A Vision server can
    # already have handled GET when that FIN cancels the response.
    command = f"toybox nc -w 5 {address} 18080; printf '\\nNC=%s' \"$?\""
    with subprocess.Popen(['adb', '-s', SERIAL, 'shell', '-T', command],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as client:
        try:
            client.stdin.write(request)
            client.stdin.flush()
            # The isolated fixture returns a fixed response under 1 KiB.
            require(client.wait(timeout=12) == 0, 'adb transport failed')
            response = client.stdout.read()
        finally:
            if client.poll() is None:
                client.kill()
                client.wait()
    payload, marker, code = response.rpartition(b'\nNC=')
    require(marker and code.isdigit(), 'Missing nc exit status')
    if offline_tun:
        # A local TCP stack can acknowledge SYN before a physical network is
        # available. Require zero response bytes and verify both uplinks are
        # absent independently. Keep the no-TUN negative control stricter.
        require(code in (b'0', b'1') and not payload, 'Unexpected HTTP response while offline')
        expect_tunnels(1)
        require(not {'MOBILE', 'WIFI'}.intersection(uplinks()), 'Unexpected uplink during outage')
        print(f'PASS no HTTP response while offline {address}', flush=True)
        return
    if wrong_ca:
        # The TUN may accept TCP locally and close it on the subsequent QUIC
        # handshake error. A clean EOF (nc=0) is possible even with no HTTP.
        require(code in (b'0', b'1') and not payload, 'Unexpected HTTP data with unrelated CA')
        print(f'PASS no HTTP response with unrelated CA {address}', flush=True)
        return
    if expected is None:
        require(0 < int(code) < 126 and not payload, f'Unexpected connectivity without VPN: {address}')
        print(f'PASS blocked without VPN {address}', flush=True)
        return
    header, separator, body = payload.partition(b'\r\n\r\n')
    require(code == b'0' and re.match(rb'HTTP/1\.[01] 200(?: |$)', header)
            and separator and body == expected, f'HTTP fixture mismatch: {address}')
    if xhttp:
        require(b'X-Velum-Probe: ' + challenge in header.split(b'\r\n'), 'Missing fresh XHTTP response')
    print(f'PASS HTTP {address}', flush=True)


def label(node):
    lines = (node.get('content-desc') or node.get('text') or '').splitlines()
    return lines[0] if lines else ''


def wait_ui(*labels, resource=None, system=False, timeout=30, package=None, unique=False,
            alternative_targets=(), on_missing=None, absent=()):
    require(not alternative_targets or (len(labels) == 1 and resource is None),
            'Alternative UI targets require a single primary label')
    deadline = time.monotonic() + timeout
    observation = 'no readable hierarchy'
    while time.monotonic() < deadline:
        # A window transition can make the hierarchy temporarily unavailable.
        xml = shell(f'uiautomator dump {UI_FILE} >/dev/null && cat {UI_FILE}; rm -f {UI_FILE}')
        try:
            root = ET.fromstring(xml)
        except ET.ParseError:
            time.sleep(.3)
            continue
        nodes = [node for node in root.iter('node')
                 if (node.get('package') != PACKAGE) == system
                 and (package is None or node.get('package') == package)]
        # Never include arbitrary labels, descriptions or profile data in logs.
        visible = {label(node) for node in nodes}
        found = [name in visible for name in labels]
        known = [name for name in UI_MARKERS if name in visible]
        observation = f'inScope={bool(nodes)} expected={found} known={known}'
        if (alternative_targets or all(found)) and visible.isdisjoint(absent):
            matches = [node for node in nodes if (
                node.get('resource-id', '').endswith(resource) if resource
                else label(node) in (labels[0], *alternative_targets))]
            if matches:
                require(not unique or len(matches) == 1, 'Ambiguous UI target')
                return matches[0]
        if on_missing and on_missing(nodes):
            on_missing = None  # At most one gesture, then require a fresh match.
        time.sleep(.3)
    targets = [name if name in UI_MARKERS else '<label>' for name in labels]
    raise Failure('Timed out waiting for ' + ('<resource>' if resource else ', '.join(targets))
                  + ' ' + observation)


def control_center(node):
    bounds = re.fullmatch(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]', node.get('bounds', ''))
    require(bounds and node.get('enabled') == 'true', 'Expected an enabled UI control')
    left, top, right, bottom = map(int, bounds.groups())
    require(right > left and bottom > top, 'Empty tap target')
    return (left + right) // 2, (top + bottom) // 2


def tap(node):
    x, y = control_center(node)
    shell(f'input tap {x} {y}')


def active(name, *extra):
    wait_ui('Отключить VPN', 'Туннель запущен', name, *extra)
    expect_tunnels(1)
    print(f'PASS active {name}', flush=True)


def switch(name):
    tab = wait_ui('Серверы', 'Отключить VPN', unique=True)
    tap(tab)

    def back_to_top(nodes):
        # MobileServers restores its scroll offset across tab changes. The
        # name-sorted list starts with Rejected. Only drag a confirmed lower
        # viewport, never the active profile on the home screen.
        if any(label(node) == 'Отключить VPN' for node in nodes):
            return False
        rows = [node for node in nodes if label(node) == 'VelumLab']
        if not rows or not any(label(node) in TRANSPORT_ROWS for node in nodes):
            return False
        require(len(rows) == 1, 'Ambiguous server list anchor')
        x, _ = control_center(rows[0])
        _, bottom = control_center(tab)
        shell(f'input swipe {x} {bottom * 2 // 5} {x} {bottom} 400')
        return True

    if name in TRANSPORT_ROWS:
        # Flutter lists expose only visible rows to uiautomator. Anchor
        # on the second fixture and require its neighbour so we cannot
        # swipe the similarly named current profile on the home screen.
        anchor = wait_ui('VelumBackup', 'Rejected', unique=True, on_missing=back_to_top)
        x, y = control_center(anchor)
        shell(f'input swipe {x} {y} {x} {y // 2} 400')
        tap(wait_ui(name, 'VelumLab', unique=True))
        return
    other = 'VelumBackup' if name == 'Rejected' else 'Rejected'
    tap(wait_ui(name, other, unique=True, on_missing=back_to_top))


def restore_wifi():
    emulator()
    require(b'Wifi is enabled' in shell('cmd wifi status'), 'Expected Wi-Fi on VelumLab')
    original = tunnels()
    try:
        shell('svc wifi disable')
        wait_ui('Повторное подключение…', 'Отключить VPN')
        require(tunnels() == original, 'TUN lost during network outage')
    finally:
        emulator()
        shell('svc wifi enable')
    active('VelumBackup')
    require(tunnels() == original, 'TUN changed during recovery')
    for address in (IPV4, IPV6, 'velum.test'):
        http(address)
    print('PASS Wi-Fi outage and recovery', flush=True)


def uplink_state(links):
    # Only booleans and known transport names. Never print dumpsys, an
    # interface identifier, a network name or an arbitrary Android string.
    via = next((name for name in ('WIFI', 'MOBILE') if name in links
                and links.get('under') == '[' + links[name] + ']'), 'unknown')
    if links.get('under') == '[]':
        via = 'empty'
    return ' '.join(f'{name}={name in links}' for name in ('WIFI', 'MOBILE', 'VPN')) + ' via=' + via


def uplinks():
    # API 34 AOSP. Never log dumpsys output (SSIDs and other private data).
    result = {}
    for line in shell('dumpsys connectivity').decode().splitlines():
        # A registered, CONNECTED VPN can have an empty underlying list
        # while the old network is gone and the new one is not ready yet.
        # [] proves neither Wi-Fi nor mobile. Keep the actual network ID
        # so the outage check can still reject a missing or replaced VPN.
        match = re.search(r'NetworkAgentInfo\{network\{(\d+)\}.*?ni\{(MOBILE|WIFI|VPN)'
                          r'.*? CONNECTED .*?UnderlyingNetworks: (Null|\[\d*\])', line)
        if match:
            number, transport, underlying = match.groups()
            require(transport not in result, 'Ambiguous Android network selection')
            result[transport] = number
            if transport == 'VPN':
                result['under'] = underlying
    state = uplink_state(result)
    if state != getattr(uplinks, 'previous', None):
        print('OBSERVED Android networks', state, flush=True)
        uplinks.previous = state
    return result


def counters():
    rows = (line.split() for line in shell('cat /proc/net/dev').decode().splitlines()[2:])
    return {row[0].rstrip(':'): (int(row[1]), int(row[9])) for row in rows}


def require_hspa():
    require(shell('getprop gsm.sim.state').strip() in (b'READY', b'LOADED')
            and shell('getprop gsm.network.type').strip() == b'HSPA',
            'Expected an active HSPA modem on the disposable AVD')


def sni_count(witness):
    require(witness.is_file() and not witness.is_symlink(),
            'Start the isolated XHTTP fixture with --observe-sni')
    with witness.open('rb') as log:
        data = log.read(65537)
    require(len(data) <= 65536 and not data.strip(b'+'), 'Unexpected XHTTP ClientHello SNI')
    return len(data)


def xhttp_outage(original, original_tun, probe, witness):
    def offline():
        status = uplinks()
        require(status.get('VPN') == original['VPN'] and tunnels() == [original_tun],
                'VPN or TUN changed during XHTTP outage')
        return not {'MOBILE', 'WIFI'}.intersection(status)

    emulator()
    require('MOBILE' in uplinks(), 'Expected cellular data before XHTTP outage')
    try:
        shell('svc data disable')
        try:
            shell('svc wifi disable')
            deadline = time.monotonic() + 35
            while not offline():
                require(time.monotonic() < deadline, 'Both Android uplinks must disappear')
                time.sleep(1)
            for address in (IPV4, IPV6):
                http(address, offline_tun=True, xhttp=True)
                require(offline(), 'Uplink returned during XHTTP outage')
            previous = sni_count(witness)
        finally:
            emulator()
            shell('svc wifi enable')
        # Keep mobile off until fresh traffic proves the Wi-Fi recovery.
        probe('WIFI', 'wlan0', previous, recovered=True)
    finally:
        emulator()
        shell('svc data enable')


def cellular_cycle(nonce, *, traffic=None, xhttp=None, hspa=False, hy2=False, witness=None,
                   before_switch=None):
    require(sum((traffic is not None, xhttp is not None, hy2)) <= 1, 'Conflicting handover probes')
    require(not hspa or traffic is not None, 'HSPA handover requires the WireGuard traffic probe')
    require(witness is None or xhttp is not None, 'SNI observation requires XHTTP')
    strict = xhttp is not None or hspa or hy2
    protocol = 'WireGuard' if hspa else 'Hysteria2' if hy2 else 'XHTTP'
    emulator()
    original = uplinks()
    require(all(key in original for key in ('VPN', 'MOBILE', 'WIFI')),
            'Need Android 14 Wi-Fi and active cellular emulation')
    expect_tunnels(1)
    original_tun, = tunnels()
    tunnel = original_tun.decode('ascii')

    def probe(transport, interface, previous=0, *, recovered=False):
        deadline = time.monotonic() + 35
        while time.monotonic() < deadline:
            status = uplinks()
            if strict:
                require(status.get('VPN') == original['VPN'] and tunnels() == [original_tun],
                        f'VPN or TUN changed during {protocol} handover')
            if (transport in status and status.get('under') == '[' + status[transport] + ']'
                    and (not strict or transport != 'MOBILE' or 'WIFI' not in status)):
                break
            time.sleep(1)
        else:
            raise Failure('No VPN handover to ' + transport)
        require(status['VPN'] == original['VPN'], 'VPN network changed during handover')
        expect_tunnels(1)
        if hspa or (witness is not None and not recovered):
            require_hspa()
        before = counters()
        if xhttp is not None:
            for address in (IPV4, IPV6):
                http(address, nonce, xhttp=True)
        elif traffic is None:
            for address in (IPV4, IPV6):
                http(address, nonce)
        else:
            traffic()
        after = counters()
        if xhttp is not None:
            expect_xhttp_active(*xhttp, interface=interface)
        if hspa or (witness is not None and not recovered):
            require_hspa()
        if strict:
            current = uplinks()
            require(tunnels() == [original_tun] and current.get('VPN') == original['VPN']
                    and current.get(transport) == status[transport] and current.get('under') == status['under']
                    and (transport != 'MOBILE' or 'WIFI' not in current),
                    f'VPN, TUN or uplink changed during {protocol} traffic')
        for name in (interface, tunnel):
            require(all(a > b for a, b in zip(after[name], before[name])),
                    'No bidirectional traffic on ' + name)
        if witness is not None:
            current_count = sni_count(witness)
            require(current_count > previous, 'No fresh XHTTP ClientHello on ' + transport)
            print('PASS XHTTP ClientHello SNI localhost on',
                  'HSPA' if transport == 'MOBILE' else 'Wi-Fi', flush=True)
        print('PASS active uplink', transport, status[transport], flush=True)

    if witness is not None and before_switch is None:
        before_switch = sni_count(witness)
    probe('WIFI', 'wlan0', before_switch)
    previous = sni_count(witness) if witness is not None else 0
    try:
        shell('svc wifi disable')
        probe('MOBILE', 'eth0', previous)
        if witness is not None:
            previous = sni_count(witness)
    finally:
        emulator()
        shell('svc wifi enable')
    probe('WIFI', 'wlan0', previous)
    if witness is not None:
        xhttp_outage(original, original_tun, probe, witness)
        print('PASS XHTTP dual-stack Wi-Fi recovery after both uplinks disappeared', flush=True)


def vision_state(uri):
    # Both Flutter's selection and the service's restart request must survive.
    # Never include either private document in diagnostics.
    store = json.loads(shell('run-as app.velum cat no_backup/profiles.json'))
    session = json.loads(shell('run-as app.velum cat no_backup/vpn-session.json'))
    index = store['selected']
    require(type(index) is int and 0 <= index < len(store['profiles'])
            and store['profiles'][index]['uri'] == uri, 'Vision selection was not preserved')
    require(session['uri'] == uri, 'Unexpected VPN restart profile')
    network = uplinks().get('VPN')
    devices = tunnels()
    require(network and len(devices) == 1, 'Expected one active Vision VPN')
    return network, devices, session


def exercise_vision(uri, nonce):
    switch('Vision')
    active('Vision')
    original = vision_state(uri)
    for rejected in (False, True):
        if rejected:
            switch('Rejected')
            active('Vision', 'Настройки сервера отклонены ядром.')
        # Unique names prevent either Android or the core from answering
        # from a previous lookup. Only the Vision peer can resolve them.
        for address in (IPV4, IPV6, secrets.token_hex(8) + '.vision.test'):
            http(address, nonce)
        require(vision_state(uri) == original, 'Vision VPN or restart request changed')
    print('PASS Vision selection, restart request, VPN, dual-stack HTTP and DNS after rejection', flush=True)


def exercise_hy2(lab, vision_nonce, *, cellular=False):
    ca, control, expected = lab
    original = tunnels()
    # A fresh service session reads the new root on every profile change.
    # Bracket the negative control with two successful uses of the same URI.
    for index, root in enumerate((ca, control, ca)):
        if index:
            switch('Vision')
            active('Vision')
            http(IPV4, vision_nonce)
        shell("run-as app.velum sh -c 'umask 077; cat >no_backup/velum-hy2-lab-ca.pem'", data=root)
        switch('VelumHY2')
        active('VelumHY2')
        require(tunnels() == original, 'TUN changed during Hysteria2 switch')
        for address in (IPV4, IPV6):
            http(address, expected, wrong_ca=root == control)
    print('PASS Hysteria2 trusted CA, unrelated CA and recovery', flush=True)
    if cellular:
        # Keep the recovered session on the trusted root throughout both transitions.
        cellular_cycle(expected, hy2=True)
        require(tunnels() == original, 'TUN changed during Hysteria2 handover')
        print('PASS Hysteria2 dual-stack HTTP over Wi-Fi, mobile and Wi-Fi', flush=True)


def app_tcp(uid, *, interface=None):
    # Read as the ordinary ADB shell. Do not retain or print other apps' rows.
    if interface is not None:
        require(interface in ('wlan0', 'eth0'), 'Unknown XHTTP uplink')
        addresses = re.findall(rb'\binet ([0-9.]+)/', shell(f'ip -4 addr show dev {interface}'))
        require(len(addresses) == 1, 'Expected one IPv4 address on the XHTTP uplink')
        source = ipaddress.IPv4Address(addresses[0].decode('ascii')).packed[::-1].hex().upper().encode()
    tables = shell('cat /proc/net/tcp /proc/net/tcp6 2>/dev/null || echo UNAVAILABLE')
    if b'UNAVAILABLE' in tables or tables.count(b'local_address') != 2:
        return None
    listeners = set()
    established = 0
    # 10.0.2.2:19447 in Linux /proc/net/tcp and IPv4-mapped tcp6 on x86_64.
    endpoints = (b'0202000A:4BF7', b'0000000000000000FFFF00000202000A:4BF7')
    for row in tables.splitlines():
        fields = row.split()
        if not fields or fields[0] == b'sl':
            continue
        require(len(fields) >= 8 and fields[7].isdigit(), 'Unexpected Android TCP table format')
        if fields[7] != uid:
            continue
        if fields[3] == b'0A':
            listeners.add(fields[1])
        elif fields[3] == b'01' and fields[2].upper() in endpoints:
            if interface is not None:
                require(fields[1].split(b':')[0].upper() in (source, b'0000000000000000FFFF0000' + source),
                        'XHTTP connection on unexpected uplink')
            established += 1  # TIME_WAIT (06) is already closed.
    return listeners, established


def expect_xhttp_idle(uid, baseline=None, *, required=False):
    deadline = time.monotonic() + 5
    while True:
        snapshot = app_tcp(uid)
        if snapshot is None and baseline is None:
            require(not required, 'XHTTP handover requires readable Android TCP tables')
            print('SKIP XHTTP LISTEN and ESTABLISHED checks: Android TCP tables unavailable to shell', flush=True)
            return None
        require(snapshot is not None, 'Lost access to Android TCP tables')
        current, established = snapshot
        if not established and (baseline is None or not current - baseline):
            if baseline is not None:
                print('PASS XHTTP listener closed', flush=True)
            print('PASS no XHTTP ESTABLISHED connections to 10.0.2.2:19447', flush=True)
            return current
        if time.monotonic() >= deadline:
            require(not established, f'Velum still has {established} ESTABLISHED XHTTP connection(s)')
            raise Failure('XHTTP left a local TCP listener open')
        time.sleep(.25)


def expect_xhttp_active(uid, baseline, *, interface=None):
    snapshot = app_tcp(uid, interface=interface)
    require(snapshot is not None, 'Lost access to Android TCP tables')
    added = snapshot[0] - baseline
    require(len(added) == 1 and re.fullmatch(rb'0100007F:[0-9A-Fa-f]{4}', next(iter(added))),
            'Expected one new Velum TCP listener on 127.0.0.1')
    if interface is not None:
        require(snapshot[1] > 0, 'No ESTABLISHED XHTTP connection on the selected uplink')
    print('PASS XHTTP loopback listener', flush=True)


def exercise_xhttp(nonce, *, cellular=False, witness=None):
    original = tunnels()
    require(len(original) == 1, 'Expected one active SOCKS tunnel')
    uid = shell('run-as app.velum id -u').strip()
    require(uid.isdigit(), 'Cannot identify Velum UID')
    if witness is not None:
        cellular = True
    baseline = expect_xhttp_idle(uid, required=cellular)
    # Xray itself probes the REALITY target at startup. Check every name, but
    # only a hello after this point can be evidence for the Android client.
    before_switch = sni_count(witness) if witness is not None else None

    for index, name in enumerate(('VelumXHTTP', 'VelumBackup', 'VelumXHTTP')):
        switch(name)
        active(name)
        require(tunnels() == original, 'TUN changed during XHTTP switch')
        if cellular and index == 0:
            cellular_cycle(nonce, xhttp=(uid, baseline), witness=witness,
                           before_switch=before_switch)
            require(tunnels() == original, 'TUN changed during XHTTP handover')
            print('PASS XHTTP Reality dual-stack HTTP over Wi-Fi, mobile and Wi-Fi', flush=True)
            continue
        xhttp = name == 'VelumXHTTP'
        for address in (IPV4, IPV6):
            http(address, nonce if xhttp else NONCE)
        if baseline is None:
            continue
        if xhttp:
            expect_xhttp_active(uid, baseline)
        else:
            expect_xhttp_idle(uid, baseline)
    print('PASS XHTTP Reality, SOCKS and XHTTP again on one TUN', flush=True)
    return uid, baseline


def exercise(vision, nonce, wifi, cellular, lab, xhttp=False, *, hy2_cellular=False, witness=None):
    tap(wait_ui('Подключить VPN', 'VelumLab'))
    tap(wait_ui('Connection request', resource='android:id/button2', system=True))
    wait_ui('Android не разрешил подключение VPN.', 'Подключить VPN')
    expect_tunnels(0)
    print('PASS consent declined', flush=True)
    tap(wait_ui('Подключить VPN'))
    tap(wait_ui('Connection request', resource='android:id/button1', system=True))
    if int(shell('getprop ro.build.version.sdk')) >= 33:
        button = wait_ui(resource=':id/permission_allow_button', system=True)
        require(button.get('package') in ('com.android.permissioncontroller',
                                          'com.google.android.permissioncontroller'),
                'Unexpected permission dialog')
        tap(button)
    active('VelumLab')
    for address in (IPV4, IPV6, 'velum.test'):
        http(address)

    switch('Rejected')
    active('VelumLab', 'Настройки сервера отклонены ядром.')
    http(IPV4)
    # Let the error snackbar uncover the navigation bar.
    time.sleep(4)
    switch('VelumBackup')
    active('VelumBackup')
    http(IPV4)
    if wifi:
        restore_wifi()
    if vision:
        exercise_vision(vision, nonce)
        if lab and not cellular:
            # Let the rejection snackbar uncover the Servers tab.
            time.sleep(4)
    if cellular and not xhttp:
        cellular_cycle(nonce)
    if lab:
        exercise_hy2(lab, nonce, cellular=hy2_cellular)
    if xhttp:
        uid, baseline = exercise_xhttp(nonce, cellular=cellular, witness=witness)
    tap(wait_ui('Отключить VPN'))
    wait_ui('VPN выключен', 'Подключить VPN')
    expect_tunnels(0)
    if xhttp and baseline is not None:
        expect_xhttp_idle(uid, baseline)
    http(IPV4, None)


def run(args):
    isolation()
    payload, nonce, lab = profiles(args.transports, args.hy2, args.xhttp)
    witness = None
    if getattr(args, 'xhttp_mobility', False):
        witness = args.xhttp.with_name(args.xhttp.name + '.sni')
        sni_count(witness)  # Reject an absent witness or unexpected SNI before installing.
    vision = next((row['uri'] for row in json.loads(payload)['profiles'] if row['name'] == 'Vision'), None)
    require(bool(vision) == bool(args.transports), 'Missing Vision fixture')
    with zipfile.ZipFile(args.apk) as apk:
        kernel = 'assets/flutter_assets/kernel_blob.bin'
        require(kernel in apk.namelist(), 'Expected a Flutter debug APK')
        require(b'velum-subscription-lab.pem' not in apk.read(kernel),
                'Use the standard app entry point, not the subscription lab APK')
        manifest = apk.read('AndroidManifest.xml')
        require(any(PACKAGE.encode(codec) in manifest for codec in ('utf-8', 'utf-16le')),
                'Expected the Velum package in AndroidManifest.xml')
        if lab:
            require(b'velum-hy2-lab-ca.pem' in apk.read('lib/x86_64/libvelum.so'),
                    'Hysteria2 requires the separate VelumLab build')
    emulator()
    packages = shell('pm list packages -u').splitlines()
    require(b'package:android' in packages and b'package:app.velum' not in packages,
            'Cannot confirm absence of app.velum')
    require(not tunnels(), 'Existing TUN interface on emulator')
    print('Installing debug APK on disposable VelumLab', flush=True)
    result = adb('install', '-t', str(args.apk.resolve()), timeout=120)
    require(b'Success' in result.splitlines(), 'Installation not confirmed')
    # Never uninstall on a failed or ambiguous installation.
    try:
        shell("run-as app.velum sh -c 'mkdir -p no_backup && cat >no_backup/profiles.json'",
              data=payload)
        shell('am start -W -n app.velum/.MainActivity', timeout=45)
        exercise(vision, nonce, args.wifi_cycle, args.cellular_cycle, lab,
                 xhttp=args.xhttp is not None, hy2_cellular=getattr(args, 'hy2_cellular_cycle', False),
                 witness=witness)
    finally:
        emulator()
        try:
            shell(f'rm -f {UI_FILE}')
        finally:
            result = adb('uninstall', PACKAGE, timeout=45)
            require(b'Success' in result.splitlines(), 'Uninstall not confirmed')
            print('Removed app.velum', flush=True)
    print('PASS Android VPN', flush=True)


def interrupt(signum, frame):
    raise KeyboardInterrupt


def parse_options(argv):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True,
                        help='confirm that VelumLab on emulator-5560 is disposable')
    parser.add_argument('--apk', type=Path, required=True)
    fixtures = parser.add_mutually_exclusive_group()
    fixtures.add_argument('--transports', type=Path, help='private local Vision and Hysteria2 fixture JSON')
    fixtures.add_argument('--xhttp', type=Path, help='separate local XHTTP Reality fixture JSON')
    parser.add_argument('--hy2', action='store_true', help='test Hysteria2 with the isolated lab APK and --transports')
    change = parser.add_mutually_exclusive_group()
    change.add_argument('--wifi-cycle', action='store_true',
                        help='exercise a Wi-Fi-only outage inside the isolated emulator')
    change.add_argument('--cellular-cycle', action='store_true',
                        help='exercise Wi-Fi to cellular and back on the Android 14 AVD')
    change.add_argument('--hy2-cellular-cycle', action='store_true',
                        help='exercise Wi-Fi to cellular and back after --hy2 trusted CA recovery')
    change.add_argument('--xhttp-mobility', action='store_true',
                        help='check XHTTP on Wi-Fi, HSPA and after outage with --observe-sni')
    options = parser.parse_args(argv)
    if options.xhttp_mobility and (not options.xhttp or options.hy2):
        parser.error('--xhttp-mobility requires --xhttp without --hy2')
    if options.hy2_cellular_cycle and not (options.hy2 and options.transports):
        parser.error('--hy2-cellular-cycle requires --hy2 and --transports')
    return parser, options


if __name__ == '__main__':
    parser, options = parse_options(sys.argv[1:])
    signal.signal(signal.SIGTERM, interrupt)
    try:
        run(options)
    except Failure as error:
        parser.exit(1, f'FAIL {error}\n')
    except KeyboardInterrupt:
        parser.exit(130, 'Interrupted. Check the disposable emulator.\n')
    except (OSError, ValueError, TypeError, KeyError, AttributeError,
            subprocess.SubprocessError, zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check prerequisites and the disposable emulator.\n')
