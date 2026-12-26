#!/usr/bin/env python3
"""Real Hysteria2 and Reality/Vision servers for an isolated Android emulator."""
import argparse
from contextlib import contextmanager
import http.client
import http.server
import json
import os
from pathlib import Path
import re
import secrets
import signal
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit
import uuid

ROOT = Path(__file__).resolve().parents[1]
LOCAL = '127.0.0.1'
EMULATOR = '10.0.2.2'
HY2, VISION, HANDSHAKE, HTTP_PROXY = 19443, 19444, 19445, 19446
IPV4, IPV6, HTTP_PORT = '198.51.100.10', '2001:db8::10', 18080


def check_isolation():
    # USER_NS_INIT_INO and NET_NS_INIT_INO from Linux uapi/linux/nsfs.h.
    if (sys.platform != 'linux' or os.stat('/proc/self/ns/user').st_ino == 0xEFFFFFFD
            or os.stat('/proc/self/ns/net').st_ino == 0xEFFFFFF9
            or [name for _, name in socket.if_nameindex()] != ['lo']):
        raise SystemExit('Refusing to run outside a private user and network namespace with only lo')


def openssl(*args):
    subprocess.run(['openssl', *args], check=True, timeout=15,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def certificates(folder):
    # The negative control uses a valid independent root, never a broken PEM.
    new_key = ['-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes']
    for name in ('ca', 'control'):
        openssl('req', '-x509', *new_key, '-days', '1', '-subj', f'/CN=Velum lab {name}',
                '-addext', 'basicConstraints=critical,CA:TRUE,pathlen:0',
                '-addext', 'keyUsage=critical,keyCertSign,cRLSign',
                '-keyout', folder / f'{name}.key', '-out', folder / f'{name}.pem')
    cert, key = folder / 'cert.pem', folder / 'key.pem'
    csr, extensions = folder / 'server.csr', folder / 'server.ext'
    extensions.write_text('basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\n'
                          'subjectAltName=DNS:localhost,IP:127.0.0.1,IP:10.0.2.2\n')
    openssl('req', '-new', *new_key, '-subj', '/CN=localhost', '-keyout', key, '-out', csr)
    openssl('x509', '-req', '-in', csr, '-days', '1', '-CA', folder / 'ca.pem',
            '-CAkey', folder / 'ca.key', '-set_serial', '1', '-extfile', extensions, '-out', cert)
    return cert, key


def credentials(core, folder, nonce):
    cert, key = certificates(folder)
    output = subprocess.check_output([core, 'generate', 'reality-keypair'], text=True,
                                     stderr=subprocess.DEVNULL, timeout=10)
    keys = dict(line.split(': ', 1) for line in output.splitlines() if ': ' in line)
    password, user, sid = secrets.token_hex(20), str(uuid.uuid4()), secrets.token_hex(4)
    profiles = {
        'hy2': f'hy2://{password}@{EMULATOR}:{HY2}?sni=localhost',
        'vision': (f'vless://{user}@{EMULATOR}:{VISION}?security=reality&type=tcp&sni=localhost'
                   f'&pbk={keys["PublicKey"]}&sid={sid}&flow=xtls-rprx-vision&fp=chrome'),
        'nonce': nonce, 'hy2_nonce': 'hy2-' + secrets.token_hex(16),
        'ca': str(folder / 'ca.pem'), 'ca_pem': (folder / 'ca.pem').read_text(),
        'control_pem': (folder / 'control.pem').read_text(),
    }
    tls = {'enabled': True, 'certificate_path': str(cert), 'key_path': str(key)}
    inbounds = [
        {'type': 'hysteria2', 'tag': 'hy2', 'listen': LOCAL, 'listen_port': HY2,
         'users': [{'password': password}], 'tls': tls},
        {'type': 'http', 'tag': 'handshake', 'listen': LOCAL, 'listen_port': HANDSHAKE, 'tls': tls},
        {'type': 'vless', 'tag': 'vision', 'listen': LOCAL, 'listen_port': VISION,
         'users': [{'uuid': user, 'flow': 'xtls-rprx-vision'}],
         'tls': {'enabled': True, 'server_name': 'localhost',
                 'reality': {'enabled': True, 'private_key': keys['PrivateKey'], 'short_id': [sid],
                             'handshake': {'server': LOCAL, 'server_port': HANDSHAKE}}}},
    ]
    return profiles, inbounds


class Origin(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = self.server.nonce
        self.send_response(200)
        self.send_header('Content-Type', 'text/plain')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(body)
        print('HTTP fixture answered', self.server.transport, flush=True)

    def log_message(self, *_):
        pass


def vision_dns_reply(data):
    # Only random labels from the Vision probes. No recursion or forwarding.
    match = re.match(rb'\x10[0-9a-f]{16}\x06vision\x04test\x00', data[12:], re.I)
    if not match or len(data) < 12 + match.end() + 4:
        return None
    ident, flags, questions, answers, authority, _ = struct.unpack_from('!6H', data)
    end = 12 + match.end()
    kind, qclass = struct.unpack_from('!HH', data, end)
    if flags & 0xf800 or (questions, answers, authority, qclass) != (1, 0, 0, 1) or kind not in (1, 28):
        return None
    address = socket.inet_aton(IPV4) if kind == 1 else socket.inet_pton(socket.AF_INET6, IPV6)
    header = struct.pack('!6H', ident, 0x8480 | (flags & 0x0100), 1, 1, 0, 0)
    answer = struct.pack('!HHHIH', 0xc00c, kind, 1, 0, len(address)) + address
    return header + data[12:end + 4] + answer


class VisionDNS(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        reply = vision_dns_reply(data)
        if reply is not None:
            sock.sendto(reply, self.client_address)
            print('DNS fixture answered vision', flush=True)


@contextmanager
def serve(server):
    with server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield server.server_address[1]
        finally:
            server.shutdown()
            worker.join()


def origin(transport, nonce):
    server = http.server.ThreadingHTTPServer((LOCAL, 0), Origin)
    server.nonce = nonce.encode('ascii')
    server.transport = transport
    return serve(server)


def server_config(inbounds, vision_port, hy2_port, dns_port=None):
    # Distinct responses prevent a surviving Vision tunnel from proving HY2.
    rules = [
        {'inbound': [transport], 'network': 'tcp', 'port': HTTP_PORT,
         'ip_cidr': [IPV4 + '/32', IPV6 + '/128'], 'action': 'route', 'outbound': 'origin',
         'override_address': LOCAL, 'override_port': port}
        for transport, port in [('vision', vision_port), ('hy2', hy2_port)]
    ]
    if dns_port is not None:
        rules.append({'inbound': ['vision'], 'network': 'udp', 'ip_cidr': ['192.0.2.53/32'],
                      'port': 53, 'action': 'route', 'outbound': 'origin',
                      'override_address': LOCAL, 'override_port': dns_port})
    return {'inbounds': inbounds, 'outbounds': [{'type': 'direct', 'tag': 'origin'}],
            'route': {'rules': rules + [{'action': 'reject'}]}}


def client_config(uri, cert):
    # The command-line client is on the host side of the emulator's 10.0.2.2 alias.
    profile = urlsplit(uri)
    query = parse_qs(profile.query)
    tls = {'enabled': True, 'server_name': query['sni'][0]}
    outbound = {'tag': 'tested', 'server': LOCAL, 'server_port': profile.port, 'tls': tls}
    if profile.scheme == 'hy2':
        tls['certificate_path'] = cert
        outbound.update(type='hysteria2', password=profile.username)
    else:
        tls['utls'] = {'enabled': True, 'fingerprint': query['fp'][0]}
        tls['reality'] = {'enabled': True, 'public_key': query['pbk'][0], 'short_id': query['sid'][0]}
        outbound.update(type='vless', uuid=profile.username, flow=query['flow'][0])
    return {'inbounds': [{'type': 'http', 'listen': LOCAL, 'listen_port': HTTP_PROXY}],
            'outbounds': [outbound], 'route': {'final': 'tested'}}


@contextmanager
def engine(core, folder, name, config, ready_port):
    check_isolation()
    for inbound in config['inbounds']:
        kind = socket.SOCK_DGRAM if inbound['type'] == 'hysteria2' else socket.SOCK_STREAM
        with socket.socket(socket.AF_INET, kind) as probe:
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            probe.bind((LOCAL, inbound['listen_port']))
    path = folder / f'{name}.json'
    path.write_text(json.dumps(config), encoding='utf-8')
    # Never include core diagnostics or generated credentials in CI output.
    with subprocess.Popen([core, 'run', '-c', path], cwd=folder, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL) as child:
        try:
            deadline = time.monotonic() + 10
            while child.poll() is None:
                try:
                    with socket.create_connection((LOCAL, ready_port), timeout=0.3):
                        break
                except OSError:
                    if time.monotonic() >= deadline:
                        raise RuntimeError(f'{name} did not become ready')
                    time.sleep(0.1)
            if child.poll() is not None:
                raise RuntimeError(f'{name} exited during startup')
            yield child
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()


def self_test(core, folder, profiles):
    for transport in ('hy2', 'vision'):
        config = client_config(profiles[transport], profiles['ca'])
        expected = profiles['hy2_nonce' if transport == 'hy2' else 'nonce'].encode()
        with engine(core, folder, transport, config, HTTP_PROXY):
            for address in (IPV4, f'[{IPV6}]'):
                client = http.client.HTTPConnection(LOCAL, HTTP_PROXY, timeout=10)
                try:
                    client.set_tunnel(address, HTTP_PORT)
                    client.request('GET', '/')
                    response = client.getresponse()
                    if response.status != 200 or response.read(256) != expected:
                        raise RuntimeError(f'Unexpected HTTP result for {transport}')
                    print(f'PASS {transport} {address}', flush=True)
                finally:
                    client.close()


@contextmanager
def publish(folder, path, profiles):
    # Exclusive publication on the same filesystem. Leave any existing path alone.
    source = folder / 'profiles.json'
    source.write_text(json.dumps(profiles), encoding='utf-8')
    os.link(source, path)
    try:
        yield
    finally:
        if path.exists() and os.path.samestat(source.stat(), path.lstat()):
            path.unlink()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--core', type=Path, default=os.environ.get('VELUM_TEST_CORE', ROOT / 'bin/sing-box'))
    parser.add_argument('--profiles', type=Path)
    parser.add_argument('--nonce', default=secrets.token_hex(16))
    parser.add_argument('--self-test', action='store_true')
    args = parser.parse_args()
    check_isolation()
    if not re.fullmatch(r'[A-Za-z0-9._-]{1,128}', args.nonce):
        parser.error('Invalid nonce')
    if not args.self_test and not args.profiles:
        parser.error('--profiles is required in server mode')
    parent = args.profiles.parent.resolve(strict=True) if args.profiles else Path('/tmp')
    if any((folder / '.git').exists() or folder == ROOT for folder in (parent, *parent.parents)):
        parser.error('Choose a profile file outside the repository')
    core = args.core.resolve(strict=True)
    if subprocess.check_output([core, 'version', '--name'], text=True, timeout=10).strip() != '1.12.12':
        parser.error('Pinned sing-box 1.12.12 required')
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='velum-transports-', dir=parent) as tmp:
        folder = Path(tmp)
        output = parent / args.profiles.name if args.profiles else folder / 'self-test.json'
        profiles, inbounds = credentials(core, folder, args.nonce)
        with origin('vision', args.nonce) as vision_port, origin('hy2', profiles['hy2_nonce']) as hy2_port, \
                serve(socketserver.UDPServer((LOCAL, 0), VisionDNS)) as dns_port:
            config = server_config(inbounds, vision_port, hy2_port, dns_port)
            with engine(core, folder, 'server', config, VISION) as server, publish(folder, output, profiles):
                print('READY Hysteria2 and VLESS Reality/Vision', flush=True)
                if args.self_test:
                    self_test(core, folder, json.loads(output.read_text()))
                else:
                    while server.poll() is None:
                        check_isolation()
                        time.sleep(0.5)
                    raise RuntimeError('Test server stopped unexpectedly')


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        main()
    except KeyboardInterrupt:
        pass
