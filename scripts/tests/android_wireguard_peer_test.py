#!/usr/bin/env python3
"""Offline tests by default. --core /absolute/sing-box also tests the isolated peer."""
import base64
import configparser
import contextlib
import http.client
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
import time
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, Mock, mock_open, patch


SCRIPT = Path(__file__).resolve().parents[1] / 'test-android-wireguard-peer.py'
spec = importlib.util.spec_from_file_location('android_wireguard_peer', SCRIPT)
peer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(peer)
CORE = None


def question(kind, edns=False):
    header = struct.pack('!6H', 0x1234, 0x0100, 1, 0, 0, int(edns))
    payload = b'\x06WG-lab\x04test\0' + struct.pack('!HH', kind, 1)
    if edns:
        payload += struct.pack('!BHHIH', 0, 41, 1232, 0, 0)
    return header + payload


class FixtureTests(unittest.TestCase):
    def test_isolation_precedes_keys_files_and_listeners(self):
        with patch.object(peer.os, 'geteuid', return_value=1000), \
                patch.object(peer.socket, 'socket') as bind, patch.object(peer, 'keypair') as generate, \
                patch.object(Path, 'mkdir') as create, patch.object(peer.subprocess, 'Popen') as child:
            with self.assertRaises(peer.Failure):
                peer.serve(Path('/unused'), Path('/unused'))
            for operation in (bind, generate, create, child):
                operation.assert_not_called()

    def test_namespace_owners_private_proc_and_exact_loopback(self):
        user = SimpleNamespace(st_dev=1, st_ino=10)
        other = SimpleNamespace(st_dev=1, st_ino=11)
        addresses = [{'local': host, 'prefixlen': bits} for host, bits in
                     [('127.0.0.1', 8), ('::1', 128), ('2001:db8:aaaa::1', 128)]]
        platform = SimpleNamespace(platform='linux', flags=SimpleNamespace(isolated=1))
        with contextlib.ExitStack() as stack:
            def replace(obj, name, **options):
                return stack.enter_context(patch.object(obj, name, **options))

            replace(peer, 'sys', new=platform)
            replace(peer.os, 'geteuid', return_value=0)
            replace(peer.os, 'stat', return_value=user)
            replace(Path, 'read_text', return_value='0 1000 1')
            stack.enter_context(patch('builtins.open', mock_open()))
            replace(peer.fcntl, 'ioctl', return_value=123)
            owner = replace(peer.os, 'fstat', return_value=user)
            close = replace(peer.os, 'close')
            same = replace(peer.os.path, 'samefile', return_value=True)
            check = Mock()
            stack.enter_context(patch.dict(peer.LAB, isolation=check))
            output = replace(peer.subprocess, 'check_output')
            for position in range(3):
                owner.side_effect = [user] * position + [other]
                close.reset_mock()
                with self.assertRaises(peer.Failure):
                    peer.isolation()
                self.assertEqual(close.call_count, position + 1)
            owner.side_effect = None
            same.return_value = False
            with self.assertRaises(peer.Failure):
                peer.isolation()
            check.assert_not_called()
            output.assert_not_called()
            same.return_value = True
            output.return_value = json.dumps([{'addr_info': addresses}])
            peer.isolation()
            for bad in [addresses[:2], addresses + [{'local': '10.77.0.1', 'prefixlen': 32}]]:
                output.return_value = json.dumps([{'addr_info': bad}])
                with self.assertRaises(peer.Failure):
                    peer.isolation()

    def test_one_peer_profile_and_no_unrestricted_egress(self):
        keys = [base64.b64encode(bytes([i]) * 32).decode() for i in range(1, 5)]
        ports = {(host, service): 25000 + n * 10 + k
                 for n, host in enumerate(('127.0.0.1', '::1'))
                 for k, service in enumerate(('http', 'udp', 'dns'))}
        with patch.object(peer, 'keypair', side_effect=(keys[:2], keys[2:])):
            config, profile = peer.profiles('unused', ports)
        ini = configparser.ConfigParser(interpolation=None)
        ini.read_string(profile.decode())
        self.assertEqual(ini.sections(), ['Interface', 'Peer'])
        self.assertEqual(ini['Interface']['Address'], '10.77.0.2/32,fd20::2/128')
        self.assertEqual(ini['Interface']['DNS'], '10.77.0.1')
        self.assertEqual(ini['Peer']['Endpoint'], '10.0.2.2:51820')
        self.assertEqual(ini['Peer']['AllowedIPs'], '10.77.0.1/32,fd20::1/128')
        self.assertTrue(keys[0].encode() not in profile and keys[2] not in json.dumps(config))
        endpoint, = config['endpoints']
        self.assertFalse(endpoint['system'])
        self.assertEqual(endpoint['peers'][0]['allowed_ips'], ['10.77.0.2/32', 'fd20::2/128'])
        self.assertTrue(endpoint['peers'][0]['pre_shared_key'] == ini['Peer']['PresharedKey'])
        rules = config['route']['rules']
        self.assertEqual(rules[-1], {'action': 'reject'})
        self.assertEqual(len(rules), 7)
        for rule in rules[:-1]:
            self.assertEqual(rule['inbound'], 'wg')
            self.assertEqual(rule['udp_connect'], rule['network'] == 'udp')
            self.assertIn(rule['port'], (53, 19808, 19809))
            self.assertIn(rule['override_address'], ('127.0.0.1', '::1'))
        with patch.object(peer, 'keypair', return_value=keys[:2]):
            with self.assertRaises(peer.Failure):
                peer.profiles('unused', ports)

    def test_dns_exact_name_and_bounded_edns(self):
        for kind, address in [(1, '10.77.0.1'), (28, 'fd20::1')]:
            for extra in (False, True):
                data = question(kind, extra)
                key, reply = peer.dns_answer(data)
                self.assertEqual(key, 'dnsA' if kind == 1 else 'dnsAAAA')
                self.assertEqual(struct.unpack_from('!6H', reply), (0x1234, 0x8580, 1, 1, 0, 0))
                self.assertTrue(reply.endswith(peer.ipaddress.ip_address(address).packed))
        for bad in [question(16), question(1)[:-1], question(1, True)[:-1],
                    question(1).replace(b'WG-lab', b'badlab'), question(1) + b'junk',
                    b'\x00' * 12, b'\x00\x01\x81' + question(1)[3:]]:
            self.assertIsNone(peer.dns_answer(bad))

    def test_only_exact_live_core_socket_counts(self):
        child = Mock(pid=999)
        child.poll.return_value = None
        local = peer.proc_endpoint('127.0.0.1', 45123)
        target = peer.proc_endpoint('127.0.0.1', 36210)
        row = f'header\n 0: {local} {target} 01 0:0 00:0 0 0 0 401\n'
        with patch.object(Path, 'read_text', return_value=row), \
                patch.object(Path, 'iterdir', return_value=[Path('fd')]), \
                patch.object(peer.os, 'readlink', return_value='socket:[402]') as fd:
            self.assertFalse(peer.own_socket(child, 'udp', local, target, '01'))
            fd.return_value = 'socket:[401]'
            self.assertTrue(peer.own_socket(child, 'udp', local, target, '01'))
            self.assertFalse(peer.own_socket(child, 'udp', target, local, '01'))
            self.assertFalse(peer.own_socket(child, 'udp', local, target, '07'))
            child.poll.return_value = 1
            self.assertFalse(peer.own_socket(child, 'udp', local, target, '01'))

    def test_disappearing_socket_never_grants_ownership(self):
        child = Mock(pid=999)
        child.poll.return_value = None
        row = 'header\n 0: local remote 01 0:0 00:0 0 0 0 401\n'
        with patch.object(Path, 'iterdir', return_value=[]), patch.object(Path, 'read_text') as read:
            for snapshots, expected in ((['header\n'], 'no-socket'), ([row, row], 'no-peer-fd'),
                                        ([row.replace(' 01 ', ' 08 ')], 'wrong-state'),
                                        ([row, 'header\n'], 'socket-gone')):
                read.side_effect = snapshots
                self.assertEqual(peer.socket_check(child, 'tcp', 'local', 'remote', '01'), expected)

    def http(self, request, reason='peer', *, mark=1741, exit_status=None):
        sock, stream = Mock(), MagicMock()
        child = Mock()
        child.poll.return_value = exit_status
        sock.getsockname.return_value = ('127.0.0.1', 12345)
        sock.accept.return_value = stream, ('127.0.0.1', 12346)
        stream.getsockopt.return_value = mark
        stream.recv.side_effect = [request, b'']
        counts = dict(http4=0, empty4=0, rejected=0)
        with patch.object(peer, 'socket_check', return_value=reason), \
                patch.object(peer, 'atomic_write') as publish:
            peer.receiver(child, sock, 'http', counts, Path('/unused'), 1741)
        if publish.called:
            self.assertEqual(json.loads(publish.call_args.args[1]), counts)
        return counts, stream

    def test_only_current_family_and_fixed_size_hex_nonce_are_reflected(self):
        nonce = b'0123456789abcdef' * 2
        request = b'GET /4-' + nonce + b' HTTP/1.1\r\nHost: localhost\r\n\r\n'
        counts, stream = self.http(request)
        self.assertEqual(counts, dict(http4=1, empty4=0, rejected=0, http4Ids=[nonce.decode()]))
        stream.sendall.assert_called_once_with(
            b'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\n'
            b'Connection: close\r\nX-Velum-Probe: 4-' + nonce +
            b'\r\nContent-Length: 23\r\n\r\nvelum-android-wireguard')
        for bad in [request.replace(b'4-', b'6-'), request.replace(nonce, nonce[:-1]),
                    request.replace(nonce, b'g' * 32), b'GET / HTTP/1.1\r\n\r\n']:
            counts, stream = self.http(bad)
            self.assertEqual(counts, dict(http4=0, empty4=0, rejected=0))
            stream.sendall.assert_not_called()

    def test_socket_rejection_never_counts_as_delivery_or_echoes_data(self):
        for reason, data, status in (('no-peer-fd', b'', 'closed'), ('no-peer-fd', b'private', 'payload'),
                                     ('source-mismatch', b'', 'closed'), ('peer-exited', b'', 'closed'),
                                     ('wrong-state', b'x', 'payload'),
                                     ('socket-gone', BlockingIOError(), 'pending'),
                                     ('wrong-state', ConnectionResetError(), 'socket-error')):
            counts, stream = self.http(data, reason)
            key = f'http4/{reason}/{status}'
            self.assertIn(key, peer.REJECTIONS)
            self.assertEqual(counts, dict(http4=0, empty4=0, rejected=1, rejectedByReason={key: 1}))
            stream.recv.assert_called_once_with(1, socket.MSG_PEEK)
            stream.sendall.assert_not_called()

    def test_only_live_peer_with_matching_syn_mark_can_account_for_empty_close(self):
        for reason in ('no-socket', 'wrong-state', 'socket-gone', 'peer'):
            counts, stream = self.http(b'', reason)
            self.assertEqual(counts, dict(http4=0, empty4=1, rejected=0))
            stream.sendall.assert_not_called()
        counts, stream = self.http(b'', 'no-socket', exit_status=1)
        self.assertEqual(counts['rejected'], 1)
        self.assertEqual(counts['empty4'], 0)
        stream.sendall.assert_not_called()
        for reason, data, mark in [('no-socket', b'', 0), ('wrong-state', b'', 1742),
                                   ('peer', b'GET /4-' + b'a' * 32 + b' HTTP/1.1\r\n\r\n', 0)]:
            counts, stream = self.http(data, reason, mark=mark)
            status = 'payload' if data else 'closed'
            self.assertEqual(counts, dict(http4=0, empty4=0, rejected=1,
                                          rejectedByReason={f'http4/unmarked-syn/{status}': 1}))
            stream.sendall.assert_not_called()

    def test_tcp_mark_policy_is_confined_and_reverted_even_on_failure(self):
        with patch.object(peer, 'isolation', side_effect=peer.Failure('outside')), \
                patch.object(Path, 'write_text') as write, self.assertRaises(peer.Failure):
            with peer.accept_peer_marks():
                self.fail('unexpected entry')
        write.assert_not_called()
        with patch.object(peer, 'isolation'), patch.object(Path, 'read_text', side_effect=['0', '1', '0']), \
                patch.object(Path, 'write_text') as write, self.assertRaisesRegex(RuntimeError, 'fixture'):
            with peer.accept_peer_marks():
                raise RuntimeError('fixture')
        self.assertEqual([c.args[0] for c in write.call_args_list], ['1', '0'])

    def test_failed_publication_leaves_no_temporary_file(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / peer.PROFILE
            with patch.object(peer.os, 'replace', side_effect=OSError):
                with self.assertRaises(OSError):
                    peer.atomic_write(path, b'placeholder')
            self.assertFalse(list(Path(root).iterdir()))
            peer.atomic_write(path, b'placeholder')
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)


def wait_for(predicate, seconds=10):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.05)
    raise TimeoutError('WireGuard fixture state did not settle')


def released():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        try:
            probe.bind(('127.0.0.1', peer.PORT))
        except OSError:
            return False
        return True


class IsolatedTests(unittest.TestCase):
    def setUp(self):
        if CORE is None:
            self.skipTest('Explicit --core and private VelumLab namespaces required')
        peer.isolation()
        self.assertTrue(released())
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name) / 'wg'
        self.profile = self.folder / peer.PROFILE
        self.cli = subprocess.Popen([sys.executable, '-IB', SCRIPT, '--core', CORE, '--out', self.folder],
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(self.cli.stdout.close)
        self.addCleanup(self.cli.stderr.close)
        self.addCleanup(peer.stop_core, self.cli)
        wait_for(lambda: self.profile.exists() or self.cli.poll() is not None)
        self.assertIsNone(self.cli.poll())
        self.assertEqual(self.folder.stat().st_mode & 0o777, 0o700)
        self.assertEqual(self.profile.stat().st_mode & 0o777, 0o600)
        self.ini = configparser.ConfigParser(interpolation=None)
        self.ini.read(self.profile)
        self.assertFalse(released())

    def counts(self):
        return json.loads((self.folder / 'counters.json').read_bytes())

    def check_output(self):
        stdout, stderr = self.cli.communicate(timeout=6)
        for key in [self.ini['Interface']['PrivateKey'], self.ini['Peer']['PresharedKey'],
                    self.ini['Peer']['PublicKey']]:
            self.assertTrue(key.encode() not in stdout + stderr)
        wait_for(released)

    def test_cli_death_releases_peer(self):
        self.cli.kill()
        self.check_output()

    def test_inherited_mark_identifies_empty_fin_but_never_licenses_stale_payload(self):
        # A controlled sender closes before accept. Its fd is already gone,
        # so these checks exercise the kernel mark, not a mocked getsockopt.
        sender = SimpleNamespace(pid=os.getpid(), poll=lambda: None)
        mark = secrets.randbelow(0x7fffffff) + 1
        for family, host, version in [(socket.AF_INET, '127.0.0.1', '4'), (socket.AF_INET6, '::1', '6')]:
            with socket.socket(family, socket.SOCK_STREAM) as listener:
                listener.bind((host, 0))
                listener.settimeout(1)
                listener.listen(1)
                request = b'GET /' + version.encode() + b'-' + b'a' * 32 + b' HTTP/1.1\r\n\r\n'
                for data in (b'', request):
                    with socket.socket(family, socket.SOCK_STREAM) as client:
                        client.settimeout(1)
                        client.setsockopt(socket.SOL_SOCKET, socket.SO_MARK, mark)
                        client.connect(listener.getsockname())
                        if data:
                            client.sendall(data)
                        client.shutdown(socket.SHUT_WR)
                    counts = dict(http4=0, http6=0, rejected=0, empty4=0, empty6=0)
                    with tempfile.TemporaryDirectory() as output:
                        peer.receiver(sender, listener, 'http', counts, Path(output), mark)
                    self.assertEqual(counts['http' + version], 0)
                    self.assertEqual(counts['empty' + version], int(not data))
                    self.assertEqual(counts['rejected'], int(bool(data)))

    def test_unmarked_direct_empty_handshakes_are_rejected_in_both_families(self):
        proc = Path('/proc') / str(self.cli.pid)
        fds = {os.readlink(fd) for fd in (proc / 'fd').iterdir()}
        for suffix, host in [('', '127.0.0.1'), ('6', '::1')]:
            rows = (proc / 'net' / ('tcp' + suffix)).read_text().splitlines()[1:]
            port, = [int(f[1].split(':')[1], 16) for f in map(str.split, rows)
                     if f[3] == '0A' and 'socket:[' + f[9] + ']' in fds]
            with socket.create_connection((host, port), timeout=1):
                pass
        wait_for(lambda: self.counts()['rejected'] == 2)
        counts = self.counts()
        self.assertEqual(counts['empty4'] + counts['empty6'] + counts['http4'] + counts['http6'], 0)
        for v in ('4', '6'):
            self.assertTrue(any(k.startswith('http' + v + '/unmarked-syn/')
                                for k in counts['rejectedByReason']))

    def test_encrypted_delivery_and_direct_refusal(self):
        # Find the CLI's actual random loopback receivers, then address
        # them directly from this process without involving WireGuard.
        proc = Path('/proc') / str(self.cli.pid)
        fds = {os.readlink(fd) for fd in (proc / 'fd').iterdir()}
        for table, kind in [('tcp', socket.SOCK_STREAM), ('udp', socket.SOCK_DGRAM)]:
            rows = (proc / 'net' / table).read_text().splitlines()[1:]
            ports = [int(f[1].split(':')[1], 16) for f in map(str.split, rows)
                     if 'socket:[' + f[9] + ']' in fds]
            self.assertTrue(ports)
            with socket.socket(socket.AF_INET, kind) as direct:
                direct.settimeout(0.5)
                direct.connect(('127.0.0.1', ports[0]))
                try:
                    direct.sendall(b'GET /4-' + b'a' * 32 + b' HTTP/1.1\r\nHost: localhost\r\n\r\n')
                    self.assertFalse(direct.recv(512))
                except (ConnectionResetError, BrokenPipeError, TimeoutError):
                    pass
        wait_for(lambda: self.counts()['rejected'] == 2)
        counts = self.counts()
        self.assertFalse(any(v for k, v in counts.items() if k not in ('rejected', 'rejectedByReason', 'peerPid')))
        self.assertEqual(sum(counts['rejectedByReason'].values()), 2)
        self.assertTrue(counts['rejectedByReason'].keys() <= peer.REJECTIONS)

        # A second userspace core replaces Android only in this isolated
        # self-test. Its endpoint is the host side of the emulator alias.
        inbounds, ports = [], {}
        with contextlib.ExitStack() as stack:
            for host in ('10.77.0.1', 'fd20::1'):
                for name, network, target in peer.SERVICES:
                    kind = socket.SOCK_STREAM if network == 'tcp' else socket.SOCK_DGRAM
                    slot = stack.enter_context(socket.socket(socket.AF_INET, kind))
                    slot.bind(('127.0.0.1', 0))
                    port = slot.getsockname()[1]
                    ports[host, name] = port
                    inbounds.append({'type': 'direct', 'listen': '127.0.0.1', 'listen_port': port,
                                     'network': network, 'override_address': host, 'override_port': target})
        config = {
            'log': {'disabled': True}, 'inbounds': inbounds,
            'endpoints': [{'type': 'wireguard', 'tag': 'client', 'system': False,
                           'address': self.ini['Interface']['Address'].split(','),
                           'private_key': self.ini['Interface']['PrivateKey'],
                           'peers': [{'address': '127.0.0.1', 'port': peer.PORT,
                                      'public_key': self.ini['Peer']['PublicKey'],
                                      'pre_shared_key': self.ini['Peer']['PresharedKey'],
                                      'allowed_ips': self.ini['Peer']['AllowedIPs'].split(',')}]}],
            'route': {'final': 'client'},
        }
        client = peer.start_core(CORE, self.folder)
        self.addCleanup(peer.stop_core, client)
        with client.stdin:
            client.stdin.write(json.dumps(config).encode('ascii'))
        wait_for(lambda: peer.own_socket(client, 'tcp', peer.proc_endpoint('127.0.0.1', ports['10.77.0.1', 'http']),
                                         peer.proc_endpoint('0.0.0.0', 0), '0A'))
        for version, host in [('4', '10.77.0.1'), ('6', 'fd20::1')]:
            with contextlib.closing(http.client.HTTPConnection('127.0.0.1', ports[host, 'http'], timeout=12)) as httpc:
                nonce = secrets.token_hex(16)
                httpc.request('GET', '/' + version + '-' + nonce)
                response = httpc.getresponse()
                self.assertEqual(response.status, 200)
                self.assertEqual(response.getheader('X-Velum-Probe'), version + '-' + nonce)
                self.assertEqual(response.read(), b'velum-android-wireguard')
                self.assertEqual(self.counts()['http' + version + 'Ids'], [nonce])
            for name, data in [('udp', secrets.token_bytes(32)), ('dns', question(1)), ('dns', question(28))]:
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
                    probe.settimeout(5)
                    probe.connect(('127.0.0.1', ports[host, name]))
                    probe.send(data)
                    self.assertEqual(probe.recv(4096), data if name == 'udp' else peer.dns_answer(data)[1])
        counts = self.counts()
        self.assertEqual([counts[k] for k in ('http4', 'http6', 'udp4', 'udp6', 'dnsA', 'dnsAAAA', 'rejected')],
                         [1, 1, 1, 1, 2, 2, 2])
        peer.stop_core(client)
        self.cli.terminate()
        self.check_output()
        self.assertEqual(self.cli.returncode, 0)
        self.assertFalse(self.profile.exists())


if __name__ == '__main__':
    if len(sys.argv) == 3 and sys.argv[1] == '--core':
        CORE = Path(sys.argv[2]).resolve(strict=True)
        sys.argv = [sys.argv[0]]
    unittest.main()
