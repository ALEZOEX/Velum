#!/usr/bin/env python3
"""One-use WireGuard peer for the isolated VelumLab Android emulator."""
import argparse
import base64
import contextlib
import ctypes
import fcntl
import ipaddress
import json
import os
from pathlib import Path
import re
import resource
import runpy
import secrets
import selectors
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time


HERE = Path(__file__).resolve().parent
LAB = runpy.run_path(str(HERE / 'test-android-vpn.py'))
keypair = runpy.run_path(str(HERE / 'tests/wireguard_runtime.py'))['keypair']
ACTIVE_PING_HOST = '192.0.2.37'
PORT = 51820
MARKER = b'velum-android-wireguard'
HTTP_HISTORY = 64
PROFILE = 'Velum-Test.conf'
QNAME = b'\x06wg-lab\x04test\x00'
# Inner peer, allowed client, real local receiver, host prefix.
HOSTS = (('10.77.0.1', '10.77.0.2', '127.0.0.1', 32),
         ('fd20::1', 'fd20::2', '::1', 128))
RECORDS = {kind: ipaddress.ip_address(row[0]).packed for kind, row in zip((1, 28), HOSTS)}
SERVICES = (('http', 'tcp', 19808), ('udp', 'udp', 19809), ('dns', 'udp', 53))
REJECTIONS = frozenset(
    f'{service}{version}/{reason}/{data}' for service, _, _ in SERVICES for version in ('4', '6')
    for reason in ('source-mismatch', 'peer-exited', 'no-socket', 'wrong-state', 'socket-gone', 'no-peer-fd',
                   'unmarked-syn')
    for data in ('payload', 'closed', 'pending', 'socket-error', 'empty-datagram'))
NS_GET_USERNS = 0xb701
PR_SET_PDEATHSIG = 1


class Failure(Exception):
    """Only fixed, non-secret diagnostic messages may leave the fixture."""


def require(condition, message):
    if not condition:
        raise Failure(message)


def isolation(*, active_ping=False):
    # Refuse the initial namespaces and an ordinary host root even before
    # invoking ip. Each namespace must belong to this mapped test user.
    require(sys.platform == 'linux' and sys.flags.isolated and os.geteuid() == 0
            and os.stat('/proc/self/ns/user').st_ino != 0xEFFFFFFD,
            'Use python3 -IB inside the disposable Linux user namespace')
    mapping = Path('/proc/self/uid_map').read_text().split()
    require(len(mapping) == 3 and mapping[0] == '0' and int(mapping[1]) > 0 and mapping[2] == '1',
            'Expected one non-root user mapped to root')
    user = os.stat('/proc/self/ns/user')
    for kind in ('pid', 'mnt', 'net'):
        path = '/proc/self/ns/' + kind
        with open(path, 'rb', buffering=0) as ns:
            owner = fcntl.ioctl(ns, NS_GET_USERNS)
            try:
                require(os.path.samestat(os.fstat(owner), user)
                        and os.path.samefile(path, '/proc/1/ns/' + kind),
                        'Expected private PID, mount, network namespaces and a private /proc')
            finally:
                os.close(owner)
    LAB['isolation']()
    check_loopback(active_ping=active_ping)


def check_loopback(*, active_ping):
    rows = json.loads(subprocess.check_output(
        ['ip', '-j', 'addr', 'show', 'dev', 'lo'], timeout=5, stderr=subprocess.DEVNULL))
    addresses = {(a['local'], a['prefixlen']) for a in rows[0]['addr_info']}
    expected = {('127.0.0.1', 8), ('::1', 128), ('2001:db8:aaaa::1', 128)}
    if active_ping:
        expected.add((ACTIVE_PING_HOST, 32))
    require(addresses == expected, 'Unexpected loopback addresses for VelumLab')


def atomic_write(path, data):
    fd, temp = tempfile.mkstemp(dir=path.parent, prefix='.pending-')
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data)
        os.replace(temp, path)
    finally:
        Path(temp).unlink(missing_ok=True)


@contextlib.contextmanager
def accept_peer_marks():
    # This sysctl belongs to the disposable netns, not the runner. The
    # unmodified emulator and its NAT cannot supply a host socket mark.
    isolation()
    knob = Path('/proc/sys/net/ipv4/tcp_fwmark_accept')
    old = knob.read_text().strip()
    require(old in ('0', '1'), 'Unexpected TCP mark policy')
    try:
        if old != '1':
            knob.write_text('1')
        require(knob.read_text().strip() == '1', 'No SYN mark inheritance in private namespace')
        yield
    finally:
        if old != '1':
            knob.write_text(old)
            require(knob.read_text().strip() == old, 'Private SYN mark policy not restored')


def profiles(core, ports):
    private, public = keypair(core)
    client, client_public = keypair(core)
    psk = base64.b64encode(secrets.token_bytes(32)).decode('ascii')
    require(len({private, public, client, client_public, psk}) == 5, 'Expected distinct one-use keys')
    rules, addresses, allowed = [], [], []
    for peer, guest, origin, bits in HOSTS:
        addresses.append(f'{peer}/{bits}')
        allowed.append(f'{guest}/{bits}')
        for name, network, port in SERVICES:
            # sing-box pre-matches the tunnel IP, then maps the endpoint's
            # own address to the corresponding loopback for final routing.
            rules.append({
                'inbound': 'wg', 'source_ip_cidr': [allowed[-1]],
                'ip_cidr': [addresses[-1], f'{origin}/{bits}'],
                'network': network, 'port': port, 'action': 'route', 'outbound': 'fixture',
                'override_address': origin, 'override_port': ports[origin, name],
                'udp_connect': network == 'udp',
            })
    config = {
        'log': {'disabled': True},
        'endpoints': [{
            'type': 'wireguard', 'tag': 'wg', 'system': False, 'listen_port': PORT,
            'address': addresses, 'private_key': private,
            'peers': [{'public_key': client_public, 'pre_shared_key': psk, 'allowed_ips': allowed}],
        }],
        'outbounds': [{'type': 'direct', 'tag': 'fixture',
                       'routing_mark': secrets.randbelow(0x7fffffff) + 1}],
        'route': {'rules': rules + [{'action': 'reject'}]},
    }
    profile = (f'[Interface]\nPrivateKey={client}\nAddress={",".join(allowed)}\nDNS={HOSTS[0][0]}\n'
               f'[Peer]\nPublicKey={public}\nPresharedKey={psk}\nEndpoint=10.0.2.2:{PORT}\n'
               f'AllowedIPs={",".join(addresses)}\n')
    return config, profile.encode('ascii')


def dns_answer(data):
    end = 12 + len(QNAME)
    if len(data) < end + 4 or data[12:end].lower() != QNAME:
        return None
    ident, flags, questions, answers, authority, extra = struct.unpack_from('!6H', data)
    kind, qclass = struct.unpack_from('!HH', data, end)
    if flags & 0xf800 or (questions, answers, authority, qclass) != (1, 0, 0, 1) or kind not in RECORDS:
        return None
    remainder = data[end + 4:]
    if extra or remainder:
        if (extra != 1 or len(remainder) < 11 or remainder[:3] != b'\0\0\x29'
                or int.from_bytes(remainder[9:11], 'big') != len(remainder) - 11):
            return None
    address = RECORDS[kind]
    header = struct.pack('!6H', ident, 0x8480 | (flags & 0x0100), 1, 1, 0, 0)
    answer = struct.pack('!HHHIH', 0xc00c, kind, 1, 0, len(address)) + address
    return ('dnsA' if kind == 1 else 'dnsAAAA'), header + data[12:end + 4] + answer


def proc_endpoint(host, port):
    # /proc/net prints native-endian 32-bit words even for IPv6.
    raw = ipaddress.ip_address(host).packed
    words = struct.unpack('=' + 'I' * (len(raw) // 4), raw)
    return ''.join(f'{word:08X}' for word in words) + f':{port:04X}'


def socket_check(child, table, local, remote, state):
    # /proc/<pid>/net is namespace-wide. Require an actual fd of this
    # child as well, so direct probes of loopback cannot count as VPN data.
    if child.poll() is not None:
        return 'peer-exited'
    proc = Path('/proc') / str(child.pid)

    def endpoints():
        rows = (proc / 'net' / table).read_text().splitlines()[1:]
        return {(f[3], 'socket:[' + f[9] + ']') for f in map(str.split, rows)
                if len(f) >= 10 and f[1:3] == [local, remote]}

    rows = endpoints()
    candidates = {fd for status, fd in rows if status == state and fd != 'socket:[0]'}
    if not candidates:
        return 'wrong-state' if rows else 'no-socket'
    for fd in (proc / 'fd').iterdir():
        try:
            if os.readlink(fd) in candidates:
                return 'peer' if child.poll() is None else 'peer-exited'
        except FileNotFoundError:
            continue
    # A connection may disappear while scanning /proc. The second sample
    # only refines the rejection reason and can never grant ownership.
    if child.poll() is not None:
        return 'peer-exited'
    return 'no-peer-fd' if any(s == state and fd in candidates for s, fd in endpoints()) else 'socket-gone'


def own_socket(child, table, local, remote, state):
    return socket_check(child, table, local, remote, state) == 'peer'


def pending_data(stream):
    # Do not log, parse or answer bytes from an unverified connection.
    try:
        stream.setblocking(False)
        return 'payload' if stream.recv(1, socket.MSG_PEEK) else 'closed'
    except BlockingIOError:
        return 'pending'
    except OSError:
        return 'socket-error'


def listening(child):
    for table, wildcard in (('udp', '0.0.0.0'), ('udp6', '::')):
        if own_socket(child, table, proc_endpoint(wildcard, PORT), proc_endpoint(wildcard, 0), '07'):
            return True
    return False


def receiver(child, sock, name, counts, folder, peer_mark):
    host, port = sock.getsockname()[:2]
    version = '6' if ':' in host else '4'
    network = 'tcp' if name == 'http' else 'udp'

    def count(key):
        counts[key] += 1
        atomic_write(folder / 'counters.json', json.dumps(counts).encode('ascii'))

    with contextlib.ExitStack() as stack:
        if network == 'tcp':
            stream, source = sock.accept()
            stack.enter_context(stream)
            stream.settimeout(2)
        else:
            data, source = sock.recvfrom(4097)
        reason = 'source-mismatch' if source[0] != host else socket_check(
            child, network + ('6' if version == '6' else ''),
            proc_endpoint(*source[:2]), proc_endpoint(host, port), '01')
        if network == 'tcp' and (not peer_mark or stream.getsockopt(socket.SOL_SOCKET, socket.SO_MARK) != peer_mark):
            reason = 'unmarked-syn'
        if reason != 'peer':
            status = pending_data(stream) if network == 'tcp' else ('payload' if data else 'empty-datagram')
            # A delayed SYN may have no live fd by accept(). Require the
            # peer's SYN mark, expected source and EOF without a single byte.
            # Payload *always* needs the live descriptor check above.
            if (status == 'closed' and reason in ('no-socket', 'wrong-state', 'socket-gone')
                    and child.poll() is None):
                count('empty' + version)
                return
            key = f'{name}{version}/{reason}/{status}'
            rejected = counts.setdefault('rejectedByReason', {})
            rejected[key] = rejected.get(key, 0) + 1
            count('rejected')
            return
        if network == 'tcp':
            request = b''
            while b'\r\n\r\n' not in request:
                chunk = stream.recv(4096 - len(request))
                if not chunk:
                    if not request:
                        count('empty' + version)
                    return
                request += chunk
            match = re.fullmatch(rb'GET /([46])-([0-9a-f]{32}) HTTP/1\.1', request.split(b'\r\n', 1)[0])
            if not match or match[1] != version.encode('ascii'):
                return
            # Publish the receipt before replying. An offline request can
            # arrive late, even during the next probe of the same family.
            ids = counts.setdefault('http' + version + 'Ids', [])
            ids.append(match[2].decode('ascii'))
            del ids[:-HTTP_HISTORY]
            count('http' + version)
            stream.sendall(b'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n'
                           b'Cache-Control: no-store\r\nConnection: close\r\n'
                           b'X-Velum-Probe: ' + match[1] + b'-' + match[2] + b'\r\n'
                           + f'Content-Length: {len(MARKER)}\r\n\r\n'.encode('ascii') + MARKER)
        elif 0 < len(data) <= 4096:
            reply = dns_answer(data) if name == 'dns' else ('udp' + version, data)
            if reply:
                count(reply[0])
                sock.sendto(reply[1], source)


def start_core(core, folder):
    # The fixture has no threads. A parent check closes the race between
    # fork and installing the death signal, including a SIGKILL of the CLI.
    parent = os.getpid()
    prctl = ctypes.CDLL(None).prctl

    def die_with_parent():
        if prctl(PR_SET_PDEATHSIG, signal.SIGKILL, 0, 0, 0) != 0 or os.getppid() != parent:
            os._exit(127)

    return subprocess.Popen([core, 'run', '-c', 'stdin'], cwd=folder, stdin=subprocess.PIPE,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            preexec_fn=die_with_parent)


def stop_core(child):
    if child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=3)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait(timeout=3)


def serve(core, folder):
    isolation()
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    folder.mkdir(mode=0o700)
    stopping = False

    def stop(*_):
        nonlocal stopping
        stopping = True

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, stop)
    with contextlib.ExitStack() as stack:
        selector = stack.enter_context(selectors.DefaultSelector())
        ports = {}
        for _, _, host, _ in HOSTS:
            family = socket.AF_INET6 if ':' in host else socket.AF_INET
            for name, network, _ in SERVICES:
                kind = socket.SOCK_STREAM if network == 'tcp' else socket.SOCK_DGRAM
                sock = stack.enter_context(socket.socket(family, kind))
                sock.bind((host, 0))
                if network == 'tcp':
                    sock.listen(8)
                ports[host, name] = sock.getsockname()[1]
                selector.register(sock, selectors.EVENT_READ, name)
        config, profile = profiles(core, ports)
        stack.enter_context(accept_peer_marks())
        peer_mark = config['outbounds'][0]['routing_mark']
        child = start_core(core, folder)
        stack.callback(stop_core, child)
        with child.stdin:
            child.stdin.write(json.dumps(config).encode('ascii'))
        deadline = time.monotonic() + 10
        while not stopping and not listening(child):
            require(child.poll() is None and time.monotonic() < deadline, 'Peer did not start')
            time.sleep(0.05)
        if stopping:
            return
        counts = dict(http4=0, http6=0, udp4=0, udp6=0, dnsA=0, dnsAAAA=0,
                      empty4=0, empty6=0, rejected=0, peerPid=child.pid)
        atomic_write(folder / 'counters.json', json.dumps(counts).encode('ascii'))
        stack.callback((folder / PROFILE).unlink, missing_ok=True)
        atomic_write(folder / PROFILE, profile)
        print('READY WireGuard peer', flush=True)
        while not stopping:
            require(child.poll() is None, 'Peer stopped unexpectedly')
            for key, _ in selector.select(0.2):
                try:
                    receiver(child, key.fileobj, key.data, counts, folder, peer_mark)
                except (ConnectionError, TimeoutError):
                    continue


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--core', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    try:
        serve(args.core.resolve(strict=True), args.out)
    except Failure as error:
        raise SystemExit(str(error)) from None
    except Exception as error:
        raise SystemExit(f'WireGuard fixture stopped ({type(error).__name__})') from None


if __name__ == '__main__':
    main()
