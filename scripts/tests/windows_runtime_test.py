#!/usr/bin/env python3
"""Offline tests for Windows VM gates, route scopes and fixture configuration."""
import base64
from contextlib import nullcontext
from copy import deepcopy
import hashlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import warnings
import zipfile
import unittest
from unittest.mock import MagicMock, Mock, call, patch

# The isolated interpreter omits the script directory from sys.path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_runtime as runtime
import wireguard_runtime as wg


class WindowsRuntimeTest(unittest.TestCase):
    def setUp(self):
        self.before = {
            'routes': ['3|0.0.0.0/0|10.0.0.1|20|10', '3|10.0.0.0/24|0.0.0.0|20|10'],
            'dns': ['3|2|10.0.0.2'], 'adapter': [], 'source': [], 'source6': [],
        }
        self.active = deepcopy(self.before)
        self.active['adapter'] = [17]
        self.active['source'] = [17]
        self.active['routes'].extend(['17|192.0.2.0/30|0.0.0.0|256|15', '17|fe80::/64|::|256|15'])
        self.active['dns'].append('17|2|')

    def test_main_push_guard_for_native_and_packaged_probes(self):
        for workflow, packaged in [('Windows runtime', False), ('Build', True)]:
            env = {
                'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted',
                'RUNNER_OS': 'Windows', 'RUNNER_ARCH': 'X64', 'GITHUB_EVENT_NAME': 'push',
                'GITHUB_REF': 'refs/heads/main', 'GITHUB_WORKFLOW': workflow,
            }
            with self.subTest(workflow=workflow), patch.dict(os.environ, env, clear=True), \
                    patch.object(runtime.sys, 'platform', 'win32'), \
                    patch.object(runtime.ctypes, 'windll', create=True) as win, \
                    patch.object(runtime, 'powershell', return_value=True) as ps:
                win.shell32.IsUserAnAdmin.return_value = True
                runtime.check_vm(from_package=packaged)
                ps.assert_called_once()
                for change in ({'GITHUB_REF': 'refs/heads/topic'},
                               {'GITHUB_REF': 'refs/tags/v1.0.0-alpha'},
                               {'GITHUB_EVENT_NAME': 'workflow_dispatch'},
                               {'GITHUB_EVENT_NAME': 'pull_request'}):
                    ps.reset_mock()
                    win.reset_mock()
                    with self.subTest(change=change), patch.dict(os.environ, change), \
                            self.assertRaisesRegex(RuntimeError, 'Refusing'):
                        runtime.check_vm(from_package=packaged)
                    win.shell32.IsUserAnAdmin.assert_not_called()
                    ps.assert_not_called()

    def test_self_hosted_refused_before_any_system_call(self):
        with patch.dict(os.environ, {
            'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'self-hosted',
            'RUNNER_OS': 'Windows', 'RUNNER_ARCH': 'X64', 'GITHUB_EVENT_NAME': 'push',
            'GITHUB_REF': 'refs/heads/main', 'GITHUB_WORKFLOW': 'Windows runtime',
        }, clear=True), patch.object(runtime.sys, 'platform', 'win32'), patch.object(runtime, 'powershell') as ps:
            with self.assertRaisesRegex(RuntimeError, 'Refusing'):
                runtime.check_vm()
            ps.assert_not_called()

    def test_packaged_probe_rejects_other_workflow_before_windows_calls(self):
        with patch.dict(os.environ, {
            'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted',
            'RUNNER_OS': 'Windows', 'RUNNER_ARCH': 'X64', 'GITHUB_EVENT_NAME': 'push',
            'GITHUB_REF': 'refs/heads/main', 'GITHUB_WORKFLOW': 'Windows runtime',
        }, clear=True), patch.object(runtime.sys, 'platform', 'win32'):
            with self.assertRaisesRegex(RuntimeError, 'Refusing'):
                runtime.check_vm(from_package=True)

    def test_stages_only_the_two_engines_after_verifying_archive(self):
        with tempfile.TemporaryDirectory() as directory:
            temp = Path(directory)
            archive = temp / 'velum-package/velum-windows-x64.zip'
            archive.parent.mkdir()
            with zipfile.ZipFile(archive, 'w') as package:
                package.writestr('bin/velumd.exe', b'daemon')
                package.writestr('bin/sing-box.exe', b'core')
                package.writestr('bin/other.dll', b'excluded')
                package.writestr('../outside.exe', b'excluded')
            check = archive.with_suffix('.zip.sha256')
            check.write_text('0' * 64 + '  ' + archive.name)
            with self.assertRaisesRegex(RuntimeError, 'checksum'):
                runtime.stage_packaged_engines(temp)
            dest = temp / 'velum-windows-runtime'
            self.assertFalse(dest.exists())
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            check.write_text(digest + '  ' + archive.name)
            self.assertEqual(runtime.stage_packaged_engines(temp), digest)
            self.assertEqual({p.name: p.read_bytes() for p in dest.iterdir()},
                             {'velumd.exe': b'daemon', 'sing-box.exe': b'core'})
            self.assertFalse((temp / 'outside.exe').exists())
            with self.assertRaises(FileExistsError):
                runtime.stage_packaged_engines(temp)

    def test_xhttp_only_accepts_a_verified_package_with_one_xray(self):
        with patch.object(runtime, 'check_vm') as check:
            with self.assertRaisesRegex(RuntimeError, 'packaged'):
                runtime.run('xhttp')
            check.assert_not_called()
        for count in (0, 1, 2):
            with self.subTest(count=count), tempfile.TemporaryDirectory() as directory:
                temp = Path(directory)
                archive = temp / 'velum-package/velum-windows-x64.zip'
                archive.parent.mkdir()
                with zipfile.ZipFile(archive, 'w') as package, warnings.catch_warnings():
                    warnings.filterwarnings('ignore', 'Duplicate name', UserWarning)
                    package.writestr('bin/velumd.exe', b'daemon')
                    package.writestr('bin/sing-box.exe', b'core')
                    for _ in range(count):
                        package.writestr('bin/xray.exe', b'xray')
                    package.writestr('xray.exe', b'wrong location')
                digest = hashlib.sha256(archive.read_bytes()).hexdigest()
                archive.with_suffix('.zip.sha256').write_text(digest + '  ' + archive.name)
                dest = temp / 'velum-windows-runtime'
                if count == 1:
                    self.assertEqual(runtime.stage_packaged_engines(temp, include_xray=True), digest)
                    self.assertEqual((dest / 'xray.exe').read_bytes(), b'xray')
                else:
                    with self.assertRaisesRegex(RuntimeError, 'Missing or duplicate'):
                        runtime.stage_packaged_engines(temp, include_xray=True)
                    self.assertFalse(dest.exists())

    def test_wireguard_requires_the_packaged_job_before_windows_calls(self):
        with patch.object(runtime, 'check_vm') as check, patch.dict(os.environ, {}, clear=True):
            with self.assertRaisesRegex(RuntimeError, 'packaged'):
                runtime.run('wireguard')
            with self.assertRaisesRegex(RuntimeError, 'ZIP runtime'):
                runtime.run('wireguard', from_package=True)
            check.assert_not_called()
        self.assertEqual(runtime.wireguard_helper().HOSTS, wg.HOSTS)

    def test_wireguard_endpoint_requires_local_unicast_evidence(self):
        row = dict(ip='10.0.0.4', index=3, bits=24, type='Unicast', state='Preferred', skip=False)
        routes = self.before['routes'] + ['3|10.0.0.4/32|0.0.0.0|256|10']
        self.assertEqual(wg.local_address([row], routes), row['ip'])
        for update in (dict(index=5), dict(type='Anycast'), dict(state='Duplicate'),
                       dict(skip=True), dict(bits=0)):
            with self.subTest(update=update), self.assertRaises(RuntimeError):
                wg.local_address([{**row, **update}], routes)
        for host in ('10.0.0.0', '10.0.0.255', '172.28.0.1', '127.0.0.1', '169.254.1.1',
                     '100.64.0.1', '192.0.2.1', '203.0.113.1', '224.0.0.1', '::1'):
            with self.subTest(host=host), self.assertRaises(RuntimeError):
                wg.local_address([dict(row, ip=host)], routes + [f'3|{host}/32|0.0.0.0|256|10'])
        for candidates, state in (([row, row], routes), ([row], routes[:-1]), ([row], routes[1:])):
            with self.assertRaises(RuntimeError):
                wg.local_address(candidates, state)

    def test_wireguard_one_userspace_peer_and_exact_loopback_origins(self):
        ports = [(31001, 31002), (31003, 31004)]
        config = wg.peer_config(31000, 'server', 'client', ports)
        endpoint, = config['endpoints']
        self.assertIs(endpoint['system'], False)
        self.assertEqual(endpoint['listen_port'], 31000)
        self.assertEqual(endpoint['peers'], [
            {'public_key': 'client', 'allowed_ips': ['192.0.2.2/32', '2001:db8:18::2/128']}])
        self.assertEqual(endpoint['address'], ['192.0.2.1/32', '2001:db8:18::1/128'])
        self.assertNotIn('inbounds', config)
        self.assertEqual(config['outbounds'], [{'type': 'direct', 'tag': 'fixture'}])
        rules = config['route']['rules']
        self.assertEqual(len(rules), 5)
        self.assertEqual(rules[-1], {'action': 'reject'})
        for i, rule in enumerate(rules[:-1]):
            host = '127.0.0.1' if i < 2 else '::1'
            self.assertEqual(rule['source_ip_cidr'], [endpoint['peers'][0]['allowed_ips'][i // 2]])
            self.assertEqual(rule['ip_cidr'], [endpoint['address'][i // 2], host + ('/32' if i < 2 else '/128')])
            self.assertEqual((rule['inbound'], rule['network'], rule['action'], rule['outbound']),
                             ('peer', ('tcp', 'udp')[i % 2], 'route', 'fixture'))
            self.assertEqual((rule['port'], rule['override_address'], rule['override_port'], rule['udp_connect']),
                             (31001 + i, host, 31001 + i, bool(i % 2)))
        text = wg.client_config('10.0.0.4:31000', 'client', 'server')
        self.assertIn('DNS=192.0.2.1\n', text)
        self.assertIn('AllowedIPs=192.0.2.1/32,2001:db8:18::1/128\n', text)

    def test_wireguard_key_generation_never_logs_output_or_places_keys_in_arguments(self):
        keys = [base64.b64encode(bytes([i]) * 32) for i in (1, 2)]
        valid = b'PrivateKey: ' + keys[0] + b'\r\nPublicKey: ' + keys[1] + b'\r\n'
        with patch.object(wg.subprocess, 'run', return_value=Mock(returncode=0, stdout=valid)) as run:
            self.assertEqual(wg.keypair('core'), tuple(x.decode() for x in keys))
            run.assert_called_once_with(['core', 'generate', 'wg-keypair'], stdout=wg.subprocess.PIPE,
                                        stderr=wg.subprocess.DEVNULL, timeout=10)
            for code, output in [(1, valid), (0, valid + b'junk'), (0, valid.splitlines()[0])]:
                run.return_value = Mock(returncode=code, stdout=output)
                with self.assertRaisesRegex(RuntimeError, '^WireGuard key generation failed$'):
                    wg.keypair('core')

    def test_wireguard_udp_association_refuses_remote_or_truncated_replies(self):
        stream = Mock()
        request = wg.socks_address('127.0.0.1', 30000)
        stream.recv.side_effect = [b'\x05', b'\x00', b'\x05\x00\x00\x01', b'\x7f\x00\x00\x01', b'\x80\x00']
        self.assertEqual(wg.socks_request(stream, 3, request), ('127.0.0.1', 32768))
        for response in ([b'\x05\x00', b'\x05\x00\x00\x01', b'\xc0\x00\x02\x01', b'\x80\x00'],
                         [b'\x05\x00', b'\x05\x00\x00\x01', b'\x7f\x00\x00\x01', b'\x00\x35'],
                         [b'\x05\x00', b'\x05\x00\x00\x03'], [b'\x05\x00', b'\x05\x01\x00\x01'],
                         [b'\x05\x00', b'\x05', b''], [b'\x05\xff']):
            stream.recv.side_effect = response
            with self.subTest(response=response), self.assertRaises(RuntimeError):
                wg.socks_request(stream, 3, request)

    def test_wireguard_each_flow_requires_both_directions_on_the_outer_socket(self):
        front = Mock(getsockname=lambda: ('10.0.0.4', 34000))
        back = Mock(getpeername=lambda: ('127.0.0.1', 34001))
        lab = wg.Fixture(front, back, Mock(poll=lambda: None), [(1, 2), (3, 4)], ('private', 'public'))

        def traffic(stream, peer, origin):
            lab.sent += 1
            if origin != missing:
                lab.received += 1

        with patch.object(wg, 'http_probe', traffic), patch.object(wg, 'udp_probe', traffic), \
                patch.object(wg.socket, 'create_connection'):
            missing = None
            self.assertEqual(lab.probe(32000), ['http4', 'udp4', 'http6', 'udp6'])
            for missing in range(1, 5):
                with self.subTest(origin=missing), self.assertRaisesRegex(RuntimeError, 'outer'):
                    lab.probe(32000)

    def test_wireguard_loss_requires_a_real_drop_and_a_silent_origin(self):
        front = Mock(getsockname=lambda: ('10.0.0.4', 34000))
        back = Mock(getpeername=lambda: ('127.0.0.1', 34001))
        lab = wg.Fixture(front, back, Mock(), [], ('private', 'public'))
        sender, origin = Mock(), Mock(getsockname=lambda: ('127.0.0.1', 30000))
        header = b'socks-header'

        short = False

        def send(packet):
            self.assertTrue(lab.paused.is_set())
            lab.stop.clear()

            def receive(size):
                lab.stop.set()
                return (b'keepalive' if short else packet), ('10.0.0.4', 34002)

            front.recvfrom.side_effect = receive
            with patch.object(wg.select, 'select', return_value=([front], [], [])):
                lab.relay()
            return len(packet)

        sender.send.side_effect = send
        with patch.object(wg.select, 'select', return_value=([], [], [])) as ready:
            with lab.interrupt_udp(sender, origin, header):
                self.assertFalse(lab.paused.is_set())
                self.assertEqual(lab.sent, 0)
                lab.sent += 1
                lab.received += 1
            back.send.assert_not_called()
            self.assertEqual(lab.udp_recovery, ['udp4'])
            with self.assertRaisesRegex(RuntimeError, 'after recovery'), lab.interrupt_udp(sender, origin, header):
                lab.sent += 1
            ready.return_value = ([origin], [], [])
            with self.assertRaisesRegex(RuntimeError, 'during loss'), lab.interrupt_udp(sender, origin, header):
                self.fail('Traffic reached origin during loss')
            self.assertFalse(lab.paused.is_set())
            self.assertEqual(lab.udp_recovery, ['udp4'])
            short = True
            with patch.object(wg, 'TIMEOUT', 0), \
                    self.assertRaisesRegex(RuntimeError, 'not dropped'), lab.interrupt_udp(sender, origin, header):
                self.fail('No evidence of a dropped packet')
            self.assertFalse(lab.paused.is_set())

    def test_wireguard_recovery_rejects_replayed_datagram_on_same_association(self):
        origin = Mock(getsockname=lambda: ('127.0.0.1', 30000))
        source = ('127.0.0.1', 31000)
        sender = MagicMock(getsockname=lambda: ('127.0.0.1', 32000))
        sender.send.side_effect = len
        origin.sendto.side_effect = lambda data, _: len(data)
        sender.recv.return_value = b'\x00\x00\x00' + wg.socks_address('192.0.2.1', 30000) + b'b' * 32
        interrupt = Mock(return_value=nullcontext())
        with patch.object(wg.socket, 'socket') as sock, \
                patch.object(wg, 'socks_request', return_value=('127.0.0.1', 33000)) as socks, \
                patch.object(wg.secrets, 'token_hex', side_effect=['a' * 32, 'b' * 32, 'c' * 32, 'd' * 32]):
            sock.return_value.__enter__.return_value = sender
            origin.recvfrom.side_effect = [(b'a' * 32, source), (b'c' * 32, source)]
            with self.assertRaisesRegex(RuntimeError, 'nonce mismatch'):
                wg.udp_probe(Mock(), '192.0.2.1', origin, interrupt=interrupt)
            socks.assert_called_once()
            interrupt.assert_called_once()
            self.assertEqual(sender.recv.call_count, 2)

    def test_wireguard_teardown_and_evidence_with_pinned_child(self):
        private, uri = 'sensitive-test-profile', 'wireguard://private'
        owner = Mock(pid=41, poll=lambda: None, wait=Mock(return_value=1))
        traffic = ['http4', 'udp4', 'http6', 'udp6']
        recovered = ['udp4', 'udp6']
        lab = Mock(config=private, uri=uri, authority='10.0.0.4:32000', sent=12, received=11)

        def probe(port, *, recover_udp):
            lab.udp_recovery = recovered if recover_udp else []
            return traffic

        lab.probe.side_effect = probe
        lab.server.poll.return_value = None
        lab.front.getpeername.return_value = ('10.0.0.4', 33000)
        sock = MagicMock()
        sock.__enter__.return_value.getsockname.return_value = ('127.0.0.1', 30000)

        def api(token, endpoint, payload):
            if endpoint == 'wireguard':
                self.assertEqual(payload, {'config': private})
                return {'endpoint': lab.authority}
            if endpoint == 'connect':
                self.assertEqual(payload, {'uri': uri, 'settings': {'mode': 'proxy', 'proxyPort': 30000}})
                return dict(state='running', mode='proxy', tunAllowed=False, engine='sing-box',
                            proxy='127.0.0.1:30000', activeProfile=hashlib.sha256(uri.encode()).hexdigest()[:16])
            self.assertEqual(endpoint, 'disconnect')
            return {'state': 'disconnected'}

        with tempfile.TemporaryDirectory() as folder, \
                patch.object(runtime, 'wireguard_helper', return_value=wg), \
                patch.object(runtime, 'proxy_daemon', return_value=nullcontext(('token', owner, {}))) as daemon, \
                patch.object(runtime, 'wireguard_address', return_value='10.0.0.4'), \
                patch.object(wg, 'fixture', side_effect=lambda *args: nullcontext(lab)) as fixture, \
                patch.object(runtime, 'wait_wireguard_peer'), patch.object(runtime, 'api', side_effect=api), \
                patch.object(runtime.socket, 'socket', return_value=sock), \
                patch.object(runtime, 'proxy_process', side_effect=lambda *args: nullcontext(lambda: 42)), \
                patch.object(runtime, 'snapshot', return_value=self.before) as snapshot, \
                patch.object(runtime, 'powershell') as pids:
            directory = Path(folder)
            private_dir = directory / 'velum-core-offline'
            private_dir.mkdir()
            checks = []
            pids.side_effect = [[42, 42], [], [42], []]
            sessions = runtime.test_wireguard('core', 'daemon', directory, self.before, checks)
            daemon.assert_called_once_with('core', 'daemon', directory, quiet=True)
            self.assertEqual(fixture.call_count, 2)
            owner.kill.assert_called_once()
            self.assertEqual(lab.probe.call_args_list, [call(30000, recover_udp=False), call(30000, recover_udp=True)])
            self.assertEqual(sessions, [dict(shutdown=case, traffic=traffic, child_stopped=True,
                                             udp_recovery=recovered if case == 'kill' else [],
                                             outer_sent=12, outer_received=11) for case in ('disconnect', 'kill')])
            for secret in (private, uri, lab.authority):
                self.assertNotIn(secret, json.dumps([checks, sessions]))
            pids.side_effect = [[42], [], [42], [43]]
            with self.assertRaisesRegex(RuntimeError, 'survived'):
                runtime.test_wireguard('core', 'daemon', directory, self.before, [])
            pids.side_effect = [[42], [], [42], []]
            snapshot.side_effect = [self.before] * 5 + [self.active]
            with self.assertRaisesRegex(RuntimeError, 'after WireGuard shutdown'):
                runtime.test_wireguard('core', 'daemon', directory, self.before, [])
            snapshot.side_effect = None
            pids.side_effect = [[42], []]
            recovered = ['udp4']
            with self.assertRaisesRegex(RuntimeError, 'Incomplete WireGuard UDP recovery'):
                runtime.test_wireguard('core', 'daemon', directory, self.before, [])
            pids.side_effect = [[43]]
            with self.assertRaisesRegex(RuntimeError, 'packaged child'):
                runtime.test_wireguard('core', 'daemon', directory, self.before, [])
            (private_dir / 'config.json').touch()
            with self.assertRaisesRegex(RuntimeError, 'startup files'):
                runtime.test_wireguard('core', 'daemon', directory, self.before, [])

    def test_socks_probe_uses_mixed_listener_and_exact_loopback_target(self):
        for body in (b'good', b'fake'):
            stream = MagicMock()
            stream.__enter__.return_value = stream
            stream.recv.side_effect = [b'\x05', b'\x00', b'\x05\x00\x00\x01', bytes(4), bytes(2)]
            stream.makefile.return_value = io.BytesIO(b'HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n' + body)
            with self.subTest(body=body), patch.object(runtime.socket, 'create_connection', return_value=stream) as dial:
                with nullcontext() if body == b'good' else self.assertRaisesRegex(RuntimeError, 'fixture response'):
                    runtime.socks_probe(31001, b'good')
                dial.assert_called_once_with(('127.0.0.1', 31001), timeout=8)
                greeting, connect, request = [item.args[0] for item in stream.sendall.call_args_list]
                self.assertEqual(greeting, b'\x05\x01\x00')
                self.assertEqual(connect, b'\x05\x01\x00\x01\x7f\x00\x00\x01' + runtime.TEST_PORT.to_bytes(2, 'big'))
                self.assertTrue(request.startswith(b'GET /socks5 HTTP/1.1\r\n'))

    def test_socks_fixture_requires_connect_and_distinguishes_http_body(self):
        with runtime.fixture(socks_nonce=b'socks') as (port, nonce):
            for tunnel, path, body, valid in [
                (True, '/socks5', b'socks', True), (True, '/proxy', nonce, True),
                (True, '/socks5', nonce, False), (False, '/socks5', b'socks', False),
            ]:
                client = runtime.http.client.HTTPConnection(runtime.LOOPBACK, port, timeout=3)
                if tunnel:
                    client.set_tunnel(runtime.LOOPBACK, runtime.TEST_PORT)
                if valid:
                    runtime.request_probe(client, path, body)
                else:
                    with self.assertRaisesRegex(RuntimeError, 'fixture response'):
                        runtime.request_probe(client, path, body)

    def test_proxy_rules_require_both_peer_and_live_first_match(self):
        uri = 'http://127.0.0.1:31002'
        running = dict(state='running', mode='proxy', tunAllowed=False,
                       activeProfile=hashlib.sha256(uri.encode()).hexdigest()[:16])
        proxy = dict(kind='port', action='proxy', count=1)
        direct = dict(kind='ip', action='direct', count=1)
        for body, entries, error in (
            (b'origin', [direct], None),
            (b'peer', [direct], 'Wrong routing peer'),
            (b'origin', [proxy], 'Unexpected live route'),
            (b'origin', [dict(direct, kind='final')], 'Unexpected live route'),
            (b'origin', [direct, proxy], 'Unexpected live route'),
        ):
            checks = []
            fixtures = [nullcontext((31001, b'origin')), nullcontext((31002, b'peer'))]
            stopped = dict(state='disconnected')
            replies = [running, dict(entries=[proxy]), stopped, running, dict(entries=entries), stopped]
            client = Mock()
            response = client.getresponse.return_value
            response.status = 200
            response.read.side_effect = [b'peer', body]
            with self.subTest(body=body, entries=entries), \
                    patch.object(runtime, 'fixture', side_effect=fixtures) as fixture, \
                    patch.object(runtime.socket, 'socket') as sock, \
                    patch.object(runtime, 'api', side_effect=replies) as api, \
                    patch.object(runtime, 'proxy_process', side_effect=lambda *args: nullcontext(Mock())), \
                    patch.object(runtime, 'check_disconnected') as disconnected, \
                    patch.object(runtime.http.client, 'HTTPConnection', return_value=client) as dial:
                available = sock.return_value.__enter__.return_value
                available.getsockname.return_value = ('127.0.0.1', 31003)
                with self.assertRaisesRegex(RuntimeError, error) if error else nullcontext():
                    runtime.test_proxy_rules('core', 'token', 'owner', checks)
                self.assertEqual(len(checks), 1 if error else 2)
                self.assertEqual(disconnected.call_count, len(checks))
                self.assertEqual(client.close.call_count, 2)
                self.assertEqual(fixture.call_args_list, [call(route_probe=True, tunnel_port=None),
                                                          call(route_probe=True, tunnel_port=31001)])
                self.assertEqual(dial.call_args_list, [call('127.0.0.1', 31003, timeout=8)] * 2)
                self.assertEqual(client.set_tunnel.call_args_list, [call('127.0.0.1', 31001)] * 2)
                self.assertEqual(client.request.call_args_list, [call('GET', '/route')] * 2)
                rules = [dict(type='port', value='31001', action='proxy'),
                         dict(type='ip', value='127.0.0.1', action='direct')]
                for index, ordered in ((0, rules), (3, rules[::-1])):
                    settings = dict(mode='proxy', proxyPort=31003, dns='https://127.0.0.1/dns-query',
                                    routeMode='rules', rules=ordered)
                    self.assertEqual(api.call_args_list[index], call('token', 'connect', dict(uri=uri, settings=settings)))
                if not error:
                    self.assertEqual([item.args[1] for item in api.call_args_list], ['connect', 'routes', 'disconnect'] * 2)

    def test_disconnect_requires_fresh_status_and_refused_listener(self):
        stopped = dict(state='disconnected', engineState='stopped', activeProfile='', tunAllowed=False)
        with patch.object(runtime, 'api') as api, patch.object(runtime.socket, 'create_connection') as dial:
            for change in (dict(state='running'), dict(engineState='running'), dict(activeProfile='old'),
                           dict(tunAllowed=True)):
                api.return_value = {**stopped, **change}
                with self.subTest(change=change), self.assertRaisesRegex(RuntimeError, 'Stale'):
                    runtime.check_disconnected('token', 31001)
            dial.assert_not_called()
            api.return_value = stopped
            with self.assertRaisesRegex(RuntimeError, 'still accepting'):
                runtime.check_disconnected('token', 31001)
            dial.side_effect = ConnectionRefusedError
            runtime.check_disconnected('token', 31001)
            api.assert_called_with('token', 'status')
            dial.assert_called_with(('127.0.0.1', 31001), timeout=3)

    def test_xhttp_server_only_forwards_to_the_loopback_origin(self):
        config = runtime.xhttp_config(45133, 45134, 'user')
        inbound, = config['inbounds']
        self.assertEqual((inbound['listen'], inbound['port']), ('127.0.0.1', 45133))
        self.assertEqual(inbound['streamSettings']['network'], 'xhttp')
        self.assertEqual(inbound['settings']['clients'], [{'id': 'user'}])
        deny, origin = config['outbounds']
        self.assertEqual(deny['protocol'], 'blackhole')
        self.assertEqual(origin['protocol'], 'freedom')
        rule, = config['routing']['rules']
        self.assertEqual(rule, {'type': 'field', 'network': 'tcp', 'ip': ['127.0.0.1/32'],
                                'port': '45134', 'outboundTag': origin['tag']})
        self.assertEqual(origin['settings']['finalRules'], [
            {'action': 'allow', 'network': 'tcp', 'ip': ['127.0.0.1/32'], 'port': '45134'}])

    def test_xhttp_proof_rejects_a_bypass_and_an_exited_server(self):
        server = Mock(pid=4096, poll=lambda: None)
        with patch.object(runtime, 'powershell', side_effect=[4096, 4097, 4096]):
            runtime.verify_xhttp_peer(server, 45133, 45134)
            with self.assertRaisesRegex(RuntimeError, 'origin'):
                runtime.verify_xhttp_peer(server, 45133, 45134)
            server.poll = lambda: 0
            with self.assertRaisesRegex(RuntimeError, 'origin'):
                runtime.verify_xhttp_peer(server, 45133, 45134)

    def test_xhttp_rejects_missing_children_and_port_conflicts(self):
        core = {'name': 'sing-box.exe', 'ports': [30100, 30101], 'addresses': [runtime.LOOPBACK] * 2}
        bridge = {'name': 'xray.exe', 'ports': [30102], 'addresses': [runtime.LOOPBACK]}
        runtime.check_engine_ports([core], 30100, False)
        runtime.check_engine_ports([bridge, core], 30100, True)
        for children in (
            [core], [bridge, bridge], [bridge, core, core],
            [core, dict(bridge, ports=[30100])], [core, dict(bridge, ports=[30101])],
            [dict(core, ports=[30100, 30100]), bridge], [dict(core, ports=[30101, 30103]), bridge],
            [core, dict(bridge, addresses=['0.0.0.0'])],
        ):
            with self.subTest(children=children), self.assertRaises(RuntimeError):
                runtime.check_engine_ports(children, 30100, True)

    def test_both_pinned_children_must_exit_and_the_handles_are_closed(self):
        with tempfile.TemporaryDirectory() as folder:
            core = Path(folder) / 'sing-box.exe'
            xray = Path(folder) / 'xray.exe'
            core.touch()
            xray.touch()
            children = [
                {'name': core.name, 'path': str(core), 'pid': 31, 'addresses': [runtime.LOOPBACK] * 2,
                 'ports': [30100, 30101]},
                {'name': xray.name, 'path': str(xray), 'pid': 32, 'addresses': [runtime.LOOPBACK],
                 'ports': [30102]},
            ]
            for stuck in (31, 32):
                with self.subTest(stuck=stuck), patch.object(runtime, 'powershell', return_value=children), \
                        patch.object(runtime.ctypes, 'windll', create=True) as dll:
                    kernel = dll.kernel32
                    kernel.OpenProcess.side_effect = lambda access, inherit, pid: pid
                    kernel.WaitForSingleObject.side_effect = lambda h, ms: 258 if ms == 0 or h.value == stuck else 0
                    with self.assertRaisesRegex(RuntimeError, 'survived shutdown'):
                        with runtime.proxy_process(Mock(pid=30), core, 30100, xray) as check_alive:
                            check_alive()
                    self.assertEqual({call.args[0].value for call in kernel.CloseHandle.call_args_list}, {31, 32})

    def test_clean_baseline_and_new_on_link_route(self):
        runtime.check_baseline(self.before)
        self.assertEqual(runtime.check_active(self.before, self.active), 17)

    def test_wintun_ipv4_dns_must_be_empty_even_while_route_is_pending(self):
        self.active['dns'][-1] = '17|2|192.0.2.2,10.0.0.2'
        for connected in (True, False):
            if not connected:
                self.active['routes'].pop(-2)
            with self.subTest(connected=connected), self.assertRaisesRegex(RuntimeError, 'Wintun IPv4 DNS'):
                runtime.check_active(self.before, self.active)

    def test_ipv4_probe_waits_for_dns_snapshot_and_allows_windows_ipv6_defaults(self):
        self.active['dns'].append('17|23|fec0:0:0:ffff::1%1,fec0:0:0:ffff::2%1,fec0:0:0:ffff::3%1')
        partial = deepcopy(self.active)
        partial['dns'].remove('17|2|')
        with patch.object(runtime, 'snapshot', side_effect=[partial, self.active]), \
                patch.object(runtime.time, 'sleep') as delay:
            self.assertEqual(runtime.wait_for_adapter(Mock(poll=lambda: None), self.before), 17)
            delay.assert_called_once_with(0.5)

    def test_missing_ipv4_dns_snapshot_times_out(self):
        self.active['dns'].remove('17|2|')
        with patch.object(runtime, 'snapshot', return_value=self.active), \
                patch.object(runtime.time, 'monotonic', side_effect=[0, 51]), \
                self.assertRaisesRegex(RuntimeError, 'Missing Wintun IPv4 DNS snapshot'):
            runtime.wait_for_adapter(Mock(poll=lambda: None), self.before)

    def test_foreign_dns_change_during_address_setup_fails_without_retry(self):
        self.before['dns'].append('170|23|2001:db8::1')
        self.active['dns'].append('170|23|2001:db8::1')
        partial = deepcopy(self.active)
        partial['source'] = []
        partial['dns'][-1] = '170|23|2001:db8::2'
        for adapter in ([], [17]):
            partial['adapter'] = adapter
            with self.subTest(adapter=adapter), \
                    patch.object(runtime, 'snapshot', side_effect=[partial, self.active]), \
                    patch.object(runtime.time, 'sleep') as delay:
                with self.assertRaisesRegex(RuntimeError, 'Existing dns changed'):
                    runtime.wait_for_adapter(Mock(poll=lambda: None), self.before)
                delay.assert_not_called()

    def test_overlapping_routes_are_rejected(self):
        for subnet in ('192.0.2.0/24', '192.0.2.2/32'):
            with self.subTest(subnet=subnet), self.assertRaisesRegex(RuntimeError, 'overlaps'):
                state = deepcopy(self.before)
                state['routes'].append(f'3|{subnet}|10.0.0.1|10|10')
                runtime.check_baseline(state)

    def test_default_routes_or_external_changes_fail_before_probing(self):
        for field, value in (
            ('routes', '17|0.0.0.0/0|192.0.2.2|10|10'),
            ('routes', '17|::/0|::|10|10'),
            ('routes', '17|128.0.0.0/1|192.0.2.2|10|10'),
            ('routes', '3|192.0.2.2/32|10.0.0.1|10|10'),
            ('dns', '3|2|10.0.0.4'),
        ):
            with self.subTest(field=field, value=value), self.assertRaises(RuntimeError):
                state = deepcopy(self.active)
                state[field].append(value)
                runtime.check_active(self.before, state)

    def test_no_fallback_to_default_interface(self):
        self.active['routes'].pop(-2)
        with self.assertRaisesRegex(RuntimeError, 'on-link'):
            runtime.check_active(self.before, self.active)

    def test_address_can_precede_connected_route_in_a_snapshot(self):
        partial = deepcopy(self.active)
        partial['routes'].pop(-2)
        with patch.object(runtime, 'snapshot', side_effect=[partial, self.active]), \
                patch.object(runtime.time, 'sleep') as delay:
            self.assertEqual(runtime.wait_for_adapter(Mock(poll=lambda: None), self.before), 17)
            delay.assert_called_once_with(0.5)

    def test_missing_route_times_out_but_wrong_scope_fails_immediately(self):
        partial = deepcopy(self.active)
        partial['routes'].pop(-2)
        child = Mock(poll=lambda: None)
        with patch.object(runtime, 'snapshot', return_value=partial), \
                patch.object(runtime.time, 'sleep') as delay:
            with patch.object(runtime.time, 'monotonic', side_effect=[0, 51]), \
                    self.assertRaisesRegex(RuntimeError, 'Missing on-link'):
                runtime.wait_for_adapter(child, self.before)
            partial['routes'].append('17|0.0.0.0/0|0.0.0.0|0|1')
            with self.assertRaisesRegex(RuntimeError, 'unexpected route'):
                runtime.wait_for_adapter(child, self.before)
            partial['routes'].pop()
            partial['dns'].append('3|2|192.0.2.2')
            with self.assertRaisesRegex(RuntimeError, 'Existing dns changed'):
                runtime.wait_for_adapter(child, self.before)
            delay.assert_not_called()

    def dual_state(self):
        state = deepcopy(self.active)
        state['source6'] = [17]
        state['routes'].append('17|2001:db8:19::/126|::|256|15')
        state['dns'].append('17|23|')
        return state

    def test_dual_stack_waits_for_both_addresses_routes_and_dns(self):
        state = self.dual_state()
        for field in ('source6', 'routes', 'dns'):
            partial = deepcopy(state)
            partial[field].pop()
            with self.subTest(field=field), patch.object(runtime, 'snapshot', side_effect=[partial, state]), \
                    patch.object(runtime.time, 'sleep') as delay:
                self.assertEqual(runtime.wait_for_adapter(Mock(poll=lambda: None), self.before, dual=True), 17)
                delay.assert_called_once_with(0.5)

    def test_windows_ipv6_default_dns_uses_address_identity_and_consistent_scope(self):
        state = self.dual_state()
        for suffix in ('', '%1', '%17'):
            servers = ','.join(f'FEC0:0000:0:FFFF::{n}{suffix}' for n in (1, 2, 3))
            state['dns'][-1] = '17|23|' + servers
            with self.subTest(suffix=suffix):
                self.assertEqual(runtime.check_active(self.before, state, dual=True), 17)

    def test_dual_stack_rejects_mixed_scopes_partial_duplicate_or_custom_defaults(self):
        first, second, third = (f'fec0:0:0:ffff::{n}%1' for n in (1, 2, 3))
        for value in (first, f'{first},{third},{second}', f'{first},{second},{second}',
                      f'{first},{second},fec0:0:0:ffff::3%2', f'{first},{second},{third},::1',
                      f'{first},{second},not-an-address', f'{first},{second},2001:db8::3%1',
                      'fec0:0:0:ffff::1%X,fec0:0:0:ffff::2%X,fec0:0:0:ffff::3%X'):
            state = self.dual_state()
            state['dns'][-1] = '17|23|' + value
            with self.subTest(value=value), self.assertRaisesRegex(RuntimeError, 'Wintun DNS'):
                runtime.check_active(self.before, state, dual=True)
        state = self.dual_state()
        state['dns'].append('17|23|')
        with self.assertRaisesRegex(RuntimeError, 'Wintun DNS'):
            runtime.check_active(self.before, state, dual=True)

    def test_dual_stack_rejects_peer_overrides_foreign_addresses_and_dns(self):
        for field, row in [('routes', '17|192.0.2.2/32|0.0.0.0|256|15'),
                           ('routes', '17|2001:db8:19::2/128|::|256|15'),
                           ('routes', '17|2001:db8:19::/126|fe80::1|256|15'),
                           ('routes', '17|::/1|::|256|15'), ('routes', '3|2001:db8:19::2/128|::|256|15'),
                           ('source6', 3), ('dns', '17|23|2001:db8:19::2')]:
            state = self.dual_state()
            state[field].append(row)
            with self.subTest(row=row), self.assertRaises(RuntimeError):
                runtime.check_active(self.before, state, dual=True)

    def test_ipv6_overlap_refuses_even_first_launch(self):
        for prefix in ('2001:db8::/32', '2001:db8:19::2/128'):
            state = deepcopy(self.before)
            state['routes'].append(f'3|{prefix}|::|10|10')
            with self.subTest(prefix=prefix), patch.object(runtime, 'wintun_http') as launch, \
                    self.assertRaisesRegex(RuntimeError, 'overlaps'):
                runtime.test_wintun(None, None, state, [])
            launch.assert_not_called()

    def test_restart_requires_restored_network(self):
        with patch.object(runtime, 'wintun_http') as http, patch.object(runtime, 'wintun_datagrams') as udp, \
                patch.object(runtime, 'snapshot', return_value=self.active) as snap, \
                patch.object(runtime.time, 'monotonic', side_effect=[0, 46, 50]):
            with self.assertRaisesRegex(RuntimeError, 'return to baseline'):
                runtime.test_wintun(None, None, self.before, [])
            http.assert_called_once()
            udp.assert_not_called()
            snap.return_value = self.before
            runtime.test_wintun(None, None, self.before, [])
            udp.assert_called_once()

    def test_datagram_rules_allow_only_local_udp_and_dns_for_exact_peers(self):
        config = runtime.datagram_config(4001, 4002, 4003)
        inbound, = config['inbounds']
        self.assertEqual(inbound['stack'], 'gvisor')
        self.assertEqual(inbound['address'], ['192.0.2.1/30', '2001:db8:19::1/126'])
        self.assertIs(inbound['auto_route'], False)
        self.assertIs(inbound['strict_route'], False)
        self.assertEqual(config['dns']['servers'], [{'type': 'udp', 'tag': 'fixture',
                                                     'server': '127.0.0.1', 'server_port': 4003}])
        udp4, udp6, dns, deny = config['route']['rules']
        peers = ['192.0.2.2/32', '2001:db8:19::2/128']
        for rule, peer, port in zip((udp4, udp6), peers, (4001, 4002)):
            self.assertEqual(rule, {'inbound': ['probe'], 'ip_cidr': [peer], 'network': 'udp',
                                    'port': 18080, 'action': 'route', 'outbound': 'local',
                                    'override_address': '127.0.0.1', 'override_port': port})
        self.assertEqual(dns, {'inbound': ['probe'], 'ip_cidr': peers, 'network': 'udp',
                               'port': 53, 'action': 'hijack-dns'})
        self.assertEqual(deny, {'action': 'reject'})

    def test_dns_exchange_requires_matching_question_and_restored_client_id(self):
        source = ('127.0.0.1', 35001)
        for ipv6, kind, address in [(False, 1, '192.0.2.2'), (True, 28, '2001:db8:19::2')]:
            query, replies = runtime.dns_packets(ipv6)
            self.assertEqual(query[-4:], runtime.struct.pack('!HH', kind, 1))
            self.assertTrue(replies[0].endswith(runtime.ipaddress.ip_address(address).packed))
            upstream_id = bytes(x ^ 255 for x in query[:2])
            upstream = upstream_id + query[2:]
            with self.subTest(ipv6=ipv6), patch.object(runtime, 'dns_packets', return_value=(query, replies)):
                client, server = Mock(), Mock()
                server.recvfrom.return_value = upstream, source
                client.recv.return_value = replies[1]
                runtime.datagram_exchange(client, server, ipv6=ipv6, dns=True)
                server.sendto.assert_called_once_with(upstream_id + replies[0][2:], source)
                for bad in (upstream_id + replies[0][2:], replies[0][:-1], query):
                    client.recv.return_value = bad
                    with self.assertRaisesRegex(RuntimeError, 'datagram response'):
                        runtime.datagram_exchange(client, server, ipv6=ipv6, dns=True)
                server.recvfrom.return_value = upstream[:-1], source
                with self.assertRaisesRegex(RuntimeError, 'DNS question'):
                    runtime.datagram_exchange(client, server, ipv6=ipv6, dns=True)

    def test_udp_rejects_echo_unexpected_sender_and_wrong_challenge(self):
        client, server = Mock(), Mock()
        query = b'Q' * 32
        with patch.object(runtime.secrets, 'token_bytes', side_effect=[query, b'A' * 32] * 3):
            client.recv.return_value = query
            for host, message, error in [('127.0.0.1', query, 'datagram response'),
                                         ('192.0.2.1', query, 'Non-loopback'),
                                         ('127.0.0.1', b'other', 'UDP challenge')]:
                server.recvfrom.return_value = message, (host, 35001)
                with self.subTest(error=error), self.assertRaisesRegex(RuntimeError, error):
                    runtime.datagram_exchange(client, server, ipv6=False, dns=False)
            server.sendto.assert_called_once_with(b'A' * 32, ('127.0.0.1', 35001))

    def test_dual_stack_pins_each_client_to_the_new_adapter(self):
        sockets = [MagicMock() for _ in range(7)]
        for n, sock in enumerate(sockets):
            sock.__enter__.return_value = sock
            sock.getsockname.return_value = ('127.0.0.1', 4000 + n)
        child = Mock(poll=lambda: None, returncode=0)
        with tempfile.TemporaryDirectory() as temp, patch.object(runtime.socket, 'socket', side_effect=sockets), \
                patch.object(runtime.subprocess, 'run'), patch.object(runtime, 'process', return_value=nullcontext(child)), \
                patch.object(runtime, 'snapshot', return_value=self.dual_state()), \
                patch.object(runtime, 'datagram_exchange') as exchange:
            runtime.wintun_datagrams('core', Path(temp), self.before, [])
        self.assertEqual(exchange.call_count, 4)
        for n, client in enumerate(sockets[3:]):
            ipv6, dns = n >= 2, n % 2 == 1
            if ipv6:
                client.setsockopt.assert_called_once_with(runtime.socket.IPPROTO_IPV6, 31, (17).to_bytes(4, sys.byteorder))
            else:
                client.setsockopt.assert_called_once_with(runtime.socket.IPPROTO_IP, 31, b'\0\0\0\x11')
            client.bind.assert_called_once_with(('2001:db8:19::1' if ipv6 else '192.0.2.1', 0))
            client.connect.assert_called_once_with(('2001:db8:19::2' if ipv6 else '192.0.2.2', 53 if dns else 18080))
            self.assertEqual(exchange.call_args_list[n], call(client, sockets[2 if dns else int(ipv6)],
                                                              ipv6=ipv6, dns=dns))
        for sock in sockets:
            sock.__exit__.assert_called_once()

    def test_failed_second_session_still_checks_final_cleanup_and_records_failure(self):
        with tempfile.TemporaryDirectory() as temp, patch.dict(os.environ, {'RUNNER_TEMP': temp, 'GITHUB_SHA': 'abc'}), \
                patch.object(runtime, 'check_vm'), patch.object(runtime.subprocess, 'check_output', return_value='1.12.12'), \
                patch.object(runtime, 'wintun_http'), patch.object(runtime.time, 'sleep'), \
                patch.object(runtime, 'wintun_datagrams', side_effect=RuntimeError('DNS failure')), \
                patch.object(runtime, 'snapshot', side_effect=[self.before, self.before, self.dual_state(), self.before]):
            engines = Path(temp) / 'velum-windows-runtime'
            engines.mkdir()
            for exe in ('sing-box.exe', 'velumd.exe'):
                (engines / exe).write_bytes(b'test')
            with patch('builtins.print'), self.assertRaisesRegex(RuntimeError, 'DNS failure'):
                runtime.run('wintun')
            report = json.loads((Path(temp) / 'velum-runtime-wintun.json').read_text())
            self.assertFalse(report['passed'])
            self.assertIn('final routes, DNS and test adapter match baseline', report['checks'])

    def test_fixture_redirects_only_to_loopback_then_rejects(self):
        config = runtime.tun_config(45239)
        inbound, = config['inbounds']
        self.assertEqual(inbound['address'], ['192.0.2.1/30'])
        self.assertIs(inbound['auto_route'], False)
        self.assertIs(inbound['strict_route'], False)
        redirect, deny = config['route']['rules']
        self.assertEqual(redirect['override_address'], '127.0.0.1')
        self.assertEqual(redirect['override_port'], 45239)
        self.assertEqual(deny, {'action': 'reject'})


if __name__ == '__main__':
    # Windows CI runs this file directly instead of using test discovery.
    from windows_wintun_shutdown_test import WintunShutdownTest

    unittest.main()
