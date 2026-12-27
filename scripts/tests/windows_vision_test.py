"""Offline Windows Vision checks. No sockets, executables or Windows calls."""
import hashlib
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import nullcontext, redirect_stdout
from pathlib import Path
from unittest.mock import MagicMock, Mock, patch
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_vision as vision
from windows_vision import LOOPBACK, runtime

PAIR = 'PrivateKey: ' + 'A' * 43 + '\nPublicKey: ' + 'B' * 43 + '\n'
PEM = ('-----BEGIN PRIVATE KEY-----\nfixture\n-----END PRIVATE KEY-----\n\n'
       '-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----\n\n')


class VisionTest(unittest.TestCase):
    def test_only_packaged_build_job(self):
        with patch.dict(os.environ, {}, clear=True), patch.object(runtime, 'check_vm') as guard, \
                patch.object(runtime, 'stage_packaged_engines') as stage:
            with self.assertRaisesRegex(RuntimeError, 'ZIP runtime'):
                vision.run()
            guard.assert_not_called()
            os.environ['GITHUB_JOB'] = 'windows-package-runtime'
            guard.side_effect = RuntimeError('refused')
            with self.assertRaisesRegex(RuntimeError, 'refused'):
                vision.run()
            guard.assert_called_once_with(from_package=True)
            stage.assert_not_called()

    def test_peer_and_profile(self):
        with patch.object(vision.subprocess, 'check_output', side_effect=[PAIR, PEM]) as gen:
            uri, cfg = vision.peer_config('core', 8100, 8101, 8102, 8103, 8104)
        self.assertEqual([c.args[0] for c in gen.call_args_list],
                         [['core', 'generate', 'reality-keypair'], ['core', 'generate', 'tls-keypair', 'localhost']])
        url = urlsplit(uri)
        self.assertEqual((url.scheme, url.hostname, url.port), ('vless', LOOPBACK, 8100))
        handshake, inbound = cfg['inbounds']
        self.assertEqual([i['listen'] for i in cfg['inbounds']], [LOOPBACK] * 2)
        self.assertEqual((handshake['listen_port'], inbound['listen_port']), (8101, 8100))
        self.assertEqual(handshake['tls']['key'] + handshake['tls']['certificate'], PEM)
        self.assertEqual(inbound['users'], [{'uuid': url.username, 'flow': 'xtls-rprx-vision'}])
        reality = inbound['tls']['reality']
        self.assertEqual(reality['handshake'], {'server': LOOPBACK, 'server_port': 8101})
        self.assertEqual(reality['private_key'], 'A' * 43)
        self.assertEqual(parse_qs(url.query), {'security': ['reality'], 'type': ['tcp'], 'sni': ['localhost'],
                                               'pbk': ['B' * 43], 'sid': reality['short_id'],
                                               'flow': ['xtls-rprx-vision']})
        tcp, udp, deny = cfg['route']['rules']
        self.assertEqual(deny, {'action': 'reject'})
        for rule, network, ports in [(tcp, 'tcp', [8102]), (udp, 'udp', [8103, 8104])]:
            self.assertEqual(rule, {'inbound': 'vision', 'network': network, 'ip_cidr': ['127.0.0.1/32'],
                                    'port': ports, 'action': 'route', 'outbound': 'origin',
                                    'udp_connect': network == 'udp'})

    def test_bad_keys_are_not_echoed(self):
        for outputs in [['private-value'], [PAIR, 'private-value']]:
            with patch.object(vision.subprocess, 'check_output', side_effect=outputs), \
                    self.assertRaisesRegex(RuntimeError, 'format') as error:
                vision.peer_config('core', 1, 2, 3, 4, 5)
            self.assertNotIn('private-value', str(error.exception))

    def test_unexpected_peer_listener(self):
        peer = Mock(pid=22)
        peer.poll.return_value = None
        with patch.object(runtime, 'powershell', return_value=['127.0.0.1:8000', '0.0.0.0:8001']), \
                self.assertRaisesRegex(RuntimeError, 'listeners'):
            vision.wait_peer(peer, 8000, 8001)

    def test_bypass_ambiguous_path_and_exited_peer(self):
        peer = Mock(pid=22)
        peer.poll.return_value = None
        for target in [None, 8443]:
            with patch.object(runtime, 'powershell') as ps:
                ps.return_value = {'outer': [11], 'origin': [22]}
                vision.check_path(lambda: 11, peer, 8000, (LOOPBACK, 9001), target)
                self.assertIn('-RemotePort 8000', ps.call_args.args[0])
                self.assertIn('-RemotePort 8443' if target else 'Get-NetUDPEndpoint', ps.call_args.args[0])
                for outer, origin in [([], [22]), ([11], [11]), ([11, 33], [22]), ([11], [22, 33])]:
                    ps.return_value = {'outer': outer, 'origin': origin}
                    with self.assertRaisesRegex(RuntimeError, 'owner'):
                        vision.check_path(lambda: 11, peer, 8000, (LOOPBACK, 9001), target)
        peer.poll.return_value = 0
        with self.assertRaisesRegex(RuntimeError, 'Lost'):
            vision.check_path(lambda: 11, peer, 8000, (LOOPBACK, 9001))

    def test_tcp_nonce_requires_both_directions(self):
        def exercise(fault):
            stream, origin, conn, verify = Mock(), Mock(), MagicMock(), Mock()
            origin.getsockname.return_value = (LOOPBACK, 8500)
            source = (LOOPBACK, 8501)
            origin.accept.return_value = conn, source

            def receive(sender, direction, size):
                data = sender.sendall.call_args.args[0]
                self.assertEqual(len(data), size)
                return b'!' * size if direction == fault else data

            conn.recv.side_effect = lambda size: receive(stream, 'request', size)
            stream.recv.side_effect = lambda size: receive(conn, 'reply', size)
            with self.subTest(fault=fault), patch.object(vision, 'socks_request') as socks:
                if fault == 'none':
                    vision.tcp_probe(stream, origin, verify)
                    socks.assert_called_once_with(stream, 1, vision.socks_address(LOOPBACK, 8500))
                    verify.assert_called_once_with(source, 8500)
                else:
                    with self.assertRaisesRegex(RuntimeError, 'Unexpected Vision TCP'):
                        vision.tcp_probe(stream, origin, verify)
                    if fault == 'request':
                        verify.assert_not_called()
                        conn.sendall.assert_not_called()

        for fault in ['none', 'request', 'reply']:
            exercise(fault)

    def exchange(self, dns, *, wrong_query=False, wrong_reply=False):
        origin, verify = Mock(), Mock()
        origin.getsockname.return_value = (LOOPBACK, 8001)
        source = (LOOPBACK, 8123)
        query, replies = runtime.dns_packets(False)
        header = b'\x00' * 3 + vision.socks_address(LOOPBACK, 8002 if dns else 8001)
        with patch.object(vision.socket, 'socket') as sock, patch.object(vision, 'socks_request'), \
                patch.object(runtime, 'dns_packets', return_value=(query, replies)):
            sender = sock.return_value.__enter__.return_value
            sender.send.side_effect = len
            sender.getsockname.return_value = (LOOPBACK, 8132)

            def receive(_):
                request = sender.send.call_args.args[0]
                self.assertTrue(request.startswith(header))
                packet = request[len(header):]
                if dns:
                    self.assertEqual(packet, query)
                    packet = b'ab' + packet[2:]
                return (packet + b'!' if wrong_query else packet), source

            def respond(data, address):
                sent = len(data)
                self.assertEqual(address, source)
                if dns:
                    self.assertEqual(data, b'ab' + replies[0][2:])
                    data = replies[1]
                sender.recv.return_value = (b'bad' if wrong_reply else header) + data
                return sent

            origin.recvfrom.side_effect = receive
            origin.sendto.side_effect = respond
            vision.udp_probe(Mock(), origin, verify, dns_target=8002 if dns else None)
            verify.assert_called_once_with(source)

    def test_udp_dns_transaction_id_and_socks_address(self):
        for dns in [False, True]:
            self.exchange(dns)
            for change in [{'wrong_query': True}, {'wrong_reply': True}]:
                with self.subTest(dns=dns, change=change), self.assertRaisesRegex(RuntimeError, 'Unexpected'):
                    self.exchange(dns, **change)

    def test_proxy_only_session_and_dns_bypass(self):
        for bypass in (False, True):
            sockets = [Mock() for _ in range(7)]
            for index, sock in enumerate(sockets):
                sock.getsockname.return_value = (LOOPBACK, 8100 + index)
            if not bypass:
                sockets[3].recvfrom.side_effect = BlockingIOError
            owner, peer = Mock(), Mock()
            owner.poll.return_value = peer.poll.return_value = None
            checks = []
            status = {'state': 'running', 'mode': 'proxy', 'tunAllowed': False,
                      'engine': 'sing-box', 'proxy': '127.0.0.1:8106',
                      'activeProfile': hashlib.sha256(b'uri').hexdigest()[:16]}
            with (
                self.subTest(bypass=bypass),
                patch.object(vision, 'bind', side_effect=sockets),
                patch.object(vision, 'peer_config', return_value=('uri', {'secret': 'fixture'})),
                patch.object(vision, 'wait_peer'),
                patch.object(runtime, 'process', return_value=nullcontext(peer)) as process,
                patch.object(runtime, 'proxy_daemon', return_value=nullcontext(('token', owner, {}))),
                patch.object(runtime, 'proxy_process', return_value=nullcontext(Mock())),
                patch.object(runtime, 'api', side_effect=[status, {'state': 'disconnected'}]) as api,
                patch.object(runtime, 'snapshot', return_value='before'),
                patch.object(runtime, 'check_disconnected') as disconnected,
                patch.object(vision.socket, 'create_connection'),
                patch.object(vision, 'tcp_probe') as tcp,
                patch.object(vision, 'udp_probe') as udp,
                self.assertRaisesRegex(RuntimeError, 'DNS bypassed') if bypass else nullcontext(),
            ):
                vision.session('core', 'daemon', 'dir', 'before', checks)
            process.assert_called_once_with(['core', 'run', '-c', 'stdin'], 'dir', quiet=True,
                                            config={'secret': 'fixture'})
            self.assertEqual(api.call_args_list[0].args, ('token', 'connect', {'uri': 'uri', 'settings': {
                'mode': 'proxy', 'proxyPort': 8106, 'dns': 'udp://127.0.0.1:8102',
                'directDns': 'udp://127.0.0.1:8103'}}))
            self.assertEqual(api.call_args.args, ('token', 'disconnect', {}))
            disconnected.assert_called_once_with('token', 8106)
            self.assertIs(tcp.call_args.args[1], sockets[0])
            self.assertEqual([c.args[1] for c in udp.call_args_list], sockets[1:3])
            self.assertEqual([c.kwargs['dns_target'] for c in udp.call_args_list], [None, 8103])
            self.assertEqual(len(checks), 3 if bypass else 4)

    def test_failure_checks_baseline_and_writes_only_safe_evidence(self):
        with tempfile.TemporaryDirectory() as temp, patch.dict(os.environ, {
            'RUNNER_TEMP': temp, 'GITHUB_JOB': 'windows-package-runtime', 'GITHUB_SHA': 'commit',
        }), patch.object(runtime, 'check_vm'), patch.object(runtime, 'stage_packaged_engines', return_value='digest'), \
                patch.object(vision.subprocess, 'check_output', return_value='1.12.12\n'), \
                patch.object(runtime, 'snapshot', return_value='before'), patch.object(runtime, 'check_baseline'), \
                patch.object(runtime, 'wait_for_baseline') as restore, \
                patch.object(vision, 'session', side_effect=RuntimeError('sensitive-token')), \
                redirect_stdout(io.StringIO()) as output:
            folder = Path(temp, 'velum-windows-runtime')
            folder.mkdir()
            for exe in ['sing-box.exe', 'velumd.exe']:
                (folder / exe).write_bytes(b'fake')
            with self.assertRaisesRegex(RuntimeError, 'sensitive-token'):
                vision.run()
            restore.assert_called_once_with('before')
            result = Path(temp, 'velum-runtime-vision.json').read_text(encoding='utf-8')
            self.assertFalse(json.loads(result)['passed'])
            self.assertNotIn('sensitive-token', result + output.getvalue())


if __name__ == '__main__':
    unittest.main()
