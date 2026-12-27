"""Local userspace WireGuard peer for the guarded Windows ZIP test.

No command-line entry point. The caller checks the disposable host and the
local IPv4 address before constructing the fixture. The same fixture can be
exercised in a private Linux network namespace without a physical uplink.
"""
import base64
from contextlib import contextmanager, ExitStack
import ipaddress
import json
import re
import secrets
import select
import socket
import struct
import subprocess
import threading


LOCAL = '127.0.0.1'
# Only the two WireGuard stacks see the documentation prefixes.
# Each tuple is (server, client, loopback origin, host prefix length).
HOSTS = (('192.0.2.1', '192.0.2.2', LOCAL, 32),
         ('2001:db8:18::1', '2001:db8:18::2', '::1', 128))
PRIVATE = tuple(map(ipaddress.ip_network, ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16')))
TIMEOUT = 12
# Distinguish the blocked datagram from short keepalives and TCP ACKs.
LOSS_BYTES = 512


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def private_ipv4(host):
    ip = ipaddress.ip_address(host)
    return (str(ip) == host and any(ip in prefix for prefix in PRIVATE)
            and ip not in ipaddress.ip_network('172.28.0.0/30'))


def local_address(addresses, routes):
    rows = [row.split('|') for row in routes]
    defaults = {index for index, prefix, *_ in rows if prefix == '0.0.0.0/0'}
    local = {(index, prefix) for index, prefix, hop, *_ in rows if hop == '0.0.0.0'}
    candidates = []
    for row in addresses:
        host, index = row['ip'], str(row['index'])
        if (row['type'] != 'Unicast' or row['state'] != 'Preferred' or row['skip'] is not False
                or not 1 <= row['bits'] <= 32
                or not private_ipv4(host) or index not in defaults or (index, host + '/32') not in local):
            continue
        prefix = ipaddress.ip_network((host, row['bits']), strict=False)
        if prefix.prefixlen < 31 and ipaddress.ip_address(host) in (prefix.network_address, prefix.broadcast_address):
            continue
        candidates.append(host)
    require(len(candidates) == 1, 'Expected one local RFC1918 unicast address on the default interface')
    return candidates[0]


def keypair(core):
    # Never inherit child output or include it in exceptions. The pinned
    # sing-box CLI emits exactly two standard base64-encoded 32-byte keys.
    result = subprocess.run([core, 'generate', 'wg-keypair'], stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, timeout=10)
    match = re.fullmatch(rb'PrivateKey: ([A-Za-z0-9+/]{43}=)\r?\nPublicKey: ([A-Za-z0-9+/]{43}=)\r?\n',
                         result.stdout)
    require(result.returncode == 0 and match, 'WireGuard key generation failed')
    for value in match.groups():
        raw = base64.b64decode(value, validate=True)
        require(len(raw) == 32 and any(raw) and base64.b64encode(raw) == value, 'Invalid generated WireGuard key')
    return tuple(value.decode('ascii') for value in match.groups())


def peer_config(port, private, public, ports):
    rules = []
    addresses, allowed = [], []
    for (peer, client, origin, bits), pair in zip(HOSTS, ports, strict=True):
        addresses.append(f'{peer}/{bits}')
        allowed.append(f'{client}/{bits}')
        # sing-box first checks the tunnel destination, then maps the
        # endpoint's own host address to the corresponding loopback.
        for network, target in zip(('tcp', 'udp'), pair, strict=True):
            require(1024 <= target <= 65535, 'Unexpected origin port')
            rules.append({
                'inbound': 'peer', 'network': network, 'source_ip_cidr': [allowed[-1]],
                'ip_cidr': [addresses[-1], f'{origin}/{bits}'], 'port': target,
                'action': 'route', 'outbound': 'fixture',
                'override_address': origin, 'override_port': target,
                'udp_connect': network == 'udp',
            })
    return {
        'log': {'disabled': True},
        'endpoints': [{
            'type': 'wireguard', 'tag': 'peer', 'system': False, 'listen_port': port,
            'address': addresses, 'private_key': private,
            'peers': [{'public_key': public, 'allowed_ips': allowed}],
        }],
        'outbounds': [{'type': 'direct', 'tag': 'fixture'}],
        'route': {'rules': rules + [{'action': 'reject'}]},
    }


def client_config(authority, private, public):
    addresses = ','.join(f'{client}/{bits}' for _, client, _, bits in HOSTS)
    allowed = ','.join(f'{peer}/{bits}' for peer, _, _, bits in HOSTS)
    return (f'[Interface]\nPrivateKey={private}\nAddress={addresses}\nDNS={HOSTS[0][0]}\n'
            f'[Peer]\nPublicKey={public}\nEndpoint={authority}\nAllowedIPs={allowed}\n')


def read_exact(stream, size):
    data = bytearray()
    while len(data) < size:
        part = stream.recv(size - len(data))
        require(part, 'Truncated local proxy response')
        data.extend(part)
    return bytes(data)


def socks_address(host, port):
    ip = ipaddress.ip_address(host)
    return (b'\x01' if ip.version == 4 else b'\x04') + ip.packed + struct.pack('!H', port)


def socks_request(stream, command, address):
    stream.sendall(b'\x05\x01\x00')
    require(read_exact(stream, 2) == b'\x05\x00', 'SOCKS5 authentication failed')
    stream.sendall(b'\x05' + bytes([command]) + b'\x00' + address)
    header = read_exact(stream, 4)
    require(header[:3] == b'\x05\x00\x00' and header[3] in (1, 4), 'SOCKS5 request failed')
    host = ipaddress.ip_address(read_exact(stream, 4 if header[3] == 1 else 16))
    port, = struct.unpack('!H', read_exact(stream, 2))
    if command == 3:
        require(str(host) == LOCAL and port >= 1024, 'SOCKS5 UDP relay is not local')
    return str(host), port


def http_probe(stream, peer, origin):
    port = origin.getsockname()[1]
    socks_request(stream, 1, socks_address(peer, port))
    host = f'[{peer}]' if ':' in peer else peer
    request = (f'GET /{secrets.token_hex(16)} HTTP/1.1\r\nHost: {host}:{port}\r\n'
               'Connection: close\r\n\r\n').encode('ascii')
    stream.sendall(request)
    conn, source = origin.accept()
    with conn:
        conn.settimeout(TIMEOUT)
        require(source[0] == origin.getsockname()[0] and read_exact(conn, len(request)) == request,
                'WireGuard HTTP origin mismatch')
        reply = (b'HTTP/1.1 200 OK\r\nContent-Length: 32\r\nConnection: close\r\n\r\n'
                 + secrets.token_hex(16).encode('ascii'))
        conn.sendall(reply)
        require(read_exact(stream, len(reply)) == reply, 'WireGuard HTTP nonce mismatch')


def udp_probe(stream, peer, origin, *, interrupt=None):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
        sender.settimeout(TIMEOUT)
        sender.bind((LOCAL, 0))
        relay = socks_request(stream, 3, socks_address(*sender.getsockname()))
        sender.connect(relay)
        header = b'\x00\x00\x00' + socks_address(peer, origin.getsockname()[1])

        def exchange():
            request = secrets.token_hex(16).encode('ascii')
            require(sender.send(header + request) == len(header) + len(request), 'Short SOCKS5 send')
            data, source = origin.recvfrom(1024)
            require(source[0] == origin.getsockname()[0] and data == request, 'WireGuard UDP origin mismatch')
            reply = secrets.token_hex(16).encode('ascii')
            require(origin.sendto(reply, source) == len(reply), 'Short UDP reply')
            require(sender.recv(1024) == header + reply, 'SOCKS5 UDP source or nonce mismatch')

        exchange()
        if interrupt:
            with interrupt(sender, origin, header):
                exchange()


class Fixture:
    def __init__(self, front, back, server, origins, keys):
        self.front, self.back, self.server, self.origins = front, back, server, origins
        self.server_port = back.getpeername()[1]
        self.authority = '%s:%d' % front.getsockname()
        self.keys = keys
        self.config = client_config(self.authority, *keys)
        payload = base64.urlsafe_b64encode(self.config.encode('ascii')).rstrip(b'=')
        self.uri = f'wireguard://{self.authority}/' + payload.decode('ascii')
        self.stop = threading.Event()
        self.paused = threading.Event()
        self.dropped = threading.Event()
        self.udp_recovery = []
        self.failed = False
        self.sent = self.received = 0
        self.data_sent = self.data_received = 0
        self.initiation = self.response = False

    def relay(self):
        # The front port is bound to the VM's own private IP or loopback. Pin the first
        # local source port. The other socket connects only to our peer on lo.
        client = None
        local_ip = self.front.getsockname()[0]
        try:
            while not self.stop.is_set():
                for sock in select.select([self.front, self.back], [], [], 0.1)[0]:
                    packet, source = sock.recvfrom(65535)
                    if sock is self.front:
                        if source[0] != local_ip or source[1] < 1024:
                            continue
                        if client is None:
                            client = source
                            self.front.connect(client)
                        require(source == client, 'WireGuard client port changed')
                        if self.paused.is_set():
                            if len(packet) >= LOSS_BYTES:
                                self.dropped.set()
                            continue
                        self.sent += 1
                        self.initiation |= len(packet) == 148 and packet[:4] == struct.pack('<I', 1)
                        self.data_sent += len(packet) > 32 and packet[:4] == struct.pack('<I', 4)
                        require(self.back.send(packet) == len(packet), 'Short peer send')
                    elif client is not None:
                        self.received += 1
                        self.response |= len(packet) == 92 and packet[:4] == struct.pack('<I', 2)
                        self.data_received += len(packet) > 32 and packet[:4] == struct.pack('<I', 4)
                        require(self.front.send(packet) == len(packet), 'Short peer reply')
        except (OSError, RuntimeError):
            self.failed = True

    @contextmanager
    def interrupt_udp(self, sender, origin, header):
        # Drop only client traffic at the local relay. Keep the same SOCKS5
        # association and require fresh outer packets after forwarding resumes.
        self.dropped.clear()
        self.paused.set()
        try:
            packet = header + secrets.token_bytes(LOSS_BYTES)
            require(sender.send(packet) == len(packet), 'Short SOCKS5 loss probe')
            require(self.dropped.wait(TIMEOUT), 'WireGuard loss probe was not dropped')
            require(not select.select([origin, sender], [], [], 0.5)[0], 'Unexpected UDP traffic during loss')
        finally:
            self.paused.clear()
        sent, received = self.sent, self.received
        yield
        require(self.sent > sent and self.received > received, 'Missing outer WireGuard packets after recovery')
        self.udp_recovery.append('udp' + str(ipaddress.ip_address(origin.getsockname()[0]).version))

    def probe(self, proxy_port, *, recover_udp=False):
        passed = []
        for (peer, _, _, _), pair in zip(HOSTS, self.origins, strict=True):
            for name, test, origin in zip(('http', 'udp'), (http_probe, udp_probe), pair, strict=True):
                case = name + str(ipaddress.ip_address(peer).version)
                sent, received = self.sent, self.received
                with socket.create_connection((LOCAL, proxy_port), timeout=TIMEOUT) as stream:
                    if name == 'udp' and recover_udp:
                        test(stream, peer, origin, interrupt=self.interrupt_udp)
                    else:
                        test(stream, peer, origin)
                require(not self.failed and self.server.poll() is None, 'WireGuard peer or relay stopped')
                require(self.sent > sent and self.received > received,
                        f'Missing outer WireGuard packets for {case}')
                passed.append(case)
        return passed


@contextmanager
def fixture(core, directory, local_ip, *, loopback=False):
    require(local_ip == LOCAL if loopback else private_ipv4(local_ip), 'Unexpected fixture IPv4 address')
    with ExitStack() as stack:
        def bind(host, kind):
            family = socket.AF_INET6 if ':' in host else socket.AF_INET
            sock = stack.enter_context(socket.socket(family, kind))
            sock.settimeout(TIMEOUT)
            sock.bind((host, 0))
            if kind == socket.SOCK_STREAM:
                sock.listen(1)
            return sock

        front = bind(local_ip, socket.SOCK_DGRAM)
        back = bind(LOCAL, socket.SOCK_DGRAM)
        origins = [(bind(host, socket.SOCK_STREAM), bind(host, socket.SOCK_DGRAM))
                   for _, _, host, _ in HOSTS]
        ports = [[sock.getsockname()[1] for sock in pair] for pair in origins]
        client_private, client_public = keypair(core)
        server_private, server_public = keypair(core)
        require(len({client_private, client_public, server_private, server_public}) == 4,
                'Expected two distinct WireGuard key pairs')
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as available:
            available.bind((LOCAL, 0))
            port = available.getsockname()[1]
        back.connect((LOCAL, port))
        config = peer_config(port, server_private, client_public, ports)
        server = subprocess.Popen([core, 'run', '-c', 'stdin'], cwd=directory, stdin=subprocess.PIPE,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            with server.stdin:
                server.stdin.write(json.dumps(config).encode('ascii'))
            lab = Fixture(front, back, server, origins, (client_private, server_public))
            worker = threading.Thread(target=lab.relay, daemon=True)
            worker.start()
            try:
                yield lab
            finally:
                lab.stop.set()
                worker.join(timeout=3)
                require(not worker.is_alive(), 'WireGuard relay did not stop')
        finally:
            if server.poll() is None:
                server.kill()
            server.wait(timeout=10)
