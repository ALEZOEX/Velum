#!/usr/bin/env python3
"""Exercise real Hysteria2, Vision and XHTTP tunnels in disposable Linux network namespaces."""
import argparse
import base64
import contextlib
import hashlib
import http.client
import http.server
import ipaddress
import json
import os
import runpy
from pathlib import Path
import secrets
import select
import shutil
import signal
import socket
import socketserver
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

ROOT = Path(__file__).resolve().parent.parent
CORE = Path(os.environ.get('VELUM_TEST_CORE', ROOT / 'bin/sing-box'))
DAEMON = Path(os.environ.get('VELUM_TEST_DAEMON', ROOT / 'bin/velumd'))
XRAY = ROOT / 'bin/xray'
HTTP = urllib.request.build_opener(urllib.request.ProxyHandler({}))
STATUS_INTERVAL_MS = 50
API_TIMEOUT = 20
SWITCH_HTTP_TIMEOUT = 12
PROCESS_PROBE_TIMEOUT = 16
GEO_DEFAULT = '45a96d80ce08dff8da0a4b8e3832ca5c6ebf0088'
GEO_REVIEWED = '3136ff1071dc3189e43f31912dce6e48b63610ad'
# Added and removed RU prefixes. Both destinations live on the isolated peer's lo.
GEO_ADDED, GEO_REMOVED = '2.27.74.17', '31.40.201.17'
GAME_GEOSITES = {'riot': 'riotgames.com', 'xbox': 'xbox.com', 'playstation': 'playstation.com'}


def run(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT).strip()


def stop(process):
    if process is not None and process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=8)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def wait_for(check, process=None):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if process is not None and process.poll() is not None:
            raise RuntimeError('Test process exited early')
        try:
            result = check()
            if result:
                return result
        except (OSError, urllib.error.URLError):
            pass
        time.sleep(.1)
    raise TimeoutError('Timed out waiting for test service')


def routing_snapshot():
    result=[]
    for version in ['-4', '-6']:
        for kind in ['rule', 'route']:
            args=['ip', '-j', '-N', version, kind, 'show']
            if kind == 'route': args+=['table', 'all']
            result += [version+kind+json.dumps(x, sort_keys=True) for x in json.loads(run(*args))]
    return sorted(result)


def reverse_path_drops():
    rows=Path('/proc/net/netstat').read_text().splitlines()
    for names, values in zip(rows[::2], rows[1::2]):
        names, values=names.split(), values.split()
        if 'IPReversePathFilter' in names:
            return int(values[names.index('IPReversePathFilter')])
    raise RuntimeError('Kernel lacks reverse path diagnostic counter')


def read_exact(sock, count):
    data=b''
    while len(data)<count:
        part=sock.recv(count-len(data))
        if not part: raise EOFError('Short DNS response')
        data+=part
    return data


def http_proof(address, path, timeout=5):
    host=f'[{address}]' if ':' in address else address
    with HTTP.open(f'http://{host}:8080/{path}', timeout=timeout) as response:
        return json.load(response)


def record_routing(peer_pid, label):
    print('DIAG', label, json.dumps(routing_snapshot()), flush=True)
    for version, target, source in [('-4', '198.19.0.2', '198.18.0.1'), ('-6', 'fd00:19::2', 'fd00:18::1')]:
        for extra in [[], ['oif', 'lab0'], ['from', source]]:
            print('DIAG client route', version, extra, run('ip', version, 'route', 'get', target, *extra), flush=True)
        print('DIAG server return', source, run('nsenter', '-t', str(peer_pid), '-n', '--', 'ip', version, 'route', 'get', source), flush=True)


@contextlib.contextmanager
def capture_packets(folder, peer_pid):
    captures=[]
    try:
        # Ubuntu tcpdump defaults to an unmapped service UID. Keep namespace UID0;
        # the wrapper already isolates user/net/mount/PID and maps no host root.
        for name, prefix in [('client', []), ('peer', ['nsenter', '-t', str(peer_pid), '-n', '--'])]:
            path=folder/(name+'-packets.log')
            with path.open('w') as f:
                process=subprocess.Popen(prefix+['tcpdump', '-Z', 'root', '-l', '-n', '-tt', '-i', 'any', 'tcp port 8080'], stdout=f, stderr=subprocess.STDOUT)
            captures.append((name, process, path))
        time.sleep(.2)
        for _, process, _ in captures:
            if process.poll() is not None: raise RuntimeError('Packet capture failed')
        yield
    finally:
        for name, process, path in captures:
            stop(process)
            print('DIAG packets', name, path.read_text(), flush=True)


class Origin(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def do_GET(self):
        receipts = getattr(self.server, 'receipts', None)
        if self.path.startswith('/route/'):
            receipts = getattr(self.server, 'route_receipts', receipts)
        if receipts:
            with receipts.open('a') as log:
                print(self.path, file=log)
        data = json.dumps({'peer': self.client_address[0], 'path': self.path}).encode()
        self.send_response(200)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


def dns_name(host):
    return b''.join(bytes([len(part)]) + part.encode('ascii') for part in host.split('.')) + b'\0'


def overlap_query(label):
    # Different questions avoid the DNS client's cache and in-flight coalescing.
    return (b'V' + label.encode('ascii') + struct.pack('!HHHHH', 0x100, 1, 0, 0, 0)
            + dns_name(f'overlap-{label}.velum.test') + struct.pack('!HH', 1, 1))


class OverlapResolver(socketserver.BaseRequestHandler):
    def handle(self):
        query, udp = self.request
        folder = self.server.folder
        with (folder / 'queries').open('a') as log:
            print(query.hex(), *self.client_address, file=log)
        if query[12:] != overlap_query('b')[12:]:
            return  # A deliberately expires.
        wait_for((folder / 'release').exists)
        answer = (query[:2] + struct.pack('!HHHHH', 0x8180, 1, 1, 0, 0) + query[12:]
                  + b'\xc0\x0c' + struct.pack('!HHIH', 1, 1, 30, 4) + socket.inet_aton('198.19.0.2'))
        udp.sendto(answer, self.client_address)


def check_dns_overlap(api, folder, baseline):
    folder = folder / 'dns-overlap'
    receipts = folder / 'queries'

    def received(label):
        lines = receipts.read_text().splitlines()
        index = 0 if label == 'a' else 1
        if len(lines) <= index:
            return False
        data, host, port = lines[index].split()
        query = bytes.fromhex(data)
        assert host == '1.1.1.1' and query[12:] == overlap_query(label)[12:], lines
        return port, query[:2]

    def expired():
        return any('exchange failed for overlap-a.velum.test. IN A:' in entry['message']
                   and 'context deadline exceeded' in entry['message'] for entry in api('logs')['entries'])

    result = api('connect', {'uri': 'hy2://velum-local-test@198.18.0.2:8443?sni=localhost',
                             'settings': {'dns': 'udp://1.1.1.1:5353'}})
    assert result['state'] == 'running', result
    target = ('192.0.2.53', 53)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as a, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as b:
        start = time.monotonic()
        a.sendto(overlap_query('a'), target)
        port_a, id_a = wait_for(lambda: received('a'))
        # The pinned core's DNS timeout is 10s. Give B half that budget after A expires.
        time.sleep(5)
        query = overlap_query('b')
        deadline_b = time.monotonic() + 10
        b.sendto(query, target)
        port_b, id_b = wait_for(lambda: received('b'))
        assert port_b == port_a and id_b != id_a, 'Expected two IDs on one upstream UDP socket'
        assert time.monotonic() - start < 10, 'B arrived too late to overlap A'
        wait_for(expired)
        assert time.monotonic() - start >= 9, 'A failed before its expected DNS deadline'
        (folder / 'release').touch()
        remaining = deadline_b - time.monotonic()
        assert remaining > 0, 'B deadline elapsed before receiving the reply'
        b.settimeout(min(5, remaining))
        try:
            answer, sender = b.recvfrom(4096)
        except socket.timeout as error:
            raise AssertionError('No UDP DNS answer for B after A timed out') from error
        assert time.monotonic() < deadline_b, 'Reply arrived after B deadline'
        assert sender == target and answer[:2] == query[:2], 'Wrong sender or DNS ID for B'
        assert answer[2:12] == struct.pack('!5H', 0x8180, 1, 1, 0, 0), answer.hex()
        assert answer[12:len(query)] == query[12:], answer.hex()
        record = answer[len(query):]
        owner = b'\xc0\x0c' if record.startswith(b'\xc0\x0c') else query[12:-4]
        # Allow a rewritten TTL, but require one complete IN A record.
        assert (record.startswith(owner + query[-4:]) and
                record[len(owner) + 8:] == struct.pack('!H', 4) + socket.inet_aton('198.19.0.2')), \
            'Invalid A record for B'
        assert len(receipts.read_text().splitlines()) == 2, 'Unexpected UDP DNS retry'
    assert api('disconnect', {})['state'] == 'disconnected'
    wait_for(lambda: 'velum0' not in run('ip', '-j', 'link'))
    assert routing_snapshot() == baseline, 'Policy rules/routes changed after UDP DNS overlap'
    print('PASS Hysteria2 UDP DNS: B answered on the shared socket after A timed out', flush=True)


def geo_ipv6_probe(dataset):
    # Choose from the daemon-verified catalog so an update cannot silently
    # turn the AAAA-only match into another negative control.
    for cidr in json.loads(dataset.read_bytes())['rules'][0]['ip_cidr']:
        if ':' in cidr:
            return str(next(ipaddress.ip_network(cidr).hosts()))
    raise AssertionError('No IPv6 prefix in geoip:ru')


class DoH(Origin):
    protocol_version = 'HTTP/1.0'

    def do_POST(self):
        query = self.rfile.read(int(self.headers['Content-Length']))
        self.reply(query)

    def do_GET(self):
        encoded = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)['dns'][0]
        self.reply(base64.urlsafe_b64decode(encoded + '=' * (-len(encoded) % 4)))

    def reply(self, query):
        end = 12
        while query[end]:
            end += query[end] + 1
        end += 1
        qtype = struct.unpack('!H', query[end:end + 2])[0]
        question = query[12:end + 4]
        with self.server.doh_log.open('a') as log:
            print(question.lower().hex(), urllib.parse.urlsplit(self.path).path, self.client_address[0], file=log)
        address = {'A': '198.19.0.2', 'AAAA': 'fd00:19::2'}['AAAA' if qtype == 28 else 'A']
        if qtype == 1 and question.lower().startswith(dns_name('geoblock.epicgames.com')):
            address = '2.16.20.1'
        if qtype == 28 and question.lower().startswith(dns_name('geoblock6.epicgames.com')):
            address = (self.server.doh_log.parent / 'geo-aaaa').read_text()
        packed = ipaddress.ip_address(address).packed
        answer = b'\xc0\x0c' + struct.pack('!HHIH', qtype, 1, 30, len(packed)) + packed
        data = query[:2] + struct.pack('!HHHHH', 0x8180, 1, 1, 0, 0) + question + answer
        if question.startswith(b'\x05empty\x05mixed\x04test\0'):
            data = query[:2] + struct.pack('!HHHHH', 0x8180, 1, 0, 0, 0) + question
        if question.startswith(b'\x06failed\x05mixed\x04test\0'):
            data = query[:2] + struct.pack('!HHHHH', 0x8182, 1, 0, 0, 0) + question
        self.send_response(200)
        self.send_header('Content-Type', 'application/dns-message')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def require_isolation(*, is_peer):
    """Reject direct internal invocations before touching the supplied fixture."""
    if sys.platform != 'linux' or not __debug__ or os.geteuid() != 0:
        raise RuntimeError('Run through the Linux user namespace wrapper with assertions enabled')
    # The dynamic-endpoint fixture (F10) uses the same peer with its own wrapper.
    prefix = 'VELUM_NETWORK_HOST_'
    if is_peer and 'VELUM_F10_HOST_NETNS' in os.environ:
        prefix = 'VELUM_F10_HOST_'
    for kind in ('net', 'mnt', 'pid'):
        host = os.environ.get(prefix + kind.upper() + 'NS')
        if not host or os.readlink('/proc/self/ns/' + kind) == host:
            raise RuntimeError(f'Missing or unchanged {kind} namespace')
    if is_peer:
        # Both wrappers run the client as PID 1 and launch the peer with unshare --net.
        if os.getppid() != 1 or os.readlink('/proc/self/ns/net') == os.readlink('/proc/1/ns/net'):
            raise RuntimeError('Peer requires its own network namespace')
    elif os.getpid() != 1:
        raise RuntimeError('Fixture must be PID 1 in its private PID namespace')


def check_domain_dns(api, folder, *, geo=False):
    # Both resolvers use the same test server. Observe the actual path and
    # source IP at the peer, including unwanted lookups before a refusal.
    settings = {'routeMode': 'rules', 'directDns': 'https://1.1.1.1/direct',
                'rules': [{'action': action, 'type': 'domain', 'value': name}
                          for action, name in [('proxy', 'private.order.test'),
                                               ('block', 'blocked.order.test'),
                                               ('direct', 'order.test')]]}
    if geo:
        settings['rules'] = [
            {'type': 'domain', 'value': 'private.epicgames.com', 'action': 'proxy'},
            {'type': 'domain', 'value': 'blocked.epicgames.com', 'action': 'block'},
            {'type': 'geosite', 'value': 'epicgames', 'action': 'direct'}]
    else:
        settings['rules'][:0] = [
            {'type': 'domainExact', 'value': 'only.order.test', 'action': 'proxy'},
            {'type': 'domainExact', 'value': 'deny.order.test', 'action': 'block'},
            {'type': 'domainExact', 'value': 'one.private.order.test', 'action': 'direct'}]
    request = {'uri': 'hy2://velum-local-test@198.18.0.2:8443?sni=localhost',
               'settings': settings}
    assert api('connect', request)['state'] == 'running'
    expected = {}
    cases = [('private', '/dns-query', '1.1.1.1'), ('blocked', None, None),
             ('public', '/direct', '198.18.0.1')]
    if not geo:
        cases.extend([('only', '/dns-query', '1.1.1.1'), ('child.only', '/direct', '198.18.0.1'),
                      ('deny', None, None), ('child.deny', '/direct', '198.18.0.1'),
                      ('one.private', '/direct', '198.18.0.1'), ('child.one.private', '/dns-query', '1.1.1.1')])
    for label, path, source in cases:
        for qtype, address in [(1, '198.19.0.2'), (28, 'fd00:19::2')]:
            fqdn = label + ('.epicgames.com' if geo else '.order.test')
            question = dns_name(fqdn) + struct.pack('!HH', qtype, 1)
            query = b'DO' + struct.pack('!HHHHH', 0x100, 1, 0, 0, 0) + question
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as dns:
                dns.settimeout(8)
                dns.sendto(query, ('192.0.2.53', 53))
                answer = dns.recv(4096)
            assert answer[:2] == b'DO', answer.hex()
            if path:
                assert answer[3] & 15 == 0 and ipaddress.ip_address(address).packed in answer, answer.hex()
            else:
                assert answer[3] & 15 == 5, answer.hex()
            expected[question.hex()] = (label, qtype, [[path, source]] if path else [])
    assert api('disconnect', {})['state'] == 'disconnected'
    # Check after teardown so an upstream lookup after a refused reply also fails.
    log = [line.split() for line in (folder / 'doh.log').read_text().splitlines()]
    for key, (label, qtype, wanted) in expected.items():
        seen = [entry[1:] for entry in log if entry[0] == key]
        assert seen == wanted, (label, qtype, seen)
        print(f'PASS ordered DNS {label} type {qtype}: {seen or "REFUSED, no upstream"}', flush=True)


class RouteEcho(socketserver.BaseRequestHandler):
    def handle(self):
        packet, sock = self.request
        with self.server.receipts.open('a') as log:
            print(packet.hex(), file=log)
        if packet.startswith(b'share:'):
            with self.server.receipts.with_name('udp-share.log').open('a') as log:
                print(packet.hex(), self.client_address[0], file=log)
        reply = packet + self.client_address[0].encode('ascii')
        if packet.startswith(b'delayed:'):
            # Confirm A's route while A is alive. Hold the second response on
            # this same socket until B exclusively owns the former local port.
            barrier = self.server.receipts.with_name(packet.hex())
            sock.sendto(b'ready:' + reply, self.client_address)
            wait_for(barrier.is_file)
            if sock.sendto(reply, self.client_address) != len(reply):
                raise RuntimeError('Short delayed UDP send')
            barrier.with_suffix('.sent').touch()
            return
        sock.sendto(reply, self.client_address)


def check_mixed_destinations(api, folder, baseline, geo=False, game_geosites=()):
    # The same destination over CONNECT must not skip an earlier IP restriction.
    direct = {'198.18.0.1', 'fd00:18::1'}
    proxy = {'198.19.0.2', 'fd00:19::2'}
    server = 'hy2://velum-local-test@198.18.0.2:8443?sni=localhost'

    def connect(host, allowed, dns_path=None, socks=False):
        log = folder / 'doh.log'
        offset = log.stat().st_size
        client = http.client.HTTPConnection('127.0.0.1', 2080, timeout=5)
        if socks:
            client.connect()
            sock = client.sock
            sock.sendall(b'\x05\x01\x00')
            assert read_exact(sock, 2) == b'\x05\x00'
            name = host.encode('ascii')
            sock.sendall(b'\x05\x01\x00\x03' + bytes([len(name)]) + name + struct.pack('!H', 8080))
            header = read_exact(sock, 4)
            assert header[:3] == b'\x05\x00\x00', header
            read_exact(sock, {1: 4, 4: 16}[header[3]] + 2)
        else:
            client.set_tunnel(host, 8080)
        try:
            client.request('GET', '/mixed', headers={'Host': host})
            reply = json.load(client.getresponse())
        except (ConnectionResetError, ConnectionRefusedError, http.client.RemoteDisconnected):
            if allowed:
                raise
        else:
            assert reply['peer'] in allowed, (host, allowed, reply)
        finally:
            client.close()
        events = [line.split() for line in log.read_bytes()[offset:].decode().splitlines()]
        expected = [] if not dns_path else [(dns_path, 1), (dns_path, 28)]
        observed = [(path, int(name[-8:-4], 16)) for name, path, source in events]
        assert sorted(observed) == expected, (host, events)
        for name, path, source in events:
            assert name[:-8] == dns_name(host).hex(), (host, events)
            assert source == ('1.1.1.1' if path == '/dns-query' else '198.18.0.1'), events

    @contextlib.contextmanager
    def policy(mode, *rules):
        settings = {'mode': mode, 'routeMode': 'rules', 'directDns': 'https://1.1.1.1/direct',
                    'rules': [{'type': k, 'value': v, 'action': a} for k, v, a in rules]}
        assert api('connect', {'uri': server, 'settings': settings})['state'] == 'running'
        yield
        assert api('disconnect', {})['state'] == 'disconnected'
        assert routing_snapshot() == baseline

    for mode in ('proxy', 'tun'):
        with policy(mode, ('domain', 'early.mixed.test', 'direct'), ('ip', '198.19.0.2', 'block'),
                    ('domain', 'denied.mixed.test', 'block'), ('domain', 'mixed.test', 'direct')):
            connect('early.mixed.test', direct, '/direct')
            connect('denied.mixed.test', set())
            connect('blocked.mixed.test', set(), '/dns-query')
            connect('blocked-socks.mixed.test', set(), '/dns-query', socks=True)
            connect('198.19.0.2', set())
            connect('empty.mixed.test', set(), '/dns-query')
            connect('failed.mixed.test', set(), '/dns-query')
        with policy(mode, ('cidr', 'fd00:19::/64', 'proxy'), ('domain', 'mixed.test', 'direct')):
            connect('forced.mixed.test', proxy, '/dns-query')
            connect('forced-socks.mixed.test', proxy, '/dns-query', socks=True)
        # A nonmatching restriction must not let one address open a direct
        # path to the rest of the answer. Preserve explicit numeric direct.
        with policy(mode, ('ip', '192.0.2.77', 'block'), ('ip', '198.19.0.2', 'direct')):
            connect('other.mixed.test', proxy, '/dns-query')
            connect('198.19.0.2', direct)
        with policy(mode, ('ip', 'fd00:19::2', 'block')):
            connect('default.mixed.test', set(), '/dns-query')
        print(f'PASS mixed {mode} CONNECT and SOCKS5 by name, address precedence, remote A/AAAA, empty reply and SERVFAIL', flush=True)
    if geo:
        for mode in ('proxy', 'tun'):
            with policy(mode, ('geoip', 'ru', 'block'), ('geosite', 'epicgames', 'direct')):
                # Exactly one address matches GeoIP. The other, reachable
                # family must not allow the connection through GeoSite.
                connect('geoblock.epicgames.com', set(), '/dns-query')
                connect('geoblock6.epicgames.com', set(), '/dns-query', socks=True)
                connect('geodirect.epicgames.com', direct, '/dns-query')
            print(f'PASS mixed {mode} GeoIP A/AAAA block before Epic GeoSite direct', flush=True)
            for name in game_geosites:
                domain = GAME_GEOSITES[name]
                # A nonmatching IP restriction after the suffix forces the
                # lookalike to resolve via proxy DoH. Without an IP rule the
                # client forwards the hostname and the offline peer would
                # have to use its unavailable system resolver.
                with policy(mode, ('domain', f'blocked.{domain}', 'block'),
                            ('geosite', name, 'direct'), ('ip', '192.0.2.77', 'block')):
                    connect(f'cdn.{domain}', direct, '/direct')
                    connect(f'fake{domain}', proxy, '/dns-query', socks=True)
                    connect(f'blocked.{domain}', set())
                print(f'PASS mixed {mode} geosite:{name} subdomain, lookalike and earlier block', flush=True)


def publish_lab_copy(path, data):
    # Publish a fresh private inode. Never write through an existing link.
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as staged:
        staged.write(data)
    os.replace(staged.name, path)


def install_geo(api, name, file, data, import_geo_api):
    if import_geo_api:
        report = api('geodata/import', {'id': name, 'data': base64.b64encode(data).decode('ascii')})
        assert file.read_bytes() == data, name
    else:
        publish_lab_copy(file, data)
        report = api('geodata', {'id': name})
    entry, = (item for item in report['entries'] if item['id'] == name)
    assert entry['installed'] and entry['installedSha256'] == file.stem, entry


def prepare_geo(api, folder, geo_dir, game_geosites, import_geo_api=False):
    inventory = {item['id']: item for item in api('geodata')['entries']}
    assert inventory and not any(item['installed'] for item in inventory.values())
    assert api('geodata', {'id': 'https://invalid.test'}, 400)['error']
    datasets = {}
    if geo_dir:
        cache, = folder.glob('velum-core-*/geo')
        names = ['geoip:ru', 'geosite:epicgames']
        names.extend(f'geosite:{game}' for game in game_geosites)
        for name in names:
            digest = inventory[name]['sha256']
            filename = digest + '.json'
            data = (geo_dir / filename).read_bytes()
            if hashlib.sha256(data).hexdigest() != digest:
                raise AssertionError(f'Offline Geo digest mismatch for {name}')
            datasets[name] = file = cache / filename
            install_geo(api, name, file, data, import_geo_api)
    return datasets


def import_geo_snapshot(api, snapshots, version, name):
    query = '' if version == GEO_DEFAULT else '?revision=' + version
    entry, = (row for row in api('geodata' + query)['entries'] if row['id'] == name)
    assert entry['version'] == version, entry
    kind, key = name.split(':')
    path = snapshots / version / 'geo' / kind / (key + '.json')
    if path.is_symlink() or not path.is_file() or not path.resolve().is_relative_to(snapshots.resolve()):
        raise ValueError(f'Expected a local Geo snapshot for {name}')
    with path.open('rb') as source:
        data = source.read(2**21 + 1)
    digest = hashlib.sha256(data).hexdigest()
    assert len(data) == entry['size'] <= 2**21 and digest == entry['sha256'], (name, version)
    body = {'id': name, 'data': base64.b64encode(data).decode('ascii')}
    if version != GEO_DEFAULT:
        body['revision'] = version
    report = api('geodata/import', body)
    row, = (item for item in report['entries'] if item['id'] == name)
    assert row['installed'] and row['installedVersion'] == row['version'] == version, row
    assert row['installedSha256'] == row['sha256'] == digest, row


def check_geo_revisions(api, snapshots, policy, tcp, udp, target, direct):
    def traffic(label, reviewed=False):
        for address, matches in ((GEO_ADDED, reviewed), (GEO_REMOVED, not reviewed)):
            # Local proxy egress uses the destination's own loopback address.
            expected = direct if matches else address
            tcp(expected, address)
            udp(expected, address=address)
        # Host headers only. Always dial the lab's numeric HTTP origin.
        tcp(direct if reviewed else target, host='probe.doubleclick.ne.jp')
        tcp(target if reviewed else direct, host='probe.51.la')
        tcp(direct, host='probe.doubleclick.net')
        tcp(target, host='fixture.test')
        print(f'PASS {label}: GeoIP RU TCP/UDP and GeoSite category-ads HTTP', flush=True)

    settings = {'routeMode': 'rules', 'rules': [
        {'type': 'geosite', 'value': 'category-ads', 'action': 'direct'},
        {'type': 'geoip', 'value': 'ru', 'action': 'direct'}]}
    for name in ('geoip:ru', 'geosite:category-ads'):
        import_geo_snapshot(api, snapshots, GEO_DEFAULT, name)
    with policy('Geo revision handover and rollback', settings=settings) as request:
        traffic('default')
        selected = {**request, 'settings': {**settings, 'geoRevision': GEO_REVIEWED}}
        import_geo_snapshot(api, snapshots, GEO_REVIEWED, 'geoip:ru')
        assert 'geosite:category-ads' in api('connect', selected, 400)['error']
        assert api('status')['state'] == 'running'
        traffic('incomplete revision rejected')
        import_geo_snapshot(api, snapshots, GEO_REVIEWED, 'geosite:category-ads')
        traffic('staged update kept default')
        assert api('connect', selected)['state'] == 'running'
        traffic('explicit opt-in', reviewed=True)
        assert api('connect', request)['state'] == 'running'
        traffic('rollback without reimport')


def check_geo_recovery(api, file, tcp, target, direct, import_geo_api=False):
    name = 'geosite:epicgames'
    original = file.read_bytes()
    digest = hashlib.sha256(original).hexdigest()
    assert file.name == digest + '.json'
    request = {
        'uri': 'hy2://velum-local-test@198.18.0.2:8443?sni=localhost',
        'settings': {'routeMode': 'rules', 'rules': [
            {'type': 'geosite', 'value': 'epicgames', 'action': 'proxy'},
            {'type': 'port', 'value': '8080', 'action': 'direct'}]}}
    # Keep valid JSON and the catalog size so only the digest changes on disk.
    corrupt = original.replace(b'epicgames.com', b'epicgames.net', 1)
    assert corrupt != original
    publish_lab_copy(file, corrupt)
    try:
        entry, = (item for item in api('geodata')['entries'] if item['id'] == name)
        assert not entry['installed'] and entry['localError'] == 'integrity', entry
        error = api('connect', request, 400)
        assert name in error['error'], error
        assert api('status')['state'] == 'running'
        tcp(direct, host='store.epicgames.com')
        tcp(target, host='fakeepicgames.com')
        install_geo(api, name, file, original, import_geo_api)
    except BaseException:
        # Cleanup only. Never retry a policy after a failed import.
        publish_lab_copy(file, original)
        raise

    assert api('connect', request)['state'] == 'running'
    tcp(target, host='store.epicgames.com')
    tcp(direct, host='fakeepicgames.com')
    print('PASS GeoSite integrity rejection, retained TCP routes and reversed routes after repair', flush=True)


def check_example_dns(folder, host, address):
    # The peer owns both the DoH endpoint and this synthetic RU destination.
    log = folder / 'doh.log'
    offset = log.stat().st_size
    question = dns_name(host) + struct.pack('!HH', 1, 1)
    query = b'EX' + struct.pack('!HHHHH', 0x100, 1, 0, 0, 0) + question
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as dns:
        dns.settimeout(8)
        dns.sendto(query, ('192.0.2.53', 53))
        answer = dns.recv(4096)
    assert answer[:2] == b'EX' and answer[2] & 0x80 and answer[3] & 15 == 0, answer.hex()
    assert answer[4:8] == struct.pack('!HH', 1, 1) and answer.startswith(question, 12), answer.hex()
    assert b'\x00\x04' + ipaddress.ip_address(address).packed in answer[12 + len(question):], answer.hex()
    events = [line.split() for line in log.read_bytes()[offset:].decode().splitlines()]
    assert events == [[question.hex(), '/dns-query', '1.1.1.1']], events


def check_example_profiles(folder, policy, tcp, udp, *, five_games=False, reorder=False):
    examples = ROOT / 'docs/examples/routing'
    ru, outside, direct = '2.16.20.1', '198.19.0.2', '198.18.0.1'
    epic = 'geoblock.epicgames.com'
    examples_to_run = [] if reorder else [('ru-direct.json', direct)]
    examples_to_run.append(('games-proxy-ru-direct.json', ru))
    if five_games:
        examples_to_run.append(('five-games-proxy-ru-direct.json', ru))
    for filename, game_source in examples_to_run:
        profile = json.loads((examples / filename).read_text(encoding='utf-8'))
        assert profile['format'] == 'velum-routing' and profile['routeMode'] == 'rules', filename
        settings = {key: profile[key] for key in ('routeMode', 'rules')}
        if reorder:
            # Keep all game rules and move only GeoIP. The same HTTP Hosts
            # now go direct on RU, while numeric UDP and DoH must not change.
            *games, geoip = settings['rules']
            assert geoip == {'type': 'geoip', 'value': 'ru', 'action': 'direct'}, filename
            settings['rules'] = [geoip, *games]
            game_source = direct
        variant = ' (GeoIP first)' if reorder else ''
        label = f'{filename}{variant} TCP Epic/Steam peer={game_source}, numeric RU direct, non-RU proxy, UDP and proxy DoH'
        with policy(label, settings=settings):
            # Probe by numeric destination before DNS can associate an IP with a name.
            tcp(direct, ru, ru)
            tcp(game_source, ru, epic)
            tcp(game_source, ru, 'steamcommunity.com')
            tcp(direct, ru, 'fakeepicgames.com')
            if five_games:
                # Only the extended example proxies these three names. The
                # destination address and the lookalike controls never change.
                for domain in GAME_GEOSITES.values():
                    tcp(game_source if filename == 'five-games-proxy-ru-direct.json' else direct, ru, f'cdn.{domain}')
                    tcp(direct, ru, f'fake{domain}')
            tcp(outside, outside, outside)
            udp(direct, address=ru)
            udp(outside, address=outside)
            check_example_dns(folder, epic, ru)


def check_game_outage(policy, tcp, *, extended=False):
    require_isolation(is_peer=False)
    name = 'five-games-proxy-ru-direct.json' if extended else 'games-proxy-ru-direct.json'
    profile = json.loads((ROOT / 'docs/examples/routing' / name).read_text(encoding='utf-8'))
    settings = {key: profile[key] for key in ('routeMode', 'rules')}
    ru, direct = '2.16.20.1', '198.18.0.1'
    table = ('ip', 'game_outage')
    chain = (*table, 'egress')

    def counters():
        records = json.loads(run('nft', '-j', 'list', 'chain', *chain))['nftables']
        proxy, origin = [expr['counter']['packets'] for record in records
                         for expr in record.get('rule', {}).get('expr', []) if 'counter' in expr]
        return proxy, origin

    # Start a fresh tunnel per name so each must attempt its own QUIC handshake.
    hosts = ('geoblock.epicgames.com', 'steamcommunity.com')
    if extended:
        hosts = tuple(f'cdn.{domain}' for domain in GAME_GEOSITES.values())
    for host in hosts:
        with policy(f'{host} proxy outage without direct fallback', settings=settings):
            run('nft', 'add', 'table', *table)
            try:
                run('nft', 'add', 'chain', *chain, '{ type filter hook output priority 0; policy accept; }')
                run('nft', 'add', 'rule', *chain, 'oifname', 'lab0', 'ip', 'daddr', '198.18.0.2',
                    'udp', 'dport', '8443', 'counter', 'reject')
                run('nft', 'add', 'rule', *chain, 'oifname', 'lab0', 'ip', 'daddr', ru,
                    'tcp', 'dport', '8080', 'tcp', 'flags', '&', 'syn', '==', 'syn', 'counter')
                tcp(direct, ru, ru)
                before = counters()
                assert before[1] > 0, 'Direct packet counter missed the numeric RU control'
                try:
                    tcp(None, ru, host)
                except TimeoutError:
                    # An unavailable QUIC transport may outlast the HTTP deadline.
                    pass
                after = counters()
                assert after[0] > before[0], (host, 'no rejected proxy traffic', before, after)
                assert after[1] == before[1], (host, 'direct packet during outage', before, after)
                tcp(direct, ru, ru)
            finally:
                run('nft', 'delete', 'table', *table)


def verify_active_rules(api, reply, active, *, engine=None):
    profile = hashlib.sha256(active['uri'].encode()).hexdigest()[:16]
    order = ['velum-rules-v1', '']
    for rule in active['settings']['rules']:
        order.extend([rule['action'], rule['type'], rule['value']])
    digest = hashlib.sha256(json.dumps(order, separators=(',', ':')).encode()).hexdigest()
    for status in (reply, api('status')):
        assert status['state'] == 'running' and status['mode'] == 'tun', status
        assert status['activeProfile'] == profile and status['activeSource'] == active['profileSource'], status
        assert status['activeRuleDigest'] == digest and not status['connectionPending'], status
        if engine is not None:
            assert status['engine'] == engine, status


def check_profile_sources(api, baseline, tcp, udp):
    require_isolation(is_peer=False)
    # The daemon receives the source as metadata. The client supplies each
    # provider's rules explicitly, even when both lists contain the same URI.
    uri = 'hy2://velum-local-test@198.18.0.2:8443?sni=localhost'
    hosts = ('one.fixture.test', 'two.fixture.test', 'three.fixture.test', 'four.fixture.test')

    def request(source, actions, stun, datagram):
        rules = [{'type': 'domainExact', 'value': name, 'action': action}
                 for name, action in zip(hosts, actions)]
        rules.extend([{'type': 'protocol', 'value': 'stun', 'action': stun},
                      {'type': 'protocol', 'value': 'udp', 'action': datagram}])
        return {'uri': uri, 'profileSource': source, 'settings': {'routeMode': 'rules', 'rules': rules}}

    first = request('0123456789abcdef', ('direct', 'proxy', 'block', 'direct'), 'direct', 'proxy')
    second = request('fedcba9876543210', ('proxy', 'direct', 'direct', 'block'), 'block', 'direct')

    def verify(reply, active):
        verify_active_rules(api, reply, active)
        for proxy, direct in [('198.19.0.2', '198.18.0.1'), ('fd00:19::2', 'fd00:18::1')]:
            peers = (direct, proxy, None, direct) if active is first else (proxy, direct, direct, None)
            for host, peer in zip(hosts, peers):
                tcp(peer, proxy, host)
            udp(proxy if active is first else direct, address=proxy)
            udp(direct if active is first else None, stun=True, address=proxy)

    drops = reverse_path_drops()
    verify(api('connect', first), first)
    current = api('connect', second)
    verify(current, second)

    # A rejected switch back must preserve an established proxied request
    # stream as well as policy for new connections in both address families.
    routes = routing_snapshot()
    tun = socket.if_nametoindex('velum0')
    with contextlib.closing(http.client.HTTPConnection('198.19.0.2', 8080, timeout=5)) as stream:
        stream.connect()
        original = stream.sock

        def probe(path):
            stream.request('GET', path, headers={'Host': hosts[0]})
            with stream.getresponse() as response:
                assert response.status == 200 and json.load(response) == {'peer': '198.19.0.2', 'path': path}
            assert stream.sock is original, 'Rejected source switch replaced a live TCP stream'

        probe('/before-rejection')
        bad_rule = {'type': 'cidr', 'value': '198.19.0.2/99', 'action': 'direct'}
        for label, candidate in [
            ('settings', dict(first, settings={'routeMode': 'rules', 'rules': [bad_rule]})),
            ('source', dict(first, profileSource=first['profileSource'].upper())),
        ]:
            reply = api('connect', candidate, 400)
            assert reply['error'] and reply['connectedAt'] == current['connectedAt'], reply
            probe('/after-invalid-' + label)
            assert socket.if_nametoindex('velum0') == tun
            assert routing_snapshot() == routes, 'Rejected source switch changed routes or policy rules'
            verify(reply, second)

    for status in (api('disconnect', {}), api('status')):
        assert status['state'] == 'disconnected' and status['activeSource'] == '', status
        assert status['activeRuleDigest'] == '' and not status['connectionPending'], status
    wait_for(lambda: 'velum0' not in run('ip', '-j', 'link'))
    assert routing_snapshot() == baseline, 'Source switch left stale routes or policy rules'
    assert reverse_path_drops() == drops, 'Source switch lost a return packet'
    print('PASS same URI, different sources: TCP/UDP IPv4/IPv6 rules and rejected replacements', flush=True)


def check_shared_tcp_port(launcher, target, other, direct):
    require_isolation(is_peer=False)
    # Both processes own a socket with the same local IP and port. Looking up
    # only the source tuple can therefore assign the launcher's flow to Python.
    probe = """
import http.client
import json
import socket
import sys

address, source, port = sys.argv[1:]
with socket.socket() as sock:
    sock.settimeout(4)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((source, int(port)))
    sock.connect((address, 8080))
    conn = http.client.HTTPConnection(address, 8080)
    conn.sock = sock
    conn.request('GET', '/route/shared-launcher')
    print(json.dumps([sock.getsockname(), json.load(conn.getresponse())]))
"""
    with socket.socket() as held:
        held.settimeout(4)
        held.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        held.bind(('', 19091))
        held.connect((other, 8080))
        source, port = held.getsockname()
        conn = http.client.HTTPConnection(other, 8080)
        conn.sock = held
        conn.auto_open = False

        def verify_direct(path):
            conn.request('GET', path)
            proof = json.load(conn.getresponse())
            assert proof == {'peer': direct, 'path': path}, proof
            assert conn.sock is held, 'Direct TCP connection closed during source port collision'

        verify_direct('/route/shared-before')
        output = subprocess.check_output([str(launcher), '-I', '-S', '-c', probe, target, source, str(port)],
                                         timeout=12, text=True)
        local, proof = json.loads(output)
        assert local == [source, port], (local, source, port)
        assert proof == {'peer': target, 'path': '/route/shared-launcher'}, proof
        verify_direct('/route/shared-after')


def check_tun_routes(target, direct):
    # Neither an unbound root client nor another UID with an explicit
    # physical source may skip the TUN based on a server-side return rule.
    for proto in ('tcp', 'udp'):
        for source in [[], ['from', direct, 'uid', '1000']]:
            route = run('ip', '-4', 'route', 'get', target, *source, 'ipproto', proto, 'dport', '8080')
            assert 'dev velum0' in route, route


def check_udp_reuse(launcher, target, direct, *, selected):
    require_isolation(is_peer=False)
    v6 = ':' in target
    # Resolve the TUN source without sending anything. Bind explicitly even
    # for sendto so the unconnected socket has a concrete local address.
    with socket.socket(socket.AF_INET6 if v6 else socket.AF_INET, socket.SOCK_DGRAM) as route:
        route.connect((target, 8080))
        source = route.getsockname()[0]

    probe = """
import socket
import sys

source, port, address, mode, nonce = sys.argv[1:]
destination = (address, 8080)
with socket.socket(socket.AF_INET6 if ':' in address else socket.AF_INET, socket.SOCK_DGRAM) as sock:
    sock.settimeout(4)
    sock.bind((source, int(port)))
    if mode == 'connected':
        sock.connect(destination)
        sock.send(nonce.encode())
    else:
        sock.sendto(nonce.encode(), destination)
    reply, sender = sock.recvfrom(256)
    if sender[:2] != destination or sock.getsockname()[:2] != (source, int(port)):
        sys.exit(1)
    sys.stdout.buffer.write(reply)
"""
    # Distinct tuples across policies and socket modes. Each completed child
    # releases its socket before the next executable takes the same tuple.
    policy = 'only' if selected else 'direct'
    family = 'IPv6' if v6 else 'IPv4'
    # In both policies the middle process MUST leave via the proxy even
    # though its predecessor just used a direct route on this exact tuple.
    first, second = (sys.executable, launcher) if selected else (launcher, sys.executable)
    base = 19093 + (2 if selected else 0) + (4 if v6 else 0)
    paths = {direct.encode(): 'direct', target.encode(): 'proxy'}
    errors = []
    for port, mode in enumerate(('connected', 'sendto'), start=base):
        for step, (exe, peer) in enumerate(((first, direct), (second, target), (first, direct)), 1):
            nonce = 'game:' + secrets.token_hex(12)
            label = f'UDP reuse {family} {policy} {mode} step {step}'
            try:
                result = subprocess.run(
                    [str(exe), '-I', '-S', '-c', probe, source, str(port), target, mode, nonce],
                    timeout=PROCESS_PROBE_TIMEOUT, capture_output=True)
            except subprocess.TimeoutExpired:
                raise AssertionError(f'{label} timed out') from None
            if result.returncode:
                raise AssertionError(f'{label} failed (exit {result.returncode})')
            if not result.stdout.startswith(nonce.encode()):
                raise AssertionError(f'{label} received stale payload')
            observed = paths.get(result.stdout[len(nonce):], 'unknown')
            if observed != paths[peer.encode()]:
                errors.append(f'{label} fresh nonce, expected {paths[peer.encode()]}, observed {observed}')
    if not errors:
        print(f'PASS XHTTP UDP source reuse {family} {policy} connected and sendto', flush=True)
    return errors


def check_udp_share(folder, launcher, target, direct, *, selected):
    require_isolation(is_peer=False)
    v6 = ':' in target
    with socket.socket(socket.AF_INET6 if v6 else socket.AF_INET, socket.SOCK_DGRAM) as route:
        route.connect((target, 8080))
        source = route.getsockname()[0]
    port = 19101 + int(selected) + 2 * int(v6)
    first, second = (sys.executable, launcher) if selected else (launcher, sys.executable)
    label = f'XHTTP UDP share IPv{6 if v6 else 4} {"only" if selected else "direct"}'
    before, after = ['share:' + secrets.token_hex(12) for _ in range(2)]
    during = ('share:only:' if selected else 'share:proxy:') + secrets.token_hex(12)
    probe = """
import socket
import sys

source, port, target, nonce, *resume = sys.argv[1:]
destination = (target, 8080)
with socket.socket(socket.AF_INET6 if ':' in target else socket.AF_INET, socket.SOCK_DGRAM) as sock:
    sock.settimeout(4)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((source, int(port)))
    for index, value in enumerate([nonce, *resume]):
        if index and sys.stdin.readline().strip() != 'resume':
            sys.exit('Missing UDP resume barrier')
        packet = value.encode()
        if sock.getsockname()[:2] != (source, int(port)) or sock.sendto(packet, destination) != len(packet):
            sys.exit('UDP bind or send failed')
        try:
            reply, sender = sock.recvfrom(256)
        except (TimeoutError, ConnectionRefusedError):
            if resume:
                raise
            print('no reply')
        else:
            if sender[:2] != destination or not reply.startswith(packet):
                sys.exit('Wrong UDP sender or stale payload')
            print(reply.decode(), flush=True)
"""

    def command(exe, *nonces):
        return [str(exe), '-I', '-S', '-c', probe, source, str(port), target, *nonces]

    # A cannot close or rebind while B runs. Wait for A's first echo before
    # B binds, then reap B before resuming A on the original descriptor.
    with subprocess.Popen(command(first, before, after), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as held:
        try:
            wait_for(lambda: select.select([held.stdout], [], [], 0)[0], held)
            assert held.stdout.readline().strip() == before + direct, f'{label}: A did not start direct'
            result = subprocess.run(command(second, during), stdout=subprocess.PIPE, text=True,
                                    timeout=PROCESS_PROBE_TIMEOUT, check=True)
            recovered, _ = held.communicate('resume\n', timeout=PROCESS_PROBE_TIMEOUT)
            assert held.returncode == 0 and recovered.strip() == after + direct, f'{label}: A did not recover'
        finally:
            stop(held)

    # A reply can land on either socket. Check the peer even if B timed out.
    # An unknown owner can use the proxy fallback, but the guarded direct
    # fallback in Only must reject it. Both controls must reach the same peer.
    rows = [line.split() for line in (folder / 'udp-share.log').read_text().splitlines()]

    def peers(nonce):
        return [peer for packet, peer in rows if packet == nonce.encode().hex()]

    assert peers(before) == peers(after) == [direct], f'{label}: missing direct receipts for A'
    observed = peers(during)
    expected = [] if selected else [target]
    reply = result.stdout.strip()
    # A missing echo does not invalidate a positive proxy receipt.
    if observed != expected or (reply != 'no reply' and (selected or reply != during + target)):
        return [f'{label}: B expected {expected}, peer recorded {observed}, reply {reply!r}']
    print(f'PASS {label}: direct, {"blocked" if selected else "proxy"}, direct', flush=True)
    return []


def check_udp_delayed(folder, launcher, target, direct, *, selected):
    require_isolation(is_peer=False)
    v6 = ':' in target
    family = socket.AF_INET6 if v6 else socket.AF_INET
    destination = (target, 8080)
    with socket.socket(family, socket.SOCK_DGRAM) as route:
        route.connect(destination)
        source = route.getsockname()[0]
    port = 19105 + int(selected) + 2 * int(v6)
    label = f'XHTTP UDP delayed IPv{6 if v6 else 4} {"only" if selected else "direct"}'
    first, second = (target, direct) if selected else (direct, target)
    nonce = 'delayed:' + secrets.token_hex(12)
    barrier = folder / nonce.encode().hex()
    probe = """
import socket
import sys

source, port, target, nonce = sys.argv[1:]
with socket.socket(socket.AF_INET6 if ':' in target else socket.AF_INET, socket.SOCK_DGRAM) as sock:
    sock.settimeout(4)
    sock.bind((source, int(port)))
    sock.connect((target, 8080))
    sock.send(nonce.encode())
    sys.stdout.buffer.write(sock.recv(256))
"""
    result = subprocess.run([str(launcher), '-I', '-S', '-c', probe, source, str(port), target, nonce],
                            stdout=subprocess.PIPE, timeout=PROCESS_PROBE_TIMEOUT, check=True)
    assert result.stdout == ('ready:' + nonce + first).encode(), f'{label}: wrong initial echo {result.stdout!r}'

    # The launcher has exited. Use a new socket in the Python runner, with
    # no shared descriptor or reuse flags. Sending first would evict A's
    # cached flow, masking a missing owner check on the reply path.
    with socket.socket(family, socket.SOCK_DGRAM) as sock:
        sock.bind((source, port))
        sock.connect(destination)
        barrier.touch(exist_ok=False)
        wait_for(barrier.with_suffix('.sent').is_file)

        def expect_quiet():
            sock.settimeout(1)
            try:
                reply = sock.recv(256)
            except TimeoutError:
                return
            raise AssertionError(f'{label}: unexpected datagram on new socket {reply!r}')

        expect_quiet()
        fresh = b'fresh:' + secrets.token_bytes(12)
        sock.settimeout(4)
        sock.send(fresh)
        reply = sock.recv(256)
        assert reply == fresh + second.encode(), f'{label}: wrong fresh echo {reply!r}'
        expect_quiet()
    print(f'PASS {label}: {first} to {second}, no stale echo, fresh echo received', flush=True)


def check_xhttp_process_rules(api, xhttp, baseline, launcher, target, direct, blocked_http, *,
                              share_folder=None, delayed_folder=None):
    require_isolation(is_peer=False)
    # Both executables run identical requests. Only /proc/<pid>/exe differs.
    probe = """
import http.client
import json
import socket
import sys

address, path, host, datagram = sys.argv[1:]
conn = http.client.HTTPConnection(address, 8080, timeout=4)
try:
    conn.request('GET', path, headers={'Host': host})
    print(json.dumps(json.load(conn.getresponse())))
except (ConnectionResetError, ConnectionRefusedError, http.client.RemoteDisconnected):
    print('null')
finally:
    conn.close()
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
    sock.settimeout(4)
    sock.connect((address, 8080))
    sock.send(datagram.encode())
    print(sock.recv(256).decode())
"""

    def flows(executable, expected, host='fixture.test', *, deny_http=False):
        nonce = secrets.token_hex(12)
        path, datagram = '/route/' + nonce, 'game:' + nonce
        if deny_http:
            blocked_http.append(path)
        output = subprocess.check_output(
            [str(executable), '-I', '-S', '-c', probe, target, path, host, datagram],
            timeout=PROCESS_PROBE_TIMEOUT, text=True)
        http, udp = output.splitlines()
        proof = None if deny_http else {'peer': expected, 'path': path}
        assert json.loads(http) == proof, (executable, host, http, proof)
        assert udp == datagram + expected, (executable, udp, expected)

    def supports_lease(status):
        version = status.get('linuxTunUdpLeaseVersion')
        return type(version) is int and version == 2

    def switch(*rows, selected=False):
        rules = [{'type': t, 'value': v, 'action': a} for t, v, a in rows]
        request = {'uri': xhttp, 'profileSource': '0123456789abcdef',
                   'settings': {'routeMode': 'rules', 'rules': rules}}
        if any(rule['type'] == 'process' for rule in rules):
            capabilities = api('status')
            assert supports_lease(capabilities), 'Missing Linux UDP owner checks'
            request['requireLinuxTunUdpLease'] = True
            request['requireLinuxTunUdpLeaseVersion'] = 2
        if selected:
            assert capabilities['processRouteGuard'] is True and capabilities['profileSourceSupported'] is True
            request.update(requireProcessRouteGuard=True, exclusions=[])
            request['settings']['mode'] = 'tun'
        reply = api('connect', request)
        if request.get('requireLinuxTunUdpLease'):
            assert supports_lease(reply), 'Lost Linux UDP owner checks'
        verify_active_rules(api, reply, request, engine='sing-box+xray')
        check_tun_routes(target, direct)
        return request, reply

    drops = reverse_path_drops()
    deny = 'blocked.fixture.test'
    block = ('domainExact', deny, 'block')
    proxy = [('protocol', proto, 'proxy') for proto in ('tcp', 'udp')]
    switch(block, ('process', launcher.name, 'direct'), *proxy)
    flows(launcher, direct)
    flows(sys.executable, target)
    flows(launcher, direct, deny, deny_http=True)

    reuse_errors = check_udp_reuse(launcher, target, direct, selected=False)
    reuse_errors += check_udp_reuse(launcher, 'fd00:19::2', 'fd00:18::1', selected=False)
    if share_folder is not None:
        reuse_errors += check_udp_share(share_folder, launcher, target, direct, selected=False)
        reuse_errors += check_udp_share(share_folder, launcher, 'fd00:19::2', 'fd00:18::1', selected=False)
    if delayed_folder is not None:
        check_udp_delayed(delayed_folder, launcher, target, direct, selected=False)
        check_udp_delayed(delayed_folder, launcher, 'fd00:19::2', 'fd00:18::1', selected=False)

    # Removing the game exception must return both clients to the VPN
    # without an explicit proxy rule for the launcher.
    switch(block, *proxy)
    flows(launcher, target)
    flows(sys.executable, target)

    # Re-add the launcher with an explicit proxy action.
    switch(block, ('process', launcher.name, 'proxy'), *proxy)
    flows(launcher, target)
    flows(sys.executable, target)

    fallback = [('protocol', proto, 'direct') for proto in ('tcp', 'udp')]
    # Match the desktop Selected policy, including the canonical Linux path.
    selected, current = switch(block, ('process', str(launcher.resolve()), 'proxy'), *fallback, selected=True)
    flows(launcher, target)
    flows(sys.executable, direct)

    reuse_errors += check_udp_reuse(launcher, target, direct, selected=True)
    reuse_errors += check_udp_reuse(launcher, 'fd00:19::2', 'fd00:18::1', selected=True)
    if share_folder is not None:
        reuse_errors += check_udp_share(share_folder, launcher, target, direct, selected=True)
        reuse_errors += check_udp_share(share_folder, launcher, 'fd00:19::2', 'fd00:18::1', selected=True)
    if delayed_folder is not None:
        check_udp_delayed(delayed_folder, launcher, target, direct, selected=True)
        check_udp_delayed(delayed_folder, launcher, 'fd00:19::2', 'fd00:18::1', selected=True)

    # Valid ordinary rules, but a process ahead of the provider block could
    # bypass it. A guarded replacement must fail without restarting the TUN.
    settings = selected['settings']
    rules = settings['rules']
    candidate = dict(selected, settings=dict(settings, rules=[rules[1], rules[0], *rules[2:]]))
    tun = socket.if_nametoindex('velum0')
    rejected = api('connect', candidate, 400)
    assert rejected['error'] and rejected['connectedAt'] == current['connectedAt'], rejected
    verify_active_rules(api, rejected, selected, engine='sing-box+xray')
    assert socket.if_nametoindex('velum0') == tun, 'Rejected app policy replaced the TUN'
    check_tun_routes(target, direct)
    flows(launcher, target, deny, deny_http=True)
    flows(sys.executable, direct, deny, deny_http=True)

    # Drop the block and return to ordinary name-based process rules.
    switch(('process', launcher.name, 'proxy'), *fallback)
    flows(launcher, target, deny)
    flows(sys.executable, direct, deny)

    # Remove just the process rule on the same live profile.
    switch(*fallback)
    flows(launcher, direct, deny)
    flows(sys.executable, direct, deny)
    assert api('disconnect', {})['state'] == 'disconnected'
    wait_for(lambda: 'velum0' not in run('ip', '-j', 'link'))
    assert routing_snapshot() == baseline, 'XHTTP process rules left stale routes or policy rules'
    assert reverse_path_drops() == drops, 'XHTTP process rules lost a return packet'
    if reuse_errors:
        raise AssertionError('\n'.join(reuse_errors))
    print('PASS XHTTP process direct, guarded selection, rejected replacement and removal with TCP/UDP controls', flush=True)


def check_destination_rules(api, folder, baseline, datasets=None, import_geo_api=False, *, xhttp,
                            example_profiles=False, geo_snapshots=None, udp_share=False, udp_delayed=False):
    target, direct = '198.19.0.2', '198.18.0.1'
    other = '198.20.0.2'
    blocked = []
    blocked_http = []

    @contextlib.contextmanager
    def policy(label, *rules, settings=None):
        if settings is None:
            settings = {'routeMode': 'rules', 'rules': [
                {'type': kind, 'value': value, 'action': action} for kind, value, action in rules]}
        request = {'uri': 'hy2://velum-local-test@198.18.0.2:8443?sni=localhost', 'settings': settings}
        before = reverse_path_drops()
        assert api('connect', request)['state'] == 'running'
        check_tun_routes(target, direct)
        yield request
        assert api('disconnect', {})['state'] == 'disconnected'
        assert reverse_path_drops() == before, f'{label} lost a return packet'
        assert routing_snapshot() == baseline, f'{label} left stale routes or rules'
        print(f'PASS ordered routes {label}', flush=True)

    def tcp(expected, address=target, host='fixture.test'):
        conn = http.client.HTTPConnection(address, 8080, timeout=4)
        try:
            path = '/route/' + secrets.token_hex(12)
            if expected is None:
                blocked_http.append(path)
            conn.request('GET', path, headers={'Host': host})
            proof = json.load(conn.getresponse())
            if host in ('store.epicgames.com', 'epicgames-download1.akamaized.net'):
                groups = api('routes')['entries']
                action = 'direct' if expected == direct else 'proxy'
                assert any(group['action'] == action and group['kind'] == 'geosite:epicgames'
                           and group['count'] > 0 for group in groups), groups
        except (ConnectionResetError, ConnectionRefusedError, http.client.RemoteDisconnected):
            if expected is not None:
                raise
        else:
            assert proof['peer'] == expected, (host, address, proof, expected)
        finally:
            conn.close()

    def udp(expected, stun=False, address=target):
        # STUN binding request or a distinct, unclassified datagram.
        packet = (b'\x00\x01\x00\x00\x21\x12\xa4\x42' if stun else b'route-check:') + secrets.token_bytes(12)
        family = socket.AF_INET6 if ':' in address else socket.AF_INET
        with socket.socket(family, socket.SOCK_DGRAM) as sock:
            sock.settimeout(4 if expected else 1)
            sock.connect((address, 8080))
            sock.send(packet)
            try:
                reply = sock.recv(256)
            except (TimeoutError, ConnectionRefusedError):
                if expected is not None:
                    raise
                blocked.append(packet.hex())
            else:
                assert expected and reply == packet + expected.encode('ascii'), reply

    if geo_snapshots:
        check_geo_revisions(api, geo_snapshots, policy, tcp, udp, target, direct)

    check_profile_sources(api, baseline, tcp, udp)

    # Mirror RoutePreset.expand, switching on one live server. Verify source
    # addresses reported by both recipients instead of trusting 'running'.
    def switch(action, resources):
        rows = [*resources, *[('protocol', proto, action) for proto in ('tcp', 'udp')]]
        result = api('connect', {
            'uri': 'hy2://velum-local-test@198.18.0.2:8443?sni=localhost',
            'exclusions': [target + '/32', 'fd00:19::/64'],
            'settings': {'routeMode': 'rules', 'rules': [
                {'type': t, 'value': v, 'action': a} for t, v, a in rows]}})
        assert result['state'] == 'running', result['state']
    switch('proxy', [])
    tcp(target)
    udp(target)
    udp('fd00:19::2', address='fd00:19::2')
    switch('proxy', [('cidr', 'fd00:19::/64', 'direct'), ('ip', target, 'direct')])
    tcp(direct)
    udp(direct)
    udp('fd00:18::1', address='fd00:19::2')
    tcp(other, other)
    switch('direct', [('ip', target, 'proxy')])
    tcp(target)
    udp(target)
    tcp(direct, other)
    tcp('fd00:18::1', 'fd00:19::2')
    udp('fd00:18::1', address='fd00:19::2')
    assert api('disconnect', {})['state'] == 'disconnected'
    assert routing_snapshot() == baseline, 'preset switch leaked a route or policy rule'
    print('PASS same-server policy replacements, TCP/UDP IPv4/IPv6 source addresses', flush=True)

    if example_profiles:
        five_games = all(f'geosite:{name}' in datasets for name in GAME_GEOSITES)
        check_example_profiles(folder, policy, tcp, udp, five_games=five_games)
        check_example_profiles(folder, policy, tcp, udp, five_games=five_games, reorder=True)
        check_game_outage(policy, tcp)
        if five_games:
            check_game_outage(policy, tcp, extended=True)

    if datasets:
        with policy('GeoIP UDP block before port direct',
                    ('geoip', 'ru', 'block'), ('port', '8080', 'direct')):
            udp(None, address='2.16.20.1')
            udp(direct)
        with policy('verified GeoIP and Epic GeoSite',
                    ('domain', 'blocked.epicgames.com', 'block'),
                    ('geosite', 'epicgames', 'direct'), ('geoip', 'ru', 'direct')):
            tcp(direct, host='store.epicgames.com')
            tcp(direct, host='epicgames-download1.akamaized.net')
            tcp(None, host='blocked.epicgames.com')
            tcp(target, host='fakeepicgames.com')
            tcp(direct, '2.16.20.1')
            udp(direct, address='2.16.20.1')
            udp(target)
            tcp(target)
            check_geo_recovery(api, datasets['geosite:epicgames'], tcp, target, direct, import_geo_api)

    with policy('exact IPv4 and IPv6', ('ip', target, 'direct'), ('ip', other, 'proxy'),
                ('ip', 'fd00:19::2', 'direct'), ('ip', 'fd00:20::2', 'block'),
                ('protocol', 'tcp', 'block')):
        tcp(direct)
        tcp(other, other)
        tcp('fd00:18::1', 'fd00:19::2')
        tcp(None, 'fd00:20::2')

    with policy('port direct', ('port', '8000-8079', 'block'), ('port', '8080', 'direct'),
                ('protocol', 'tcp', 'block'), ('protocol', 'udp', 'block')):
        tcp(direct)
        udp(direct)
        outside = run('ip', '-4', 'route', 'get', target, 'from', direct, 'ipproto', 'tcp', 'dport', '8079')
        assert 'dev velum0' in outside, outside
    with policy('port range direct', ('port', '8080-8100', 'direct'), ('port', '8080', 'block')):
        tcp(direct)
        udp(direct)
    with policy('port range proxy', ('port', '8079-8080', 'proxy'), ('port', '8080', 'block')):
        tcp(target)
        udp(target)
    with policy('port block', ('port', '8080', 'block'), ('port', '8000-8100', 'direct')):
        tcp(None)
        udp(None)
    with policy('TCP proxy, UDP direct', ('protocol', 'tcp', 'proxy'), ('protocol', 'udp', 'direct'),
                ('port', '8080', 'block')):
        tcp(target)
        udp(direct)
    with policy('sniff HTTP and STUN', ('protocol', 'http', 'direct'), ('protocol', 'stun', 'proxy'),
                ('protocol', 'udp', 'block'), ('port', '8080', 'block')):
        tcp(direct)
        udp(target, stun=True)
        udp(None)
    with policy('sniffed domains', ('domain', 'blocked.fixture.test', 'block'),
                ('domain', 'private.fixture.test', 'proxy'), ('domain', 'fixture.test', 'direct')):
        tcp(direct)
        tcp(target, host='private.fixture.test')
        tcp(None, host='blocked.fixture.test')

    with policy('exact host vs descendants', ('domainExact', 'api.fixture.test', 'direct'),
                ('domainExact', 'blocked.fixture.test', 'block'),
                ('domain', 'fixture.test', 'proxy')):
        for address, plain, proxied in [(target, direct, target), ('fd00:19::2', 'fd00:18::1', 'fd00:19::2')]:
            tcp(plain, address, 'api.fixture.test')
            tcp(proxied, address, 'child.api.fixture.test')
            tcp(None, address, 'blocked.fixture.test')
            tcp(proxied, address, 'child.blocked.fixture.test')

    # A real, renamed executable in the PID namespace, with no external launcher.
    launcher = folder / 'EpicGamesLauncher.exe'
    shutil.copyfile(sys.executable, launcher)
    launcher.chmod(0o700)
    probe = """
import http.client
import json
import socket

c = http.client.HTTPConnection('198.19.0.2', 8080, timeout=4)
c.request('GET', '/launcher')
print(json.load(c.getresponse())['peer'])
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
    sock.settimeout(4)
    sock.sendto(b'launcher', ('198.19.0.2', 8080))
    print(sock.recv(256).decode())
"""
    for selector, action, expected, fallback in [(launcher.name, 'proxy', target, 'direct'),
                                                (str(launcher), 'direct', direct, 'proxy')]:
        with policy(f'launcher {selector} {action}', ('process', selector, action), ('port', '8080', fallback)):
            seen = run(str(launcher), '-I', '-S', '-c', probe).splitlines()
            assert seen == [expected, 'launcher' + expected], seen
            tcp(direct if fallback == 'direct' else target)
            udp(direct if fallback == 'direct' else target)

    check_xhttp_process_rules(api, xhttp, baseline, launcher, target, direct, blocked_http,
                              share_folder=folder if udp_share else None,
                              delayed_folder=folder if udp_delayed else None)

    with policy('distinct processes sharing a TCP source port',
                ('process', launcher.name, 'proxy'),
                ('process', Path('/proc/self/exe').resolve().name, 'direct'),
                ('port', '8080', 'block')):
        check_shared_tcp_port(launcher, target, other, direct)

    # Neither wildcard socket has a peer, so INET_DIAG cannot attribute
    # these packets to a unique inode. An unknown owner must not bypass
    # application routing via the following direct rule.
    with policy('ambiguous UDP owner cannot use a direct fallback',
                ('process', launcher.name, 'proxy'), ('port', '8080', 'direct')):
        udp(direct)
        with socket.socket(type=socket.SOCK_DGRAM) as sender, socket.socket(type=socket.SOCK_DGRAM) as other_socket:
            for sock in (sender, other_socket):
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                sock.bind(('', 19092))
            packet = b'ambiguous:' + secrets.token_bytes(12)
            blocked.append(packet.hex())
            sent = sender.sendto(packet, (target, 8080))
            assert sent == len(packet)
            # A reply might land on either socket. Check the peer's receipt
            # log too, including after a later, positively routed datagram.
            for sock in (sender, other_socket):
                sock.settimeout(0.5)
                try:
                    sock.recv(256)
                except (TimeoutError, ConnectionRefusedError):
                    continue
                raise AssertionError('Ambiguous UDP flow received a reply')
        udp(direct)

    received = (folder / 'udp.log').read_text().splitlines()
    assert not set(blocked).intersection(received), 'Rejected UDP reached the server'
    if udp_share:
        # Catch late deliveries even after the Only tunnel was disconnected.
        assert not any(row.startswith(b'share:only:'.hex()) for row in received), 'Only UDP reached the server'
    received_http = (folder / 'route-http.log').read_text().splitlines()
    assert not set(blocked_http).intersection(received_http), 'Rejected HTTP reached the server'


def sni_handshake_server(folder):
    """Observe the mirrored ClientHello at the local Reality handshake target."""
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(folder / 'cert.pem', folder / 'key.pem')

    def observe(_sock, name, _ctx):
        with (folder / 'sni.log').open('a') as log:
            print(name, file=log)

    context.sni_callback = observe

    class Handshake(socketserver.BaseRequestHandler):
        def handle(self):
            self.request.settimeout(5)
            # Authenticated Reality takes over the handshake before it completes.
            with contextlib.suppress(OSError), context.wrap_socket(self.request, server_side=True):
                pass

    return socketserver.ThreadingTCPServer(('127.0.0.1', 9443), Handshake)


def peer(folder):
    require_isolation(is_peer=True)
    wait_for(lambda: (folder / 'network-ready').exists())
    processes = []
    servers = []
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        class IPv6Server(http.server.ThreadingHTTPServer):
            address_family = socket.AF_INET6
        observe_sni = (folder / 'sni-only').exists()
        geo_targets = ['2.16.20.1'] if (folder / 'geo-peer').exists() else []
        if (folder / 'geo-snapshots').exists():
            geo_targets.extend((GEO_ADDED, GEO_REMOVED))
        targets = ['198.19.0.2', '198.20.0.2', *geo_targets]
        for cls, address in [(http.server.ThreadingHTTPServer, (ip, 8080)) for ip in targets] + [(IPv6Server, (ip, 8080)) for ip in ['fd00:19::2', 'fd00:20::2']]:
            server = cls(address, Origin)
            server.route_receipts = folder / 'route-http.log'
            if observe_sni:
                server.receipts = folder / 'origin.log'
            servers.append(server)
            threading.Thread(target=server.serve_forever, daemon=True).start()
        class IPv6Echo(socketserver.UDPServer):
            address_family = socket.AF_INET6
        echoes = [(socketserver.UDPServer, '198.19.0.2'), (IPv6Echo, 'fd00:19::2')]
        echoes.extend((socketserver.UDPServer, ip) for ip in geo_targets)
        for cls, address in echoes:
            echo = cls((address, 8080), RouteEcho)
            echo.receipts = folder / 'udp.log'
            servers.append(echo)
            threading.Thread(target=echo.serve_forever, daemon=True).start()
        if (folder / 'dns-overlap').is_dir():
            resolver = socketserver.ThreadingUDPServer(('1.1.1.1', 5353), OverlapResolver)
            resolver.folder = folder / 'dns-overlap'
            servers.append(resolver)
            threading.Thread(target=resolver.serve_forever, daemon=True).start()
        dns = http.server.ThreadingHTTPServer(('1.1.1.1', 443), DoH)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(folder / 'cert.pem', folder / 'key.pem')
        dns.doh_log = folder / "doh.log"
        dns.socket = context.wrap_socket(dns.socket, server_side=True)
        servers.append(dns)
        threading.Thread(target=dns.serve_forever, daemon=True).start()
        cfg = {'log': {'level': 'info'}, 'inbounds': [
            {'type': 'hysteria2', 'listen': os.environ.get('VELUM_TEST_ENDPOINT_LISTEN', '198.18.0.2'), 'listen_port': 8443, 'users': [{'password': 'velum-local-test'}], 'tls': {'enabled': True, 'certificate_path': str(folder / 'cert.pem'), 'key_path': str(folder / 'key.pem')}},
        ], 'outbounds': [{'type': 'direct'}]}
        if observe_sni:
            handshake = sni_handshake_server(folder)
            servers.append(handshake)
            threading.Thread(target=handshake.serve_forever, daemon=True).start()
        else:
            cfg['inbounds'].append({'type': 'http', 'listen': '127.0.0.1', 'listen_port': 9443, 'tls': {'enabled': True, 'certificate_path': str(folder / 'cert.pem'), 'key_path': str(folder / 'key.pem')}})
        cfg['inbounds'].append({'type': 'vless', 'listen': os.environ.get('VELUM_TEST_ENDPOINT_LISTEN', '198.18.0.2'), 'listen_port': 8444, 'users': [{'uuid': '00000000-0000-4000-8000-000000000001', 'flow': 'xtls-rprx-vision'}], 'tls': {'enabled': True, 'server_name': 'localhost', 'reality': {'enabled': True, 'private_key': (folder / 'reality-private').read_text(), 'short_id': ['abcd'], 'handshake': {'server': '127.0.0.1', 'server_port': 9443}}}})
        path = folder / 'server.json'
        path.write_text(json.dumps(cfg))
        with (folder / 'server.log').open('w') as log:
            process = subprocess.Popen([str(CORE), 'run', '-c', str(path)], stdout=log, stderr=log)
            processes.append(process)
            time.sleep(.3)
            if process.poll() is not None:
                raise RuntimeError((folder / 'server.log').read_text())
            xray_cfg = {
                'log': {'loglevel': 'debug'},
                'inbounds': [{'listen': os.environ.get('VELUM_TEST_ENDPOINT_LISTEN', '198.18.0.2'), 'port': 8445, 'protocol': 'vless',
                    'settings': {'clients': [{'id': '00000000-0000-4000-8000-000000000001'}], 'decryption': 'none'},
                    'streamSettings': {'network': 'xhttp', 'security': 'reality',
                        'realitySettings': {'show': True, 'dest': '127.0.0.1:9443', 'serverNames': ['localhost'],
                            'privateKey': (folder / 'reality-private').read_text(), 'shortIds': ['abcd']},
                        'xhttpSettings': {'path': '/xhttp-test', 'mode': 'auto'}}}],
                'outbounds': [{'protocol': 'freedom', 'tag': 'direct', 'settings': {'finalRules': [{'action': 'allow', 'ip': ['198.19.0.0/24', 'fd00:19::/64', '1.1.1.1/32']}]}}],
            }
            xray_path = folder / 'xray-server.json'
            xray_path.write_text(json.dumps(xray_cfg))
            with (folder / 'xray-server.log').open('w') as xray_log:
                xray_server = subprocess.Popen([str(XRAY), 'run', '-c', str(xray_path)], stdout=xray_log, stderr=xray_log)
                processes.append(xray_server)
                time.sleep(.3)
                if xray_server.poll() is not None:
                    raise RuntimeError((folder / 'xray-server.log').read_text())
            (folder / 'peer-ready').touch()
            process.wait()
    finally:
        for process in processes:
            stop(process)
        for server in servers:
            server.server_close()


def rejected_switches(folder, api, current, candidate):
    """Keep one established stream alive across real endpoint and validation failures."""
    tun = socket.if_nametoindex('velum0')
    before = routing_snapshot()
    with contextlib.closing(http.client.HTTPConnection('198.19.0.2', 8080, timeout=5)) as stream:
        stream.connect()
        original = stream.sock

        def still_connected(label):
            stream.request('GET', '/' + label)
            with stream.getresponse() as response:
                assert response.status == 200 and json.load(response) == {'peer': '198.19.0.2', 'path': '/' + label}
            assert stream.sock is original, 'The established TCP stream was replaced'
            assert socket.if_nametoindex('velum0') == tun
            assert routing_snapshot() == before, 'Rejected candidate changed kernel rules or routes'
            status = api('status')
            for key in ('state', 'mode', 'activeProfile', 'connectedAt', 'engine', 'endpoint'):
                assert status[key] == current[key], (key, status)

        def rejected(reply, reason):
            assert reason in reply['error'] and reply['state'] == 'running', reply
            assert reply['activeProfile'] == current['activeProfile'], reply
            still_connected('after-' + reason)
            assert http_proof('198.19.0.2', 'new-request-' + reason)['peer'] == '198.19.0.2'
            print(f'PASS {current["engine"]} rejected {reason}: TUN, existing and new HTTP requests work', flush=True)

        still_connected('before-failures')
        # A private resolver view also covers hosts whose resolv.conf points into /run.
        # Hold the reply while sending another request over the existing tunnel.
        resolver = folder / 'resolver'
        resolver.mkdir(exist_ok=True)
        (resolver / 'resolv.conf').write_text('nameserver 127.0.0.53\n')
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as dns, ThreadPoolExecutor(max_workers=1) as pool:
            dns.bind(('127.0.0.53', 53))
            dns.settimeout(4)
            run('mount', '--bind', str(resolver), '/etc')
            try:
                pending = pool.submit(api, 'connect', {'uri': candidate.replace('198.18.0.2', 'missing.velum.test')}, 400)
                query, sender = dns.recvfrom(1024)
                assert query[12:].startswith(b'\x07missing\x05velum\x04test\0'), query
                still_connected('pending-dns')
                assert not pending.done(), 'Candidate did not wait for endpoint DNS'
                dns.sendto(query[:2] + struct.pack('!HHHHH', 0x8183, 1, 0, 0, 0) + query[12:], sender)
                rejected(pending.result(timeout=4), 'NXDOMAIN')
            finally:
                run('umount', '/etc')

        bad_rule = {'action': 'direct', 'type': 'cidr', 'value': '198.19.0.2/99'}
        for reason, body in [
            ('DNS', {'uri': candidate, 'settings': {'dns': 'local'}}),
            ('DNS', {'uri': candidate, 'settings': {
                'directDns': 'udp://224.0.0.1:53', 'routeMode': 'rules',
                'rules': [{'action': 'direct', 'type': 'domain', 'value': 'order.test'}]}}),
            ('CIDR', {'uri': candidate, 'settings': {'routeMode': 'rules', 'rules': [bad_rule]}}),
            ('UUID', {'uri': 'vless://invalid@198.18.0.2:8445'}),
        ]:
            rejected(api('connect', body, 400), reason)


def latency_summary(samples_ns):
    """Nearest-rank percentiles. Round only after selecting the samples."""
    ordered = sorted(samples_ns)
    if not ordered:
        raise ValueError('No latency samples collected')

    def percentile(p):
        rank = (len(ordered) * p + 99) // 100
        return round(ordered[rank - 1] / 1_000_000, 3)

    return {'n': len(ordered), 'p50': percentile(50), 'p95': percentile(95), 'maximum': percentile(100)}


def daemon_resources(daemon):
    """Read only the velumd child launched by this fixture, excluding its workers."""
    if daemon.poll() is not None:
        raise RuntimeError('velumd exited during switch measurements')
    proc = Path('/proc') / str(daemon.pid)
    # Skip pid and parenthesized comm (which can itself contain spaces or ')').
    # utime, stime and rss are fields 14, 15 and 24 in /proc/pid/stat.
    fields = (proc / 'stat').read_text().rsplit(') ', 1)[1].split()
    return {
        'fds': len(list((proc / 'fd').iterdir())),
        'rss_kib': int(fields[21]) * os.sysconf('SC_PAGE_SIZE') // 1024,
        'cpu_ms': round((int(fields[11]) + int(fields[12])) * 1000 / os.sysconf('SC_CLK_TCK')),
    }


def measure_switches(daemon, api, switch, vision, xhttp, cycles):
    finished = threading.Event()
    status_idle = threading.Lock()
    status_ns = []
    proof_ns = {'vision': [], 'xhttp': []}
    marks = [daemon_resources(daemon)]

    def monitor_status():
        while not finished.is_set():
            with status_idle:
                start = time.monotonic_ns()
                reply = api('status')
                status_ns.append(time.monotonic_ns() - start)
                assert reply['state'] in {'running', 'connecting', 'disconnecting', 'disconnected', 'reconnecting'}
            finished.wait(STATUS_INTERVAL_MS / 1000)

    with ThreadPoolExecutor(max_workers=1) as pool:
        monitor = pool.submit(monitor_status)
        try:
            for cycle in range(1, cycles + 1):
                for kind, uri in [('vision', vision), ('xhttp', xhttp)]:
                    if monitor.done():
                        monitor.result()  # Propagate a failed status probe immediately.
                    switch(uri, f'measure-{cycle}-{kind}', samples=proof_ns[kind])
                # Sample the same XHTTP phase without a probe socket in flight.
                with status_idle:
                    marks.append(daemon_resources(daemon))
        finally:
            finished.set()
        monitor.result()

    return {
        'cycles': cycles, 'kernel': os.uname().release, 'arch': os.uname().machine,
        'status_interval_ms': STATUS_INTERVAL_MS, 'status_ms': latency_summary(status_ns),
        'proof_ms': {kind: latency_summary(samples) for kind, samples in proof_ns.items()},
        'daemon': marks,
    }


def active_profile_switches(folder, api, vision, xhttp, baseline, daemon, switch_cycles, soak_cycles=0):
    # Both servers proxy to the same origin. Measure packets on the physical
    # lab interface so a stale tunnel cannot pass using just the status label.
    chain = ('ip', 'velum_fixture', 'transport')
    run('nft', 'add', 'chain', *chain, '{ type filter hook output priority 0; policy accept; }')

    def switch(uri, label, *, reconnect=False, samples=None):
        if samples is not None:
            start = time.monotonic_ns()
        result = api('reconnect', {}) if reconnect else api('connect', {'uri': uri})
        engine = 'sing-box+xray' if uri == xhttp else 'sing-box'
        for status in (result, api('status')):
            assert status['state'] == 'running' and status['mode'] == 'tun', status
            assert status['activeProfile'] == hashlib.sha256(uri.encode()).hexdigest()[:16], status
            assert status['engine'] == engine and status['endpoint']['ip'] == '198.18.0.2', status
        port = urllib.parse.urlsplit(uri).port
        run('nft', 'flush', 'chain', *chain)
        run('nft', 'add', 'rule', *chain, 'oifname', 'lab0', 'ip', 'daddr', '198.18.0.2',
            'tcp', 'dport', str(port), 'counter')
        proof = http_proof('198.19.0.2', label, timeout=SWITCH_HTTP_TIMEOUT)
        assert proof == {'peer': '198.19.0.2', 'path': '/' + label}, proof
        records = json.loads(run('nft', '-j', 'list', 'chain', *chain))['nftables']
        assert any(expr.get('counter', {}).get('packets', 0) > 0
                   for record in records for expr in record.get('rule', {}).get('expr', [])), records
        if samples is not None:
            samples.append(time.monotonic_ns() - start)
        print(f'PASS {label}: TUN HTTP through {engine} on TCP port {port}', flush=True)
        return result

    current = switch(vision, 'vision')
    rejected_switches(folder, api, current, xhttp)
    switch(vision, 'vision-reconnect-after-rejection', reconnect=True)
    current = switch(xhttp, 'vision-to-xhttp')
    rejected_switches(folder, api, current, vision)
    switch(xhttp, 'xhttp-reconnect-after-rejection', reconnect=True)
    switch(vision, 'xhttp-to-vision')
    # Each XHTTP start allocates a fresh SOCKS bridge and Clash API. A running
    # snapshot alone can precede a bind failure, so exercise both data paths.
    for cycle in range(1, 5):
        switch(xhttp, f'cycle-{cycle}-xhttp')
        switch(vision, f'cycle-{cycle}-vision')

    def disconnect():
        assert api('disconnect', {})['state'] == 'disconnected'
        wait_for(lambda: 'velum0' not in run('ip', '-j', 'link'))
        assert routing_snapshot() == baseline, 'Profile switches left stale routes or rules'

    disconnect()
    metrics = {}
    if soak_cycles:
        measure = runpy.run_path(str(Path(__file__).with_name('linux_soak.py')))['measure']
        metrics['soak'] = measure(daemon, daemon_resources, switch, disconnect, vision, xhttp, soak_cycles)
    switch(xhttp, 'xhttp-after-disconnect')
    if switch_cycles:
        metrics.update(measure_switches(daemon, api, switch, vision, xhttp, switch_cycles))
    return metrics or None


def reality_profiles(public, server='198.18.0.2'):
    base = f'vless://00000000-0000-4000-8000-000000000001@{server}'
    vision = f'{base}:8444?security=reality&type=tcp&sni=localhost&pbk={public}&sid=abcd&flow=xtls-rprx-vision'
    xhttp = f'{base}:8445?security=reality&type=xhttp&sni=localhost&pbk={public}&sid=abcd&path=%2Fxhttp-test&mode=auto&fp=chrome'
    return vision, xhttp


def check_reality_sni(folder, api, vision, xhttp, baseline):
    sni_log = folder / 'sni.log'
    origin_log = folder / 'origin.log'
    sni_log.touch()
    origin_log.touch()

    for label, good, engine in [('vision', vision, 'sing-box'), ('xhttp', xhttp, 'sing-box+xray')]:
        # Keep the dialled IP, port, public key and short ID fixed. A wrong name
        # can still produce a running local TUN, so require a real HTTP receipt.
        for step, key, name in [
            ('valid', 'sni', 'localhost'),
            ('wrong', 'sni', f'wrong-{label}.invalid'),
            ('alias', 'sni=&serverName', 'localhost'),
            ('wrong-alias', 'sni=&serverName', f'wrong-alias-{label}.invalid'),
            ('recovered', 'sni', 'localhost'),
        ]:
            uri = good.replace('sni=localhost', f'{key}={name}')
            start = len(sni_log.read_text().splitlines())
            path = f'sni-{label}-{step}'
            status = api('connect', {'uri': uri})
            assert status['state'] == 'running' and status['mode'] == 'tun' and status['engine'] == engine, status
            assert status['activeProfile'] == hashlib.sha256(uri.encode()).hexdigest()[:16], status
            assert status['endpoint']['ip'] == '198.18.0.2', status
            if name != 'localhost':
                try:
                    http_proof('198.19.0.2', path, timeout=4)
                except urllib.error.HTTPError:
                    raise
                except OSError:
                    pass
                else:
                    raise AssertionError('HTTP succeeded with an incorrect Reality SNI')
            else:
                proof = http_proof('198.19.0.2', path, timeout=SWITCH_HTTP_TIMEOUT)
                assert proof == {'peer': '198.19.0.2', 'path': '/' + path}, proof
            assert api('disconnect', {})['state'] == 'disconnected'
            wait_for(lambda: 'velum0' not in run('ip', '-j', 'link'))
            assert routing_snapshot() == baseline, 'SNI fixture left stale routes or rules'
            observed = sni_log.read_text().splitlines()[start:]
            assert set(observed) == {name}, (path, observed)
            reached = '/' + path in origin_log.read_text().splitlines()
            assert reached == (name == 'localhost'), (path, reached)
            print(f'PASS {path}: {engine} ClientHello SNI={name}, origin reached={reached}', flush=True)


def isolated(switch_cycles=0, geo_dir=None, sni_only=False, soak_cycles=0, game_geosites=(), *, import_geo_api=False,
             example_profiles=False, dns_overlap=False, geo_snapshots=None, udp_share=False, udp_delayed=False):
    require_isolation(is_peer=False)
    if {name for _, name in socket.if_nameindex()} != {'lo'}:
        raise RuntimeError('Refusing to change a nonempty network namespace')
    run('mount', '--make-rprivate', '/')
    run('mount', '-t', 'tmpfs', '-o', 'mode=0755', 'tmpfs', '/run')
    with tempfile.TemporaryDirectory(prefix='velum-network-') as tmp:
        folder = Path(tmp)
        if dns_overlap:
            (folder / 'dns-overlap').mkdir()
        if sni_only:
            (folder / 'sni-only').touch()
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-keyout', str(folder / 'key.pem'), '-out', str(folder / 'cert.pem'), '-days', '1', '-subj', '/CN=Velum network test', '-addext', 'subjectAltName=DNS:localhost,IP:198.18.0.2,IP:1.1.1.1'], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        keys = run(str(CORE), 'generate', 'reality-keypair').splitlines()
        private = next(line.split(':', 1)[1].strip() for line in keys if line.startswith('PrivateKey:'))
        public = next(line.split(':', 1)[1].strip() for line in keys if line.startswith('PublicKey:'))
        (folder / 'reality-private').write_text(private)
        peer_process = subprocess.Popen(['unshare', '--net', sys.executable, str(Path(__file__).resolve()), '--peer', tmp])
        daemon = None
        try:
            # Wait for unshare to enter its network namespace before moving the link.
            wait_for(lambda: os.readlink(f'/proc/{peer_process.pid}/ns/net') != os.readlink('/proc/self/ns/net'), peer_process)
            run('ip', 'link', 'set', 'lo', 'up')
            if not sni_only:
                check_rules = runpy.run_path(str(ROOT / 'scripts/testdata/xray-network-rules.py'))['check']
                check_rules(sys.modules[__name__], folder)
            run('ip', 'link', 'add', 'lab0', 'type', 'veth', 'peer', 'name', 'lab1')
            run('ip', 'link', 'set', 'lab1', 'netns', str(peer_process.pid))
            def remote(*args):
                return run('nsenter', '-t', str(peer_process.pid), '-n', '--', *args)
            for command in [('ip', 'link', 'set', 'lo', 'up'), ('ip', 'link', 'set', 'lab1', 'up'), ('ip', 'addr', 'add', '198.18.0.2/24', 'dev', 'lab1'), ('ip', 'addr', 'add', '198.19.0.2/32', 'dev', 'lo'), ('ip', 'addr', 'add', '1.1.1.1/32', 'dev', 'lo'), ('ip', '-6', 'addr', 'add', 'fd00:18::2/64', 'dev', 'lab1', 'nodad'), ('ip', '-6', 'addr', 'add', 'fd00:19::2/128', 'dev', 'lo', 'nodad')]:
                remote(*command)
            if geo_dir:
                remote('ip', 'addr', 'add', '2.16.20.1/32', 'dev', 'lo')
                (folder / 'geo-peer').touch()
            if geo_snapshots:
                for address in (GEO_ADDED, GEO_REMOVED):
                    remote('ip', 'addr', 'add', address + '/32', 'dev', 'lo')
                (folder / 'geo-snapshots').touch()
            remote('ip', 'addr', 'add', '198.20.0.2/32', 'dev', 'lo')
            remote('ip', '-6', 'addr', 'add', 'fd00:20::2/128', 'dev', 'lo', 'nodad')
            run('ip', 'link', 'set', 'lab0', 'up')
            for n in ['all', 'lab0']:
                Path('/proc/sys/net/ipv4/conf/' + n + '/rp_filter').write_text('1')
            run('ip', 'addr', 'add', '198.18.0.1/24', 'dev', 'lab0')
            run('ip', '-6', 'addr', 'add', 'fd00:18::1/64', 'dev', 'lab0', 'nodad')
            run('ip', 'route', 'add', 'default', 'via', '198.18.0.2')
            run('ip', '-6', 'route', 'add', 'default', 'via', 'fd00:18::2')
            (folder / 'network-ready').touch()
            wait_for(lambda: (folder / 'peer-ready').exists(), peer_process)
            # Auto-created IPv6 link-local addresses finish DAD asynchronously.
            # Snapshot only stable fixture state; do not mistake kernel DAD for a TUN leak.
            wait_for(lambda: 'tentative' not in run('ip', '-6', 'addr', 'show', 'dev', 'lab0'))
            wait_for(lambda: 'tentative' not in remote('ip', '-6', 'addr', 'show', 'dev', 'lab1'))
            baseline = routing_snapshot()
            token = secrets.token_hex(32)
            token_path = folder / 'token'
            token_path.write_text(token)
            token_path.chmod(0o600)
            env = dict(os.environ, TMPDIR=str(folder), SSL_CERT_FILE=str(folder / 'cert.pem'), DBUS_SYSTEM_BUS_ADDRESS='unix:path=/nonexistent-velum-lab-bus')
            # The runner can itself be a systemd unit. This standalone daemon
            # has neither the package's token path nor a socket-activated helper.
            env['INVOCATION_ID'] = 'isolated-network-test'
            with (folder / 'daemon.log').open('w') as log:
                daemon = subprocess.Popen([str(DAEMON), '--tun', '--interface', 'lab0', '--core', str(CORE), '--xray', str(XRAY), '--token-file', str(token_path)], env=env, stdout=log, stderr=log)
            def api(path, body=None, expected=200):
                req = urllib.request.Request('http://127.0.0.1:27841/v1/' + path, data=None if body is None else json.dumps(body).encode(), headers={'Authorization': 'Bearer ' + token, 'Content-Type': 'application/json'})
                try:
                    with HTTP.open(req, timeout=API_TIMEOUT) as response:
                        code, payload = response.status, json.load(response)
                except urllib.error.HTTPError as error:
                    with error:
                        code, payload = error.code, json.load(error)
                assert code == expected, (path, code, payload)
                return payload
            wait_for(lambda: api('status'), daemon)
            assert api('status')['serviceMode'] == 'console'
            vless, xhttp = reality_profiles(public)
            if sni_only:
                return check_reality_sni(folder, api, vless, xhttp + '&host=http-only.invalid', baseline)
            if import_geo_api:
                assert api('status')['state'] == 'disconnected'
                imports = [*game_geosites, 'steam'] if example_profiles else game_geosites
                datasets = prepare_geo(api, folder, geo_dir, imports, import_geo_api=True)
                assert api('status')['state'] == 'disconnected' and routing_snapshot() == baseline
                print('PASS offline Geo API import before first tunnel:', ', '.join(datasets), flush=True)
            result = api('connect', {'uri': 'hy2://velum-local-test@198.18.0.2:8443?sni=localhost'})
            assert result['state'] == 'running', result
            for address in ('198.19.0.2', 'fd00:19::2'):
                route = run('ip', '-6' if ':' in address else '-4', 'route', 'get', address)
                assert 'velum0' in route, route
                url = f'http://[{address}]:8080/proof' if ':' in address else f'http://{address}:8080/proof'
                with HTTP.open(url, timeout=8) as response:
                    data = json.load(response)
                assert data['peer'] not in ('198.18.0.1', 'fd00:18::1'), data
                print(f'PASS TUN HTTP {address}: tunnel egress {data["peer"]}', flush=True)
            for qtype, address in [(1, '198.19.0.2'), (28, 'fd00:19::2')]:
                query = b'VT' + struct.pack('!HHHHH', 0x100, 1, 0, 0, 0) + b'\x06origin\x05velum\x04test\0' + struct.pack('!HH', qtype, 1)
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as dns:
                    dns.settimeout(8)
                    dns.sendto(query, ('192.0.2.53', 53))
                    answer, _ = dns.recvfrom(4096)
                assert answer[:2] == b'VT' and struct.unpack('!H', answer[6:8])[0] == 1, answer.hex()
                assert ipaddress.ip_address(address).packed in answer, answer.hex()
                print(f'PASS TUN DNS type {qtype}: hijack -> proxy DoH -> {address}', flush=True)
            assert api('disconnect', {})['state'] == 'disconnected'
            wait_for(lambda: 'velum0' not in run('ip', '-j', 'link'))
            assert routing_snapshot() == baseline, 'Policy rules/routes not restored: extra=' + str(set(routing_snapshot())-set(baseline)) + '; missing=' + str(set(baseline)-set(routing_snapshot()))
            print('PASS disconnect: TUN removed, IPv4/IPv6 policy rules restored', flush=True)
            if dns_overlap:
                check_dns_overlap(api, folder, baseline)
            if not import_geo_api:
                datasets = prepare_geo(api, folder, geo_dir, game_geosites)
            if geo_dir:
                (folder / 'geo-aaaa').write_text(geo_ipv6_probe(datasets['geoip:ru']))
                check_domain_dns(api, folder, geo=True)
            check_mixed_destinations(api, folder, baseline, geo=bool(datasets), game_geosites=game_geosites)
            check_destination_rules(api, folder, baseline, datasets, import_geo_api, xhttp=xhttp,
                                    example_profiles=example_profiles, geo_snapshots=geo_snapshots,
                                    udp_share=udp_share, udp_delayed=udp_delayed)
            before_dns_rpf = reverse_path_drops()
            try:
                check_domain_dns(api, folder)
            finally:
                print('DIAG split DNS reverse path drops:', reverse_path_drops() - before_dns_rpf, flush=True)
            assert reverse_path_drops() == before_dns_rpf, 'Direct DNS reply dropped by strict rp_filter'
            assert routing_snapshot() == baseline, 'Policy rules/routes changed after domain DNS test'
            assert api('connect', {'uri': 'hy2://velum-local-test@198.18.0.2:8443?sni=localhost', 'exclusions': ['198.19.0.0/24', '198.19.0.0/25', '198.19.0.2/32', 'fd00:19::/64', 'fd00:19::/96', 'fd00:19::2/128']})['state'] == 'running'
            print('DIAG strict rp_filter:', {n: Path('/proc/sys/net/ipv4/conf/' + n + '/rp_filter').read_text().strip() for n in ['all', 'lab0']}, flush=True)
            before_rpf = reverse_path_drops()
            record_routing(peer_process.pid, 'direct CIDR active')
            with capture_packets(folder, peer_process.pid):
                for address, expected in [('198.19.0.2', '198.18.0.1'), ('fd00:19::2', 'fd00:18::1')]:
                    proof = http_proof(address, 'direct')
                    assert proof['peer'] == expected, proof
                    print(f'PASS CIDR direct {address}: physical egress {expected}', flush=True)
            assert reverse_path_drops() == before_rpf, 'Strict reverse-path validation dropped direct replies'
            for address in ['198.20.0.2', 'fd00:20::2']:
                proof = http_proof(address, 'nonexcluded')
                assert proof['peer'] == address, proof
                print(f'PASS nonexcluded {address}: VPN egress', flush=True)
            # Even DNS addresses inside excluded CIDRs must retain hijack precedence.
            for family, dns_host in [(socket.AF_INET, '198.19.0.53'), (socket.AF_INET6, 'fd00:19::53')]:
                for stream in [False, True]:
                    query = b'DR' + struct.pack('!HHHHH', 0x100, 1, 0, 0, 0) + b'\x06origin\x05velum\x04test\0' + struct.pack('!HH', 1, 1)
                    with socket.socket(family, socket.SOCK_STREAM if stream else socket.SOCK_DGRAM) as dns:
                        dns.settimeout(5)
                        dns.connect((dns_host, 53))
                        dns.sendall(struct.pack('!H', len(query)) + query if stream else query)
                        if stream:
                            n = struct.unpack('!H', read_exact(dns, 2))[0]
                            answer = read_exact(dns, n)
                        else:
                            answer = dns.recv(4096)
                    assert answer[:2] == b'DR' and ipaddress.ip_address('198.19.0.2').packed in answer, answer.hex()
                    print(f'PASS excluded DNS {dns_host} {"TCP" if stream else "UDP"}: hijack retained', flush=True)
            # Removing only our fixture's physical defaults must fail direct, never loop/fallback to VPN.
            for version, gateway, target, source in [('-4', '198.18.0.2', '198.19.0.2', '198.18.0.1'), ('-6', 'fd00:18::2', 'fd00:19::2', 'fd00:18::1')]:
                run('ip', version, 'route', 'del', 'default', 'via', gateway, 'dev', 'lab0')
                try:
                    route = subprocess.run(['ip', version, 'route', 'get', target, 'from', source], capture_output=True, text=True)
                    assert route.returncode != 0 and 'unreachable' in route.stderr.lower(), route
                    started = time.monotonic()
                    with capture_packets(folder, peer_process.pid):
                        try:
                            http_proof(target, 'unreachable', timeout=8)
                        except TimeoutError:
                            raise AssertionError('Core did not report direct route failure')
                        except OSError:
                            pass
                        else:
                            raise AssertionError('Missing direct route fell back to proxy')
                    assert time.monotonic() - started < 7, 'Direct route failure exceeded bounded core dial timeout'
                    proof = http_proof('198.20.0.2' if version == '-4' else 'fd00:20::2', 'still-vpn')
                    assert proof['peer'] in ['198.20.0.2', 'fd00:20::2'], proof
                    print(f'PASS unavailable direct route {version}: bounded failure, VPN retained', flush=True)
                finally:
                    run('ip', version, 'route', 'add', 'default', 'via', gateway, 'dev', 'lab0')
            assert api('disconnect', {})['state'] == 'disconnected'
            wait_for(lambda: 'velum0' not in run('ip', '-j', 'link'))
            assert routing_snapshot() == baseline, 'extra=' + str(set(routing_snapshot())-set(baseline)) + '; missing=' + str(set(baseline)-set(routing_snapshot()))
            assert api('connect', {'uri': 'hy2://velum-local-test@198.18.0.2:8443?sni=localhost',
                'exclusions': ['198.19.0.0/24', 'fd00:19::/64'], 'settings': {'routeMode': 'rules', 'rules': [
                    {'action': 'block', 'type': 'cidr', 'value': '198.19.0.2/32'},
                    {'action': 'block', 'type': 'cidr', 'value': 'fd00:19::2/128'}]}})['state'] == 'running'
            for address in ['198.19.0.2', 'fd00:19::2']:
                try:
                    http_proof(address, 'must-block', timeout=3)
                except OSError:
                    pass
                else:
                    raise AssertionError('Kernel direct rules bypassed higher-priority block')
            print('PASS block rules retain precedence over CIDR exclusions', flush=True)
            assert api('disconnect', {})['state'] == 'disconnected'
            assert routing_snapshot() == baseline, 'extra=' + str(set(routing_snapshot())-set(baseline)) + '; missing=' + str(set(baseline)-set(routing_snapshot()))
            run('nft', 'add', 'table', 'ip', 'velum_fixture')
            metrics = active_profile_switches(folder, api, vless, xhttp, baseline, daemon, switch_cycles, soak_cycles)
            # Model a host INPUT firewall that rejects synthetic new TCP
            # connections from the old system stack's local forwarder.
            run('nft', 'add', 'chain', 'ip', 'velum_fixture', 'input',
                '{ type filter hook input priority 0; policy accept; }')
            run('nft', 'add', 'rule', 'ip', 'velum_fixture', 'input',
                'iifname', 'velum0', 'ip', 'saddr', '172.28.0.2', 'ip', 'daddr',
                '172.28.0.1', 'tcp', 'flags', 'syn', 'counter', 'drop')
            assert http_proof('198.19.0.2', 'xhttp-filtered')['peer'] == '198.19.0.2'
            assert 'counter packets 0 ' in run('nft', 'list', 'chain', 'ip', 'velum_fixture', 'input')
            print('PASS Linux TUN TCP passes with an INPUT filter blocking synthetic TCP', flush=True)

            daemon.terminate()
            daemon.wait(timeout=10)
            wait_for(lambda: 'velum0' not in run('ip', '-j', 'link'))
            assert routing_snapshot() == baseline, 'Policy rules/routes not restored: extra=' + str(set(routing_snapshot())-set(baseline)) + '; missing=' + str(set(baseline)-set(routing_snapshot()))
            print('PASS SIGTERM: child stopped, TUN and policy rules removed', flush=True)
            if metrics is not None:
                print('MEASURE', json.dumps(metrics), flush=True)
        except Exception:
            try:
                print('Core diagnostic entries:', json.dumps(api('logs')), file=sys.stderr)
            except Exception:
                pass
            for proc in Path('/proc').iterdir():
                if not proc.name.isdigit(): continue
                try:
                    if os.readlink(proc / 'ns/net') == os.readlink('/proc/self/ns/net'):
                        held = [str(fd) for fd in (proc / 'fd').iterdir() if os.readlink(fd) == '/dev/net/tun']
                        if held: print('TUN holder:', proc.name, (proc / 'comm').read_text().strip(), held, file=sys.stderr)
                except (OSError, PermissionError): pass
            print('Links at failure:', run('ip', '-j', 'link'), file=sys.stderr)
            print('Rules at failure:', run('ip', 'rule'), file=sys.stderr)
            for name in ('daemon.log', 'server.log', 'xray-server.log'):
                path = folder / name
                if path.exists():
                    print(f'{name}:\n{path.read_text()[-6000:]}', file=sys.stderr)
            raise
        finally:
            stop(daemon)
            stop(peer_process)


def main(argv):
    if len(argv) == 2 and argv[0] == '--peer':
        return peer(Path(argv[1]))
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--isolated', action='store_true', help=argparse.SUPPRESS)
    parser.add_argument('--udp-delayed', action='store_true', help='check delayed XHTTP UDP replies after port reuse')
    parser.add_argument('--udp-share', action='store_true', help='check XHTTP routing for simultaneous UDP port owners')
    parser.add_argument('--dns-overlap', action='store_true', help='check concurrent UDP DNS over Hysteria2 across a query timeout')
    parser.add_argument('--sni-only', action='store_true', help='verify Reality ClientHello SNI and HTTP delivery for Vision and XHTTP')
    geo = parser.add_mutually_exclusive_group()
    geo.add_argument('--geo-snapshots', type=Path, help='test offline opt-in and rollback from DIR/<revision>/geo')
    geo.add_argument('--geo-dir', type=Path, help='verified offline catalog cache for real GeoIP/GeoSite packet tests')
    parser.add_argument('--import-geo-api', action='store_true',
                        help='import verified --geo-dir files via the daemon API before the first tunnel')
    parser.add_argument('--example-profiles', action='store_true',
                        help='test both routing examples with offline GeoIP RU and GeoSite Steam and Epic')
    parser.add_argument('--game-geosite', nargs='+', choices=GAME_GEOSITES, default=(),
                        help='also test selected gaming GeoSite sets from --geo-dir')
    parser.add_argument('--switch-cycles', type=int, metavar='N',
                        help='measure N additional Vision/XHTTP cycles in the isolated lab')
    parser.add_argument('--soak-cycles', type=int, metavar='N',
                        help='measure N connect, Vision to XHTTP switch and disconnect cycles in the isolated lab')
    args = parser.parse_args(argv)
    if args.sni_only and args.udp_delayed:
        parser.error('--udp-delayed cannot be combined with --sni-only')
    if args.sni_only and args.udp_share:
        parser.error('--udp-share cannot be combined with --sni-only')
    if args.sni_only and args.geo_snapshots:
        parser.error('--geo-snapshots cannot be combined with --sni-only')
    if args.import_geo_api and not args.geo_dir:
        parser.error('--import-geo-api requires --geo-dir')
    if args.example_profiles and not args.import_geo_api:
        parser.error('--example-profiles requires --geo-dir and --import-geo-api')
    if args.game_geosite and not args.geo_dir:
        parser.error('--game-geosite requires --geo-dir')
    if args.switch_cycles is not None and args.switch_cycles < 1:
        parser.error('--switch-cycles must be a positive integer')
    if args.soak_cycles is not None and args.soak_cycles < 1:
        parser.error('--soak-cycles must be a positive integer')
    if args.sni_only and (args.dns_overlap or args.geo_dir or args.switch_cycles or args.soak_cycles):
        parser.error('--sni-only cannot be combined with --dns-overlap, --geo-dir, --switch-cycles or --soak-cycles')
    if args.isolated:
        options = {'import_geo_api': True} if args.import_geo_api else {}
        if args.geo_snapshots:
            options['geo_snapshots'] = args.geo_snapshots
        if args.udp_delayed:
            options['udp_delayed'] = True
        if args.udp_share:
            options['udp_share'] = True
        if args.dns_overlap:
            options['dns_overlap'] = True
        if args.example_profiles:
            options['example_profiles'] = True
        return isolated(args.switch_cycles or 0, args.geo_dir, args.sni_only, args.soak_cycles or 0,
                        args.game_geosite, **options)
    if not XRAY.is_file():
        raise SystemExit('Build the pinned Xray companion first: make xray')
    if sys.platform != 'linux':
        raise SystemExit('This test requires Linux')
    env = dict(os.environ, VELUM_NETWORK_HOST_NETNS=os.readlink('/proc/self/ns/net'),
               VELUM_NETWORK_HOST_MNTNS=os.readlink('/proc/self/ns/mnt'),
               VELUM_NETWORK_HOST_PIDNS=os.readlink('/proc/self/ns/pid'))
    command = ['unshare', '--user', '--map-root-user', '--mount', '--net', '--pid', '--fork',
               '--mount-proc', '--kill-child=KILL', sys.executable, str(Path(__file__).resolve()), '--isolated']
    timeout = 90
    if not args.sni_only:
        # Six XHTTP updates and one rejection with status, capabilities, disconnect and TUN removal.
        timeout += 16 * API_TIMEOUT + 8 + 15 * PROCESS_PROBE_TIMEOUT
        # Two policies, two families, two UDP socket modes, three processes.
        timeout += 24 * PROCESS_PROBE_TIMEOUT
    if args.udp_delayed:
        command.append('--udp-delayed')
        timeout += 4 * (PROCESS_PROBE_TIMEOUT + 8 + 6)  # A, send barrier, B's receive windows
    if args.udp_share:
        command.append('--udp-share')
        timeout += 4 * (8 + 2 * PROCESS_PROBE_TIMEOUT)  # A ready, B probe, A recovery
    if args.dns_overlap:
        command.append('--dns-overlap')
        timeout += 2 * API_TIMEOUT + 25  # Connect, overlapping DNS deadlines, disconnect and cleanup
    if args.sni_only:
        command.append('--sni-only')
    if args.geo_snapshots:
        command.extend(['--geo-snapshots', str(args.geo_snapshots.resolve())])
        timeout += 14 * API_TIMEOUT + 5 * 8 * 4  # Inventory/import, connections, status and five packet matrices
    if args.geo_dir:
        command.extend(["--geo-dir", str(args.geo_dir.resolve())])
        timeout += 30 + 4 * API_TIMEOUT + 8  # GeoSite inventory, repair, retry and TCP proofs with diagnostics
    if args.import_geo_api:
        command.append('--import-geo-api')
        timeout += 2 * API_TIMEOUT
    if args.example_profiles:
        command.append('--example-profiles')
        timeout += 5 * API_TIMEOUT + 2 * (7 * 4 + 8)  # Steam import, two policies and packet probes
        timeout += 2 * API_TIMEOUT + 7 * 4 + 8  # GeoIP before Steam and Epic
        timeout += 4 * API_TIMEOUT + 2 * 3 * 4  # Two fresh tunnels and outage controls
    if args.game_geosite:
        command.extend(['--game-geosite', *args.game_geosite])
        timeout += 2 * API_TIMEOUT * len(args.game_geosite)
        if args.example_profiles and set(GAME_GEOSITES) <= set(args.game_geosite):
            timeout += 2 * API_TIMEOUT + (6 + 13) * 4 + 8  # Reordered two- and five-game controls
            timeout += 8 * API_TIMEOUT + (7 + 3 * 6 + 3 * 3) * 4 + 8  # Extra Geo policy and three outages
    if args.switch_cycles:
        command.extend(['--switch-cycles', str(args.switch_cycles)])
        # Two switches per cycle, each with connect, status and HTTP proof.
        timeout += args.switch_cycles * 2 * (2 * API_TIMEOUT + SWITCH_HTTP_TIMEOUT)
    if args.soak_cycles:
        command.extend(['--soak-cycles', str(args.soak_cycles)])
        # Also allow for disconnect, TUN removal and idle resource sampling.
        timeout += 8 + args.soak_cycles * (5 * API_TIMEOUT + 2 * SWITCH_HTTP_TIMEOUT + 16)
    subprocess.run(command, env=env, check=True, timeout=timeout)


if __name__ == '__main__':
    main(sys.argv[1:])
