"""Exercise packaged VLESS Vision + REALITY on a disposable Windows Build VM."""
import argparse
import hashlib
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import time
import uuid
from contextlib import ExitStack
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_runtime as runtime
from windows_runtime import LOOPBACK, require
from wireguard_runtime import read_exact, socks_address, socks_request

FLOW = 'xtls-rprx-vision'
TIMEOUT = 20


def peer_config(core, port, handshake, tcp, udp, dns):
    def generate(*args):
        return subprocess.check_output([core, 'generate', *args], text=True, encoding='ascii',
                                       stderr=subprocess.DEVNULL, timeout=15)

    pair = re.fullmatch(r'PrivateKey: ([\w-]{43})\nPublicKey: ([\w-]{43})\n',
                        generate('reality-keypair'), re.ASCII)
    require(pair, 'Unexpected REALITY key format')
    private, public = pair.groups()
    pem = generate('tls-keypair', 'localhost')
    key, separator, cert = pem.partition('-----BEGIN CERTIFICATE-----')
    require(separator and key.startswith('-----BEGIN PRIVATE KEY-----')
            and key.rstrip().endswith('-----END PRIVATE KEY-----')
            and cert.rstrip().endswith('-----END CERTIFICATE-----'), 'Unexpected temporary TLS key format')
    identity, sid = str(uuid.uuid4()), secrets.token_hex(8)
    uri = (f'vless://{identity}@{LOOPBACK}:{port}?security=reality&type=tcp&sni=localhost'
           f'&pbk={public}&sid={sid}&flow={FLOW}')
    # The TLS handshake target has no outbound permissions. Only the authenticated
    # Vision inbound may reach these specific IPv4 loopback fixture sockets.
    rules = [{'inbound': 'vision', 'network': network, 'ip_cidr': [LOOPBACK + '/32'],
              'port': ports, 'action': 'route', 'outbound': 'origin', 'udp_connect': network == 'udp'}
             for network, ports in [('tcp', [tcp]), ('udp', [udp, dns])]]
    return uri, {
        'log': {'disabled': True},
        'inbounds': [
            {'type': 'http', 'tag': 'handshake', 'listen': LOOPBACK, 'listen_port': handshake,
             'tls': {'enabled': True, 'key': key, 'certificate': separator + cert}},
            {'type': 'vless', 'tag': 'vision', 'listen': LOOPBACK, 'listen_port': port,
             'users': [{'uuid': identity, 'flow': FLOW}],
             'tls': {'enabled': True, 'server_name': 'localhost',
                     'reality': {'enabled': True, 'private_key': private, 'short_id': [sid],
                                 'handshake': {'server': LOOPBACK, 'server_port': handshake}}}},
        ],
        'outbounds': [{'type': 'direct', 'tag': 'origin'}],
        'route': {'rules': rules + [{'action': 'reject'}]},
    }


def wait_peer(peer, port, handshake):
    expected = sorted([f'{LOOPBACK}:{port}', f'{LOOPBACK}:{handshake}'])
    deadline = time.monotonic() + TIMEOUT
    while True:
        require(peer.poll() is None, 'Vision peer exited before readiness')
        listeners = runtime.powershell(f"""
            ConvertTo-Json -InputObject @(Get-NetTCPConnection -State Listen |
                Where-Object OwningProcess -eq {peer.pid} |
                ForEach-Object {{ "$($_.LocalAddress):$($_.LocalPort)" }})
        """)
        if sorted(listeners) == expected:
            return
        require(set(listeners) < set(expected) and time.monotonic() < deadline,
                'Unexpected or missing Vision listeners')
        time.sleep(0.1)


def check_path(alive, peer, port, source, tcp_target=None):
    require(source[0] == LOOPBACK and peer.poll() is None, 'Lost local Vision peer')
    child = alive()
    # Inspect the still-open SOCKS session. Exclude an accidental direct route
    # from the daemon child, even if it delivered the right nonce to the origin.
    witness = (f'Get-NetTCPConnection -State Established -LocalAddress {LOOPBACK} '
               f'-RemoteAddress {LOOPBACK} -RemotePort {tcp_target}' if tcp_target else 'Get-NetUDPEndpoint')
    owners = runtime.powershell(f"""
        @{{
          outer = @(Get-NetTCPConnection -State Established -LocalAddress {LOOPBACK} -RemoteAddress {LOOPBACK} -RemotePort {port} |
            ForEach-Object {{ [int]$_.OwningProcess }})
          origin = @({witness} -LocalPort {source[1]} | ForEach-Object {{ [int]$_.OwningProcess }})
        }} | ConvertTo-Json -Compress
    """)
    require(alive() == child and peer.poll() is None and child != peer.pid
            and set(owners['outer']) == {child} and set(owners['origin']) == {peer.pid},
            'Unexpected Vision transport or origin socket owner')


def tcp_probe(stream, origin, verify):
    target = origin.getsockname()[1]
    socks_request(stream, 1, socks_address(LOOPBACK, target))
    request = (f'GET /{secrets.token_hex(16)} HTTP/1.1\r\nHost: {LOOPBACK}:{target}\r\n'
               'Connection: close\r\n\r\n').encode('ascii')
    stream.sendall(request)
    conn, source = origin.accept()
    with conn:
        conn.settimeout(TIMEOUT)
        require(read_exact(conn, len(request)) == request, 'Unexpected Vision TCP challenge')
        verify(source, target)
        reply = b'HTTP/1.1 200 OK\r\nContent-Length: 32\r\nConnection: close\r\n\r\n' + secrets.token_bytes(32)
        conn.sendall(reply)
        require(read_exact(stream, len(reply)) == reply, 'Unexpected Vision TCP response')


def udp_probe(stream, origin, verify, *, dns_target=None):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
        sender.settimeout(TIMEOUT)
        sender.bind((LOOPBACK, 0))
        sender.connect(socks_request(stream, 3, socks_address(*sender.getsockname())))
        # Send DNS to a separate, reserved loopback port. Only the daemon's
        # DNS interception and remote UDP resolver can reach the expected origin.
        header = b'\x00\x00\x00' + socks_address(LOOPBACK, dns_target or origin.getsockname()[1])
        if dns_target:
            query, replies = runtime.dns_packets(False)
        else:
            query, replies = secrets.token_hex(16).encode('ascii'), (secrets.token_bytes(32),)
        require(sender.send(header + query) == len(header + query), 'Short SOCKS5 datagram')
        data, source = origin.recvfrom(2048)
        require(source[0] == LOOPBACK, 'Unexpected datagram source')
        if dns_target:
            require(data[2:] == query[2:], 'Unexpected upstream DNS question')
            reply = data[:2] + replies[0][2:]
        else:
            require(data == query, 'Unexpected Vision UDP challenge')
            reply = replies[0]
        require(origin.sendto(reply, source) == len(reply), 'Short datagram response')
        require(sender.recv(2048) in [header + packet for packet in replies],
                'Unexpected SOCKS5 source or datagram response')
        # Run PowerShell after answering, outside the DNS transaction timeout.
        verify(source)


def bind(stack, kind=socket.SOCK_STREAM):
    sock = stack.enter_context(socket.socket(socket.AF_INET, kind))
    sock.settimeout(TIMEOUT)
    sock.bind((LOOPBACK, 0))
    return sock


def session(core, daemon, directory, before, checks):
    with ExitStack() as stack:
        tcp = bind(stack)
        tcp.listen()
        udp, dns, sink = [bind(stack, socket.SOCK_DGRAM) for _ in range(3)]
        with ExitStack() as reserved:
            port, handshake, proxy = [bind(reserved).getsockname()[1] for _ in range(3)]
            uri, config = peer_config(core, port, handshake, tcp.getsockname()[1],
                                      udp.getsockname()[1], dns.getsockname()[1])
        peer = stack.enter_context(runtime.process([core, 'run', '-c', 'stdin'], directory,
                                                   quiet=True, config=config))
        wait_peer(peer, port, handshake)
        token, owner, _ = stack.enter_context(runtime.proxy_daemon(core, daemon, directory, quiet=True))
        status = runtime.api(token, 'connect', {
            'uri': uri,
            'settings': {'mode': 'proxy', 'proxyPort': proxy, 'dns': f'udp://{LOOPBACK}:{dns.getsockname()[1]}',
                         'directDns': f'udp://{LOOPBACK}:{sink.getsockname()[1]}'},
        })
        require(status['state'] == 'running' and status['mode'] == 'proxy' and not status['tunAllowed']
                and status['engine'] == 'sing-box' and status['proxy'] == f'{LOOPBACK}:{proxy}'
                and status['activeProfile'] == hashlib.sha256(uri.encode()).hexdigest()[:16],
                'Unexpected Vision profile, engine or proxy mode')
        with runtime.proxy_process(owner, core, proxy) as alive:
            def verify(source, target=None):
                check_path(alive, peer, port, source, target)

            require(runtime.snapshot() == before, 'Network settings changed before traffic')
            for name, origin in [('http', tcp), ('udp', udp), ('dns', dns)]:
                with socket.create_connection((LOOPBACK, proxy), timeout=TIMEOUT) as stream:
                    if name == 'http':
                        tcp_probe(stream, origin, verify)
                    else:
                        udp_probe(stream, origin, verify, dns_target=sink.getsockname()[1] if name == 'dns' else None)
                checks.append(f'{name} via SOCKS5 and VLESS Vision/REALITY, child and peer socket owners checked')
            require(runtime.snapshot() == before and owner.poll() is None and peer.poll() is None,
                    'Lost process or changed network during Vision traffic')
            alive()
            require(runtime.api(token, 'disconnect', {})['state'] == 'disconnected', 'Disconnect failed')
        runtime.check_disconnected(token, proxy)
        sink.setblocking(False)
        try:
            sink.recvfrom(2048)
        except BlockingIOError:
            pass
        else:
            raise RuntimeError('DNS bypassed the remote resolver')
        checks.append('daemon child exited, profile cleared and mixed listener closed')


def run():
    require(os.getenv('GITHUB_JOB') == 'windows-package-runtime', 'Requires Windows ZIP runtime job')
    runtime.check_vm(from_package=True)
    temp = Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    core = temp / 'velum-windows-runtime/sing-box.exe'
    daemon = core.with_name('velumd.exe')
    evidence = {'case': 'vision', 'commit': os.environ['GITHUB_SHA'], 'passed': False, 'checks': []}
    try:
        evidence['archive_sha256'] = runtime.stage_packaged_engines(temp)
        version = subprocess.check_output([core, 'version', '--name'], text=True, timeout=10)
        require(version.strip() == '1.12.12', 'Unexpected sing-box version')
        evidence['sha256'] = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in (core, daemon)}
        before = runtime.snapshot()
        runtime.check_baseline(before)
        try:
            with tempfile.TemporaryDirectory(dir=temp) as private:
                session(core, daemon, Path(private), before, evidence['checks'])
        finally:
            runtime.wait_for_baseline(before)
            evidence['checks'].append('final routes, DNS and test adapter match baseline')
        evidence['passed'] = True
    finally:
        result = json.dumps(evidence, indent=2)
        (temp / 'velum-runtime-vision.json').write_text(result, encoding='utf-8')
        print(result)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--disposable-ci', required=True, action='store_true')
    parser.add_argument('--from-package', required=True, action='store_true')
    parser.parse_args()
    run()
