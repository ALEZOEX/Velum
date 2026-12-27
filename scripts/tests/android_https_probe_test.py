"""Offline checks for the HTTPS lab. Unix socket pairs only, no ADB or IP listener."""
from collections import Counter
from contextlib import contextmanager
import importlib.util
import json
from io import BytesIO
from pathlib import Path
import socket
import ssl
import tempfile
import threading
import unittest
import zipfile
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'probe', Path(__file__).resolve().parents[1] / 'test-android-https-probe.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
TARGET = b'\x05\x01\x00\x03\x0bexample.com\x01\xbb'
HEAD = b'HEAD / HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n'


def fixture():
    server = lab.ProbeServer.__new__(lab.ProbeServer)
    server.accounts = {(b'lab', b'bad'): lab.BAD, (b'lab', b'yes'): lab.GOOD}
    server.lock = threading.Lock()
    server.events = Counter()
    server.server_address = (lab.HOST, 41000)
    return server


class PeerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.folder = Path(temp.name) / 'lab'
        lab.generate(cls.folder)

    def setUp(self):
        self.server = fixture()
        self.server.tls = lab.tls_context(self.folder)
        self.client = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        self.client.load_verify_locations(cafile=self.folder / 'ca.pem')

    @contextmanager
    def pair(self):
        left, right = socket.socketpair()
        left.settimeout(4)
        with left, right, patch.object(lab.peer, 'isolated', return_value=True):
            worker = threading.Thread(target=lab.ProbePeer, args=(right, (lab.HOST, 1234), self.server))
            worker.start()
            try:
                yield left
            finally:
                left.close()
                worker.join()

    def connect(self, sock, password=b'yes', target=TARGET, expected=0):
        with sock.makefile('rb') as stream:
            sock.sendall(b'\x05\x02\x00\x02')
            self.assertEqual(lab.peer.take(stream, 2), b'\x05\x02')
            sock.sendall(b'\x01\x03lab\x03' + password)
            result = lab.peer.take(stream, 2)
            if password == b'err':
                self.assertEqual(result, b'\x01\x01')
                return
            self.assertEqual(result, b'\x01\x00')
            sock.sendall(target)
            self.assertEqual(lab.peer.take(stream, 10)[:2], bytes([5, expected]))

    def test_only_the_disposable_overlay_gets_the_ca_and_rejection_marker(self):
        with tempfile.TemporaryDirectory() as temp:
            dest = Path(temp) / 'lab'
            overlay = lab.stage_overlay(dest, self.folder)
            target = dest / 'mobile/proxy_check_target.go'
            replacements = json.loads(overlay.read_text())['Replace']
            self.assertEqual(list(replacements), [str(target)])
            contents = Path(replacements[str(target)]).read_text()
            self.assertIn(lab.LAB_MARKER.decode(), contents)
            self.assertIn('BEGIN CERTIFICATE', contents)
            self.assertNotIn('PRIVATE KEY', contents)
            self.assertNotIn('SystemCertPool', contents)
            self.assertIn('return nil', target.read_text())
            self.assertNotIn('BEGIN CERTIFICATE', target.read_text())
            self.assertFalse((dest / 'app/android/app/src/main/jniLibs').exists())
            with self.assertRaises(FileExistsError):
                lab.stage_overlay(dest, self.folder)

    def test_require_disposable_namespace_and_embedded_lab_root_before_bind(self):
        with tempfile.TemporaryDirectory() as temp:
            apk = Path(temp) / 'fake.apk'
            with zipfile.ZipFile(apk, 'w') as archive:
                archive.writestr('lib/x86_64/libvelum.so', b'unmodified')
            args = Mock(disposable=False, apk=apk, cert_dir=self.folder)
            guard = Mock(side_effect=Failure('unsafe environment'))
            version = Mock(return_value=1)
            with patch.dict(lab.PREP, guard=guard), patch.dict(lab.UPGRADE, version=version), \
                    patch.object(lab, 'ProbeServer') as server:
                with self.assertRaisesRegex(Failure, 'disposable'):
                    lab.run(args)
                guard.assert_not_called()
                args.disposable = True
                with self.assertRaisesRegex(Failure, 'unsafe environment'):
                    lab.run(args)
                guard.assert_called_once_with(disposable_local=True, active_ping=True)
                version.assert_not_called()
                guard.side_effect = None
                with self.assertRaisesRegex(Failure, 'Missing ephemeral'):
                    lab.run(args)
                server.assert_not_called()

    def test_ephemeral_ca_and_real_authenticated_tls(self):
        self.assertEqual({p.name for p in self.folder.iterdir()}, {'cert.pem', 'key.pem', 'ca.pem'})
        with self.assertRaises(FileExistsError):
            lab.generate(self.folder)
        with self.pair() as sock:
            self.connect(sock)
            with self.client.wrap_socket(sock, server_hostname='example.com') as tls:
                tls.sendall(HEAD)
                with tls.makefile('rb') as stream:
                    self.assertEqual(stream.readline(), b'HTTP/1.1 204 No Content\r\n')
        self.server.expect(0, 1)

    def test_authentication_and_destination_refusal(self):
        with self.pair() as sock:
            sock.sendall(b'\x05\x01\x00')
            self.assertEqual(sock.recv(2), b'\x05\xff')
        with self.pair() as sock:
            self.connect(sock, b'err')
        for target in [TARGET[:-2] + b'\0P', TARGET.replace(b'.com', b'.net'),
                       b'\x05\x01\0\x01\x7f\0\0\x01\x01\xbb']:
            with self.pair() as sock:
                self.connect(sock, target=target, expected=2)
        self.server.expect(0, 0)
        with self.pair() as sock:
            self.connect(sock, b'bad', expected=2)
        self.server.expect(1, 0)

    def test_sni_and_host_required(self):
        self.client.check_hostname = False  # isolate the server's own SNI policy
        for name in ('example.net', None):
            with self.pair() as sock:
                self.connect(sock)
                with self.assertRaises(ssl.SSLError):
                    self.client.wrap_socket(sock, server_hostname=name)
        self.server.expect(0, 0)
        for request in [HEAD.replace(b'HEAD', b'GET'), HEAD.replace(b'.com', b'.net'),
                        HEAD.replace(b'Host:', b'Other:'), HEAD[:-2],
                        HEAD[:-2] + b'Host: example.com\r\n\r\n', HEAD.replace(b'/', b'/test')]:
            self.assertFalse(lab.valid_head(BytesIO(request)))


class AndroidTest(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('No ADB')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No listener')))
        self.server = fixture()
        self.enterContext(patch.dict(lab.SUB, app_screens=lambda **kwargs: self.frames))
        self.enterContext(patch.dict(lab.LAB, expect_tunnels=lambda count: None))
        self.enterContext(patch.dict(lab.UPGRADE, guard=lambda installed: None))
        self.tap = self.enterContext(patch.object(lab, 'tap'))
        self.enterContext(patch.object(lab, 'ui', side_effect=lambda name, *args, **kwargs: name))
        self.session = self.enterContext(patch.object(lab, 'session', return_value=('123', 'fixture')))
        self.row = self.server.profiles()[1]
        self.server.record('rejected')
        self.server.record('rejected')
        self.server.record('head204')
        self.frames = [self.card(lab.ACTIVE), self.card(lab.VERIFIED)]

    def card(self, state):
        return [{'content-desc': '\n'.join([lab.GOOD, lab.STOP, state])}]

    def test_full_sequence_compares_credentials_and_resets_verified(self):
        server = fixture()
        rows = server.profiles()
        state = {}
        frames = iter([
            [lab.BAD, lab.STOP, lab.ACTIVE],
            [lab.BAD, lab.STOP, lab.ACTIVE, lab.FAILED + ' · туннель работает'],
            [lab.GOOD, lab.POWER, lab.OFF, 'Выбран по HTTPS · 6 мс'],
            [lab.GOOD, lab.STOP, lab.ACTIVE],
            [lab.GOOD, lab.STOP, lab.VERIFIED],
            [lab.GOOD, lab.STOP, lab.ACTIVE],
        ])

        def shell(command, **kwargs):
            if 'data' in kwargs:
                state.update(json.loads(kwargs['data']))
                self.assertEqual(state['profiles'], rows)
            elif command.endswith('cat no_backup/profiles.json'):
                return json.dumps(state)

        def tap(button):
            if button == lab.CHECK:
                server.record('head204' if state['selected'] else 'rejected')
            if button == 'Проверить через серверы':
                server.record('head204')
                server.record('rejected')
                state['selected'] = 1

        self.tap.side_effect = tap
        self.session.side_effect = [('123', 'bad')] * 2 + [('124', 'ok')] * 2 + [('125', 'ok')]
        with patch.object(lab, 'shell', side_effect=shell), patch('builtins.print'), \
                patch.dict(lab.PREP, system_ui=Mock(), confirm=Mock()), \
                patch.dict(lab.SUB, app_screens=lambda **kw: [[{'text': '\n'.join(next(frames))}]]):
            lab.exercise(server)
        server.expect(2, 2)
        self.assertEqual(self.tap.call_args_list, [call(name) for name in (
            lab.POWER, lab.CHECK, lab.STOP, 'Автоподбор', 'Проверить через серверы',
            lab.POWER, lab.CHECK, lab.STOP, lab.POWER, lab.STOP)])

    def test_verified_requires_fresh_204_and_same_network(self):
        with self.assertRaisesRegex(Failure, 'SOCKS traffic'):
            lab.active(self.server, self.row)
        self.tap.side_effect = lambda name: self.server.record('head204') if name == lab.CHECK else None
        self.session.side_effect = [('123', 'fixture'), ('124', 'fixture')]
        with self.assertRaisesRegex(Failure, 'session changed'):
            lab.active(self.server, self.row)
        self.tap.assert_called_with(lab.STOP)

    def test_reconnect_rejects_stale_verification(self):
        self.frames.reverse()
        with self.assertRaisesRegex(Failure, 'Unexpected verified'):
            lab.active(self.server, self.row, reconnect=True)

    def test_outage_requires_new_uplink_live_vpn_new_request_and_unexpired_proof(self):
        wireless = {'MOBILE': '11', 'WIFI': '12', 'under': '[12]'}
        restored = {'WIFI': '13', 'under': '[13]'}
        before = ('123', 'fixture')
        for case in ('stale', 'same', 'expired', 'replaced', 'no-head', 'ok'):
            with self.subTest(case=case):
                server = fixture()
                for event in ('rejected', 'rejected', 'head204', 'head204'):
                    server.record(event)
                self.frames = [self.card(lab.VERIFIED)] if case == 'stale' else [
                    self.card(lab.ACTIVE), self.card(lab.VERIFIED)]
                self.session.return_value = ('124', 'fixture') if case == 'replaced' else before
                self.tap.side_effect = None if case == 'no-head' else lambda _: server.record('head204')
                links = Mock(side_effect=[wireless, {}, wireless if case == 'same' else restored])
                with patch.dict(lab.LAB, emulator=Mock(), uplinks=links), patch.object(lab, 'shell') as shell, \
                        patch.object(lab.time, 'monotonic', return_value=60 if case == 'expired' else 10), \
                        patch('builtins.print'):
                    if case == 'ok':
                        lab.prove_again_after_outage(server, self.row, before, 0)
                    else:
                        with self.assertRaises(Failure):
                            lab.prove_again_after_outage(server, self.row, before, 0)
                self.assertEqual(shell.call_args_list, [call(f'svc {cmd}') for cmd in (
                    'data disable', 'wifi disable', 'wifi enable', 'data enable')])

    def test_false_success_and_disconnected_failure_are_rejected(self):
        with self.assertRaisesRegex(Failure, 'Unexpected verified'):
            lab.home(lab.GOOD, lab.ACTIVE, detail=lab.FAILED)
        self.frames = [self.card(lab.ACTIVE), [{'text': lab.FAILED}]]
        with self.assertRaisesRegex(Failure, 'Missing'):
            lab.home(lab.GOOD, lab.ACTIVE, detail=lab.FAILED)


if __name__ == '__main__':
    unittest.main()
