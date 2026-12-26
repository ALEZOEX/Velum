"""Loopback-only SOCKS5 route witnesses for the isolated Android policy lab."""
from collections import Counter
from contextlib import contextmanager
import importlib.util
from io import BytesIO
import ipaddress
from pathlib import Path
import select
import socket
import struct
import threading


spec = importlib.util.spec_from_file_location('android_peer', Path(__file__).with_name('test-android-peer.py'))
peer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(peer)

DOMAINS = {
    'route.test': ('198.51.100.11', '2001:db8::11'),
    'sub.route.test': ('198.51.100.12', '2001:db8::12'),
    'other.test': ('198.51.100.13', '2001:db8::13'),
}
TARGETS = {peer.IPV4, peer.IPV6, *DOMAINS}
for addresses in DOMAINS.values():
    TARGETS.update(addresses)


# In-prefix and adjacent out-of-prefix SOCKS metadata for the pinned RU
# 2.16.20.0/23 and 2001:470:5:5c::/64. Never open a socket to these IPs.
GEOIP = (('2.16.21.17', '2.16.22.17'), ('2001:470:5:5c::17', '2001:470:5:5d::17'))
GEO_TCP = set()


def enable_geo():
    # Synthetic replies only. Never resolve these names outside the peer.
    for number, name in enumerate(('store.epicgames.com', 'epicgames-download1.akamaized.net',
                                   'fakeepicgames.com'), 14):
        DOMAINS[name] = (f'198.51.100.{number}', f'2001:db8::{number}')
        TARGETS.add(name)
        TARGETS.update(DOMAINS[name])
    for addresses in GEOIP:
        GEO_TCP.update(addresses)
    return GEOIP


DNS = ('192.0.2.53', 53)
LIMIT = 4096


def destination(stream):
    kind = peer.take(stream, 1)[0]
    if kind in (1, 4):
        host = str(ipaddress.ip_address(peer.take(stream, 4 if kind == 1 else 16)))
    elif kind == 3:
        size = peer.take(stream, 1)[0]
        host = peer.take(stream, size).decode('ascii').lower().removesuffix('.')
        if host not in DOMAINS:
            host = None
    else:
        raise ValueError('Unknown address type')
    return host, int.from_bytes(peer.take(stream, 2), 'big')


def dns_reply(data):
    if len(data) < 12:
        return None
    ident, flags, questions, answers, authority, _ = struct.unpack_from('!6H', data)
    if flags & 0xf800 or (questions, answers, authority) != (1, 0, 0):
        return None
    for domain, addresses in DOMAINS.items():
        name = b''.join(bytes([len(part)]) + part.encode() for part in domain.split('.')) + b'\0'
        end = 12 + len(name)
        if data[12:end].lower() != name or len(data) < end + 4:
            continue
        kind, qclass = struct.unpack_from('!HH', data, end)
        if kind not in (1, 28) or qclass != 1:
            return None
        address = ipaddress.ip_address(addresses[0 if kind == 1 else 1]).packed
        header = struct.pack('!6H', ident, 0x8480 | (flags & 0x0100), 1, 1, 0, 0)
        answer = struct.pack('!HHHIH', 0xc00c, kind, 1, 30, len(address)) + address
        return ('A' if kind == 1 else 'AAAA', domain), header + data[12:end + 4] + answer
    return None


def datagram(packet):
    if not packet.startswith(b'\0\0\0'):  # RSV and FRAG
        return None
    stream = BytesIO(packet)
    stream.seek(3)
    try:
        host, port = destination(stream)
    except (ValueError, EOFError):
        return None
    payload = stream.read()
    if not 0 < len(payload) <= LIMIT:
        return None
    if (host, port) == DNS:
        reply = dns_reply(payload)
        if reply:
            key, data = reply
            return key, peer.DNS_HEADER + data
    elif host in TARGETS and port == 18080:
        return ('UDP', host, port), packet
    return None


class RoutePeer(peer.Peer):
    timeout = 5

    def handle(self):
        if self.client_address[0] != peer.HOST or not peer.isolated():
            return
        try:
            version, count = peer.take(self.rfile, 2)
            if version != 5 or 0 not in peer.take(self.rfile, count):
                self.wfile.write(b'\x05\xff')
                return
            self.wfile.write(b'\x05\0')
            version, command, reserved = peer.take(self.rfile, 3)
            if version != 5 or reserved:
                return
            host, port = destination(self.rfile)
            if command == 1 and ((host in TARGETS and port in (18080, 18081))
                                 or (host in GEO_TCP and port == 18080)):
                self.server.record(('TCP', host, port))
                self.reply(0)
                self.echo()
            elif command == 3 and ((host in ('0.0.0.0', '::', peer.HOST, '::1') and port == 0)
                                   or (host, port) == DNS or (host in TARGETS and port == 18080)):
                self.associate()
            else:
                self.reply(2)
        except (ValueError, EOFError, OSError):
            return

    def echo(self):
        message = bytearray(self.rfile.readline(LIMIT))
        # A Host sniffing probe needs the complete HTTP header echoed back.
        if message.startswith(b'GET /'):
            while not message.endswith(b'\r\n\r\n'):
                line = self.rfile.readline(LIMIT - len(message))
                if not line:
                    return
                message.extend(line)
        if message.endswith(b'\n'):
            self.wfile.write(message)

    def associate(self):
        with socket.socket(type=socket.SOCK_DGRAM) as relay:
            relay.bind((peer.HOST, 0))
            self.reply(0, peer.EMULATOR_ALIAS, relay.getsockname()[1])
            sender = None
            while not self.server.stopping.is_set():
                ready, _, _ = select.select([self.connection, relay], [], [], 0.25)
                if self.connection in ready:
                    return
                if relay not in ready:
                    continue
                packet, source = relay.recvfrom(65535)
                if not peer.isolated():
                    return
                if source[0] != peer.HOST or (sender is not None and sender != source):
                    continue
                reply = datagram(packet)
                if reply:
                    sender = source
                    key, data = reply
                    self.server.record(key)
                    relay.sendto(data, source)


class RouteServer(peer.Server):
    daemon_threads = False  # Join handlers before releasing the lab.

    def __init__(self):
        if not peer.isolated():
            raise RuntimeError('A private Linux network namespace containing only lo is required')
        self.stopping = threading.Event()
        self.lock = threading.Lock()
        self.hits = Counter()
        super().__init__(peer.SOCKS, RoutePeer)

    def record(self, key):
        with self.lock:
            self.hits[key] += 1

    def snapshot(self):
        with self.lock:
            return self.hits.copy()


@contextmanager
def route_peer():
    """Yield a snapshot function counting (A/AAAA, name) and (TCP/UDP, host, port)."""
    with RouteServer() as server:
        thread = threading.Thread(target=server.serve_forever, args=(0.1,))
        thread.start()
        try:
            yield server.snapshot
        finally:
            server.stopping.set()
            server.shutdown()
            thread.join()
