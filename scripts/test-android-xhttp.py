#!/usr/bin/env python3
"""A loopback-only VLESS XHTTP/Reality fixture for the isolated Android lab."""
import argparse
from contextlib import contextmanager, nullcontext, suppress
import http.client
import http.server
import importlib.util
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import signal
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, quote, urlsplit
import uuid

ROOT = Path(__file__).resolve().parents[1]
# Use the same namespace guard, exclusive publication and HTTP origin as Vision.
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('velum_transports', ROOT / 'scripts/test-android-transports.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
LOCAL = lab.LOCAL
XHTTP, HANDSHAKE, HTTP_PROXY = 19447, 19448, 19449
PATH = '/xhttp-test'


class Origin(lab.Origin):
    def do_GET(self):
        trace = getattr(self.server, 'trace', None)
        if trace is not None:
            # Only the normal dual-stack controls should reach the proxy.
            trace.write(b'H' if self.headers.get('Host') == 'velum.test' else b'!')
        super().do_GET()

    def end_headers(self):
        # A previous response from the same fixture cannot prove a new uplink.
        match = re.fullmatch(r'/probe/([0-9a-f]{32})', getattr(self, 'path', ''))
        if match:
            self.send_header('X-Velum-Probe', match[1])
        super().end_headers()


def credentials(core, folder, nonce):
    cert, key = folder / 'cert.pem', folder / 'key.pem'
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
                    '-nodes', '-days', '1', '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost',
                    '-keyout', key, '-out', cert], check=True, timeout=15,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    output = subprocess.check_output([core, 'generate', 'reality-keypair'], text=True,
                                     stderr=subprocess.DEVNULL, timeout=10)
    keys = dict(line.split(': ', 1) for line in output.splitlines() if ': ' in line)
    user, sid = str(uuid.uuid4()), secrets.token_hex(4)
    uri = (f'vless://{user}@{lab.EMULATOR}:{XHTTP}?security=reality&type=xhttp&sni=localhost'
           f'&pbk={keys["PublicKey"]}&sid={sid}&fp=chrome&path={quote(PATH, safe="")}&mode=auto')
    handshake = {
        'inbounds': [{'type': 'http', 'listen': LOCAL, 'listen_port': HANDSHAKE,
                      'tls': {'enabled': True, 'certificate_path': str(cert), 'key_path': str(key)}}],
        'route': {'rules': [{'action': 'reject'}]},
    }
    reality = {'dest': f'{LOCAL}:{HANDSHAKE}', 'serverNames': ['localhost'],
               'privateKey': keys['PrivateKey'], 'shortIds': [sid]}
    return {'xhttp': uri, 'nonce': nonce}, handshake, reality


def server_config(uri, reality, origin_port, *, dns_port=None):
    user = urlsplit(uri).username
    allowed = {'type': 'field', 'network': 'tcp', 'port': str(lab.HTTP_PORT),
               'ip': [lab.IPV4 + '/32', lab.IPV6 + '/128'], 'outboundTag': 'origin'}
    # Unmatched traffic uses the first outbound. Never offer unrestricted relay.
    config = {
        'log': {'loglevel': 'none'},
        'inbounds': [{'listen': LOCAL, 'port': XHTTP, 'protocol': 'vless',
                      'settings': {'clients': [{'id': user}], 'decryption': 'none'},
                      'streamSettings': {'network': 'xhttp', 'security': 'reality',
                                         'realitySettings': reality,
                                         'xhttpSettings': {'path': PATH, 'mode': 'auto'}}}],
        'routing': {'domainStrategy': 'AsIs', 'rules': [allowed]},
        'outbounds': [{'protocol': 'blackhole', 'tag': 'deny'},
                      {'protocol': 'freedom', 'tag': 'origin',
                       'settings': {'redirect': f'{LOCAL}:{origin_port}',
                                    'finalRules': [{'action': 'allow', 'network': 'tcp',
                                                    'ip': [LOCAL + '/32'], 'port': str(origin_port)}]}}],
    }
    if dns_port is not None:
        # Route controls are opt-in. The RU address is synthetic metadata,
        # never a dial target. A misrouted request must receive a response
        # instead of silently vanishing into the fixture's default deny.
        allowed['ip'].append('2.16.21.17/32')
        config['routing']['rules'].extend([
            dict(type='field', network='tcp', port=str(lab.HTTP_PORT),
                 domain=['full:store.epicgames.com', 'full:fakeepicgames.com'], outboundTag='origin'),
            dict(type='field', network='udp', port='53', ip=['192.0.2.53/32'], outboundTag='dns'),
        ])
        config['outbounds'].append({
            'protocol': 'freedom', 'tag': 'dns',
            'settings': {'redirect': f'{LOCAL}:{dns_port}', 'finalRules': [
                dict(action='allow', network='udp', ip=[LOCAL + '/32'], port=str(dns_port)),
            ]},
        })
    return config


@contextmanager
def observe_routes(folder, output, origin):
    lab.check_isolation()
    peer = runpy.run_path(str(ROOT / 'scripts/test-android-route-peer.py'))
    peer['enable_geo']()

    class LocalDNS(socketserver.BaseRequestHandler):
        def handle(self):
            data, sock = self.request
            reply = peer['dns_reply'](data)
            if reply is not None:
                # Never store names, queries or response data. Unrelated
                # Android connectivity checks are not part of this test.
                key, response = reply
                trace.write({('A', 'other.test'): b'4', ('AAAA', 'other.test'): b'6'}.get(key, b'!'))
                sock.sendto(response, self.client_address)

    source = folder / 'routes'
    witness = output.with_name(output.name + '.routes')
    with source.open('xb', buffering=0) as trace:
        os.link(source, witness)
        origin.trace = trace
        try:
            with lab.serve(socketserver.UDPServer((LOCAL, 0), LocalDNS)) as port:
                yield port
        finally:
            origin.trace = None
            if witness.exists() and os.path.samestat(source.stat(), witness.lstat()):
                witness.unlink()


def client_config(uri):
    endpoint = urlsplit(uri)
    query = parse_qs(endpoint.query, strict_parsing=True)
    if (endpoint.scheme != 'vless' or endpoint.hostname != lab.EMULATOR or endpoint.port != XHTTP
            or query['type'] != ['xhttp'] or query['security'] != ['reality']):
        raise RuntimeError('Expected a local XHTTP/Reality profile')
    # Only the outer address changes, from the emulator alias to host loopback.
    peer = {'address': LOCAL, 'port': endpoint.port,
            'users': [{'id': endpoint.username, 'encryption': 'none'}]}
    stream = {'network': 'xhttp', 'security': 'reality',
              'realitySettings': {'serverName': query['sni'][0], 'fingerprint': query['fp'][0],
                                  'publicKey': query['pbk'][0], 'shortId': query['sid'][0]},
              'xhttpSettings': {'path': query['path'][0], 'mode': query['mode'][0]}}
    return {
        'log': {'loglevel': 'none'},
        'inbounds': [{'listen': LOCAL, 'port': HTTP_PROXY, 'protocol': 'http'}],
        'outbounds': [{'protocol': 'vless', 'settings': {'vnext': [peer]}, 'streamSettings': stream}],
    }


@contextmanager
def xray_engine(xray, folder, name, config):
    lab.check_isolation()
    inbound, = config['inbounds']
    if inbound['listen'] != LOCAL:
        raise RuntimeError('Only loopback listeners are permitted')
    port = inbound['port']
    with socket.socket() as probe:
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        probe.bind((LOCAL, port))
    path = folder / f'{name}.json'
    path.write_text(json.dumps(config), encoding='utf-8')
    with subprocess.Popen([xray, 'run', '-config', path], cwd=folder, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL) as child:
        try:
            deadline = time.monotonic() + 10
            while child.poll() is None and time.monotonic() < deadline:
                try:
                    with socket.create_connection((LOCAL, port), timeout=0.3):
                        break
                except OSError:
                    time.sleep(0.1)
            else:
                raise RuntimeError(f'{name} did not become ready')
            yield child
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()


def request(address, port):
    client = http.client.HTTPConnection(LOCAL, HTTP_PROXY, timeout=10)
    try:
        client.set_tunnel(address, port)
        challenge = secrets.token_hex(16)
        client.request('GET', '/probe/' + challenge)
        response = client.getresponse()
        if response.status == 200 and response.getheader('X-Velum-Probe') != challenge:
            raise RuntimeError('Missing fresh XHTTP response')
        return response.status, response.read(256)
    finally:
        client.close()


def self_test(xray, folder, profiles):
    with xray_engine(xray, folder, 'client', client_config(profiles['xhttp'])) as client:
        for address in (lab.IPV4, f'[{lab.IPV6}]'):
            if request(address, lab.HTTP_PORT) != (200, profiles['nonce'].encode('ascii')):
                raise RuntimeError('Unexpected HTTP result through XHTTP')
            print(f'PASS XHTTP Reality {address}', flush=True)
        for address, port in [('198.51.100.11', lab.HTTP_PORT), (lab.IPV4, lab.HTTP_PORT + 1)]:
            try:
                status, _ = request(address, port)
            except (http.client.RemoteDisconnected, ConnectionResetError):
                continue
            if status < 400:
                raise RuntimeError('XHTTP fixture accepted a forbidden destination')
        if client.poll() is not None:
            raise RuntimeError('Test client stopped unexpectedly')
        print('PASS XHTTP destination restrictions', flush=True)


@contextmanager
def observe_sni(folder, output):
    # REALITY mirrors ClientHello to its handshake target. Keep only a
    # pass/fail byte for each hello, never the received name or TLS data.
    lab.check_isolation()
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(folder / 'cert.pem', folder / 'key.pem')
    context.set_alpn_protocols(['h2', 'http/1.1'])

    class Handshake(socketserver.BaseRequestHandler):
        def handle(self):
            self.request.settimeout(5)
            # REALITY takes over before a full handshake is completed.
            with suppress(OSError), context.wrap_socket(self.request, server_side=True):
                pass

    source = folder / 'sni'
    witness = output.with_name(output.name + '.sni')
    with source.open('xb', buffering=0) as log:
        def record(_socket, name, _context):
            log.write(b'+' if name == 'localhost' else b'-')

        context.sni_callback = record
        os.link(source, witness)
        try:
            with lab.serve(socketserver.ThreadingTCPServer((LOCAL, HANDSHAKE), Handshake)):
                yield None
        finally:
            if witness.exists() and os.path.samestat(source.stat(), witness.lstat()):
                witness.unlink()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--core', type=Path, default=os.environ.get('VELUM_TEST_CORE', ROOT / 'bin/sing-box'))
    parser.add_argument('--xray', type=Path, default=os.environ.get('VELUM_TEST_XRAY', ROOT / 'bin/xray'))
    parser.add_argument('--profiles', type=Path)
    parser.add_argument('--nonce', default=secrets.token_hex(16))
    parser.add_argument('--self-test', action='store_true')
    parser.add_argument('--observe-sni', action='store_true',
                        help='record localhost ClientHello checks beside the fixture for --xhttp-mobility')
    parser.add_argument('--observe-routes', action='store_true',
                        help='enable isolated subscription route controls and a synthetic DNS peer')
    args = parser.parse_args()
    lab.check_isolation()
    if not re.fullmatch(r'[A-Za-z0-9._-]{1,128}', args.nonce):
        parser.error('Invalid nonce')
    if not args.self_test and not args.profiles:
        parser.error('--profiles is required in server mode')
    parent = args.profiles.parent.resolve(strict=True) if args.profiles else Path('/tmp')
    if any((folder / '.git').exists() or folder == ROOT for folder in (parent, *parent.parents)):
        parser.error('Choose a profile file outside the repository')
    if args.profiles and os.path.lexists(args.profiles):
        parser.error('Choose an unused profile file')
    core = args.core.resolve(strict=True)
    xray = args.xray.resolve(strict=True)
    if subprocess.check_output([core, 'version', '--name'], text=True, timeout=10).strip() != '1.12.12':
        parser.error('Pinned sing-box 1.12.12 required')
    if not subprocess.check_output([xray, 'version'], text=True, timeout=10).startswith('Xray 26.10.31 '):
        parser.error('Pinned Xray 26.10.31 required')
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='velum-xhttp-', dir=parent) as tmp:
        folder = Path(tmp)
        output = parent / args.profiles.name if args.profiles else folder / 'self-test.json'
        profiles, handshake, reality = credentials(core, folder, args.nonce)
        with http.server.ThreadingHTTPServer((LOCAL, 0), Origin) as origin, \
                (observe_routes(folder, output, origin) if args.observe_routes
                 else nullcontext()) as dns_port:
            origin.nonce = args.nonce.encode('ascii')
            origin.transport = 'xhttp'
            worker = threading.Thread(target=origin.serve_forever, daemon=True)
            worker.start()
            try:
                config = server_config(profiles['xhttp'], reality, origin.server_port, dns_port=dns_port)
                target = (observe_sni(folder, output) if args.observe_sni else
                          lab.engine(core, folder, 'handshake', handshake, HANDSHAKE))
                with target as tls, \
                        xray_engine(xray, folder, 'server', config) as server, \
                        lab.publish(folder, output, profiles):
                    print('READY VLESS XHTTP/Reality', flush=True)
                    if args.self_test:
                        self_test(xray, folder, json.loads(output.read_text()))
                        if args.observe_sni and not re.fullmatch(rb'[+]+', (folder / 'sni').read_bytes()):
                            raise RuntimeError('Expected XHTTP ClientHello SNI localhost')
                        if server.poll() is not None or (tls is not None and tls.poll() is not None):
                            raise RuntimeError('Fixture stopped during self-test')
                    else:
                        while server.poll() is None and (tls is None or tls.poll() is None):
                            lab.check_isolation()
                            time.sleep(0.5)
                        raise RuntimeError('Fixture stopped unexpectedly')
            finally:
                origin.shutdown()
                worker.join()


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        main()
    except KeyboardInterrupt:
        pass
