#!/usr/bin/env python3
"""Exercise the guard with a real daemon in two isolated network namespaces."""
import argparse
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import secrets
import socket
import struct
import subprocess
import sys
import tempfile
import urllib.request

from guard import require_lab, TABLE

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('network', HERE.parent / 'test-linux-network.py')
network = importlib.util.module_from_spec(spec)
spec.loader.exec_module(network)
run, wait_for = network.run, network.wait_for
ENDPOINT = '198.18.0.2'
ORIGIN = '198.19.0.2'
ORIGIN6 = 'fd00:19::2'
ENABLE = ['enable', '--endpoint', ENDPOINT, '--protocol', 'udp', '--port', '8443']


def guard(*args, reject=False):
    cmd = [sys.executable, '-B', str(HERE / 'guard.py'), *args]
    p = subprocess.run(cmd, capture_output=True, timeout=8, text=True)
    if reject:
        assert p.returncode != 0 and 'guard:' in p.stderr, (args[0], p.stderr)
    elif p.returncode:
        raise RuntimeError(p.stderr)
    return p.stdout.strip()


def table(name):
    return run('nft', '-jan', 'list', 'table', 'inet', name)


def counters():
    result = {}
    for entry in json.loads(table('guard_probe'))['nftables']:
        if 'rule' in entry:
            rule = entry['rule']
            result[rule['chain']] = next(expr['counter']['packets'] for expr in rule['expr'] if 'counter' in expr)
    return result


def expect_drop(operation, prefix=''):
    before = counters()
    try:
        operation()
    except (PermissionError, TimeoutError):
        pass
    after = counters()
    assert (after[prefix + 'before'] > before[prefix + 'before'] and
            after[prefix + 'after'] == before[prefix + 'after']), (before, after)


def blocked_paths(established):
    # Independent counters bracket the guard. TCP can time out instead of returning EPERM.
    expect_drop(lambda: established.send(b'after'))
    for addr, port, kind in [(ENDPOINT, 8443, socket.SOCK_STREAM),
                             (ENDPOINT, 8444, socket.SOCK_DGRAM),
                             (ORIGIN, 8443, socket.SOCK_DGRAM)] + [
            (addr, port, kind) for addr in [ORIGIN, ORIGIN6]
            for port in [53, 853, 8080] for kind in [socket.SOCK_STREAM, socket.SOCK_DGRAM]]:
        family = socket.AF_INET6 if ':' in addr else socket.AF_INET
        with socket.socket(family, kind) as sock:
            sock.settimeout(.2)
            if kind == socket.SOCK_DGRAM:
                expect_drop(lambda: sock.sendto(b'drop', (addr, port)))
            else:
                expect_drop(lambda: sock.connect((addr, port)))


def check_dns():
    query = b'VG' + struct.pack('!HHHHH', 0x100, 1, 0, 0, 0)
    query += b'\x05guard\x05velum\x04test\0' + struct.pack('!HH', 1, 1)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.settimeout(5)
        sock.sendto(query, ('192.0.2.53', 53))
        answer = sock.recv(4096)
    assert answer[:2] == b'VG' and socket.inet_aton(ORIGIN) in answer


def check_guard(folder, bindir):
    baseline = network.routing_snapshot()
    assert network.http_proof(ORIGIN, 'before')['peer'] == '198.18.0.1'
    assert network.http_proof(ORIGIN6, 'before')['peer'] == 'fd00:18::1'
    run('nft', 'add', 'table', 'inet', 'guard_probe')
    for chain, priority in [('before', 9), ('after', 11)]:
        run('nft', 'add', 'chain', 'inet', 'guard_probe', chain,
            f'{{ type filter hook output priority {priority}; policy accept; }}')
        run('nft', 'add', 'rule', 'inet', 'guard_probe', chain, 'oifname', 'lab0',
            'meta', 'l4proto', '{ tcp, udp }', 'counter')
        run('nft', 'add', 'chain', 'inet', 'guard_probe', 'tun_' + chain,
            f'{{ type filter hook output priority {priority}; policy accept; }}')
        run('nft', 'add', 'rule', 'inet', 'guard_probe', 'tun_' + chain, 'oifname', 'velum0',
            'ip', 'daddr', ORIGIN, 'udp', 'dport', '8080', 'counter')
    run('nft', 'add', 'table', 'inet', 'foreign_lab')
    foreign = table('foreign_lab')
    run('nft', 'add', 'table', 'inet', TABLE)
    collision = table(TABLE)
    guard(*ENABLE, reject=True)
    guard('disable', '0' * 32 + '.' + '0' * 64, reject=True)
    assert table(TABLE) == collision
    # Remove just the deliberately conflicting table created by the test.
    run('nft', 'delete', 'table', 'inet', TABLE)
    guard(*ENABLE[:-1], '53', reject=True)

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as established:
        established.settimeout(4)
        established.connect((ORIGIN, 8080))
        established.send(b'before')
        assert established.recv(256) == b'before198.18.0.1'
        receipt = guard(*ENABLE)
        assert guard('status', receipt) == 'verified'
        guard('allow-tun', receipt, reject=True)
        run('ip', 'link', 'add', 'velum0', 'type', 'dummy')
        run('ip', 'link', 'set', 'velum0', 'up')
        guard('allow-tun', receipt, reject=True)
        run('ip', 'link', 'del', 'velum0')
        guard('disable', '0' * 32 + receipt[32:], reject=True)
        assert guard('status', receipt) == 'verified'
        blocked_paths(established)
        print('PASS default drop before startup, IPv4/IPv6, direct DNS, old UDP and wrong transport', flush=True)

        token = secrets.token_hex(32)
        token_file = folder / 'token'
        token_file.write_text(token)
        token_file.chmod(0o600)
        env = dict(os.environ, SSL_CERT_FILE=str(folder / 'cert.pem'),
                   DBUS_SYSTEM_BUS_ADDRESS='unix:path=/nonexistent-velum-lab-bus')
        def api(path, body=None):
            data = None if body is None else json.dumps(body).encode()
            request = urllib.request.Request('http://127.0.0.1:27841/v1/' + path, data=data,
                                             headers={'Authorization': 'Bearer ' + token,
                                                      'Content-Type': 'application/json'})
            with network.HTTP.open(request, timeout=20) as response:
                return json.load(response)

        original = json.loads(table(TABLE))['nftables']
        selected = receipt
        previous_index = None
        for phase in ('startup', 'recovery'):
            with (folder / 'daemon.log').open('a') as log:
                daemon = subprocess.Popen([str(bindir / 'velumd'), '--tun', '--interface', 'lab0',
                                           '--core', str(network.CORE), '--token-file', str(token_file)],
                                          stdout=log, stderr=log, env=env)
            try:
                wait_for(lambda: api('status'), daemon)
                result = api('connect', {'uri': f'hy2://velum-local-test@{ENDPOINT}:8443?sni=localhost'})
                assert result['state'] == 'running', result
                index = socket.if_nametoindex('velum0')
                assert index != previous_index
                previous_index = index
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
                    expect_drop(lambda: probe.sendto(b'unselected', (ORIGIN, 8080)), 'tun_')
                with open('/proc/self/ns/net', 'rb', buffering=0) as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    guard('allow-tun', selected, reject=True)
                assert guard('status', selected) == 'verified'
                old = selected
                selected = guard('allow-tun', old)
                assert json.loads(table(TABLE))['nftables'][:-1] == original
                guard('disable', old, reject=True)
                guard('allow-tun', selected, reject=True)
                assert network.http_proof(ORIGIN, 'vpn')['peer'] == ORIGIN
                assert network.http_proof(ORIGIN6, 'vpn')['peer'] == ORIGIN6
                check_dns()
                print(f'PASS {phase}: locked command refused, pinned Hysteria2, TCP v4/v6 and DNS via TUN', flush=True)
                daemon.kill()
                assert daemon.wait(timeout=8) == -9
                wait_for(lambda: network.routing_snapshot() == baseline)
                guard('allow-tun', selected, reject=True)
                assert guard('status', selected) == 'verified'
                blocked_paths(established)
                print('PASS SIGKILL velumd, TUN gone, OUTPUT guard remains active', flush=True)
            finally:
                network.stop(daemon)
        guard('disable', selected)
        assert table('foreign_lab') == foreign
        assert network.http_proof(ORIGIN, 'after')['peer'] == '198.18.0.1'
        assert network.http_proof(ORIGIN6, 'after')['peer'] == 'fd00:18::1'
        tcp_only = guard('enable', '--endpoint', ORIGIN, '--protocol', 'tcp', '--port', '8080')
        assert network.http_proof(ORIGIN, 'tcp-only')['peer'] == '198.18.0.1'
        expect_drop(lambda: established.send(b'wrong-transport'))
        guard('disable', tcp_only)
        new = guard(*ENABLE)
        guard('disable', selected, reject=True)
        assert guard('status', new) == 'verified'
        run('nft', 'add', 'rule', 'inet', TABLE, 'output', 'drop')
        changed = table(TABLE)
        guard('disable', new, reject=True)
        assert table(TABLE) == changed and table('foreign_lab') == foreign
        print('PASS scoped removal, foreign table preserved, stale and altered receipts refused', flush=True)


def isolated(bindir):
    require_lab()
    network.require_isolation(is_peer=False)
    if {name for _, name in socket.if_nameindex()} != {'lo'}:
        raise RuntimeError('client namespace is not empty')
    run('mount', '--make-rprivate', '/')
    run('mount', '-t', 'tmpfs', '-o', 'mode=0755', 'tmpfs', '/run')
    with tempfile.TemporaryDirectory(prefix='velum-guard-') as tmp:
        folder = Path(tmp)
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
                        '-nodes', '-keyout', str(folder / 'key.pem'), '-out', str(folder / 'cert.pem'),
                        '-days', '1', '-subj', '/CN=Velum guard lab', '-addext',
                        'subjectAltName=DNS:localhost,IP:198.18.0.2,IP:1.1.1.1'],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        keys = run(str(network.CORE), 'generate', 'reality-keypair').splitlines()
        private = next(line.split(':', 1)[1].strip() for line in keys if line.startswith('PrivateKey:'))
        (folder / 'reality-private').write_text(private)
        peer = subprocess.Popen(['unshare', '--net', sys.executable, '-B', str(Path(__file__).resolve()),
                                 '--bin-dir', str(bindir), '--peer', tmp])
        try:
            wait_for(lambda: os.readlink(f'/proc/{peer.pid}/ns/net') != os.readlink('/proc/self/ns/net'), peer)
            run('ip', 'link', 'set', 'lo', 'up')
            run('ip', 'link', 'add', 'lab0', 'type', 'veth', 'peer', 'name', 'lab1')
            run('ip', 'link', 'set', 'lab1', 'netns', str(peer.pid))

            def remote(*args):
                run('nsenter', '-t', str(peer.pid), '-n', '--', 'ip', *args)

            remote('link', 'set', 'lo', 'up')
            remote('link', 'set', 'lab1', 'up')
            remote('addr', 'add', '198.18.0.2/24', 'dev', 'lab1')
            remote('-6', 'addr', 'add', 'fd00:18::2/64', 'dev', 'lab1', 'nodad')
            for addr in ('198.19.0.2', '198.20.0.2', '1.1.1.1'):
                remote('addr', 'add', addr + '/32', 'dev', 'lo')
            for addr in ('fd00:19::2', 'fd00:20::2'):
                remote('-6', 'addr', 'add', addr + '/128', 'dev', 'lo', 'nodad')
            run('ip', 'link', 'set', 'lab0', 'up')
            run('ip', 'addr', 'add', '198.18.0.1/24', 'dev', 'lab0')
            run('ip', '-6', 'addr', 'add', 'fd00:18::1/64', 'dev', 'lab0', 'nodad')
            run('ip', 'route', 'add', 'default', 'via', ENDPOINT)
            run('ip', '-6', 'route', 'add', 'default', 'via', 'fd00:18::2')
            (folder / 'network-ready').touch()
            wait_for(lambda: (folder / 'peer-ready').exists(), peer)
            wait_for(lambda: 'tentative' not in run('ip', '-6', 'addr', 'show', 'dev', 'lab0'))
            check_guard(folder, bindir)
        finally:
            network.stop(peer)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--bin-dir', type=Path, default=network.ROOT / 'bin')
    parser.add_argument('--isolated', action='store_true', help=argparse.SUPPRESS)
    parser.add_argument('--peer', type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    bindir = args.bin_dir.resolve()
    network.CORE = bindir / 'sing-box'
    network.XRAY = bindir / 'xray'
    if args.peer:
        require_lab()
        return network.peer(args.peer)
    if args.isolated:
        return isolated(bindir)
    if sys.platform != 'linux' or os.geteuid() == 0 or not __debug__:
        parser.error('run as an ordinary Linux user with assertions enabled')
    for name in ['velumd', 'sing-box', 'xray']:
        if not (bindir / name).is_file():
            parser.error(f'missing lab binary {name}')
    env = dict(os.environ, VELUM_TEST_ENDPOINT_LISTEN=ENDPOINT)
    for name in ('net', 'mnt', 'pid'):
        env[f'VELUM_NETWORK_HOST_{name.upper()}NS'] = os.readlink('/proc/self/ns/' + name)
    subprocess.run(['unshare', '--user', '--map-root-user', '--mount', '--net', '--pid', '--fork',
                    '--mount-proc', '--kill-child=KILL', sys.executable, '-B', str(Path(__file__).resolve()),
                    '--bin-dir', str(bindir), '--isolated'], check=True, timeout=75, env=env)


if __name__ == '__main__':
    main()
