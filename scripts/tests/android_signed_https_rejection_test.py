"""Signed HTTPS rejection checks. In-memory TLS only, no sockets or ADB."""
from collections import Counter
from contextlib import nullcontext
import importlib.util
from io import BytesIO
import os
from pathlib import Path
import ssl
import tempfile
import threading
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'rejection', Path(__file__).resolve().parents[1] / 'test-android-signed-https-rejection.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


def fixture(name, port):
    server = lab.PROBE['ProbeServer'].__new__(lab.PROBE['ProbeServer'])
    server.lock = threading.Lock()
    server.events = Counter()
    server.accounts = {(b'lab', name.encode()): name}
    server.server_address = (lab.PROBE['HOST'], port)
    server.tls = Mock()
    return server


class WitnessTest(unittest.TestCase):
    def test_real_certificate_alert_from_an_untrusted_chain(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / 'certs'
            lab.PROBE['generate'](folder)
            client_in, server_in = ssl.MemoryBIO(), ssl.MemoryBIO()
            client = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT).wrap_bio(
                client_in, server_in, server_hostname='example.com')
            peer = lab.PROBE['tls_context'](folder).wrap_bio(server_in, client_in, server_side=True)
            with self.assertRaises(ssl.SSLWantReadError):
                client.do_handshake()
            with self.assertRaises(ssl.SSLWantReadError):
                peer.do_handshake()
            with self.assertRaises(ssl.SSLCertVerificationError) as error:
                client.do_handshake()
            self.assertEqual(error.exception.verify_code, 20)  # unable to get local issuer
            server = fixture(lab.FIRST, 31001)
            server.tls.wrap_socket.side_effect = lambda *a, **kw: peer.do_handshake()
            server.tls = lab.Witness(server)
            handler = object.__new__(lab.PROBE['ProbePeer'])
            handler.server, handler.connection = server, None
            request = (b'\x05\x01\x02\x01\x03lab\x0aUntrustedA'
                       b'\x05\x01\x00\x03\x0bexample.com\x01\xbb')
            for invalid in (request.replace(b'UntrustedA', b'UntrustedB'),
                            request.replace(b'example.com', b'example.net')):
                handler.rfile, handler.wfile = BytesIO(invalid), BytesIO()
                handler.probe()
                lab.expect(server, 0)
            handler.rfile, handler.wfile = BytesIO(request), BytesIO()
            with self.assertRaises(ssl.SSLError):
                handler.probe()
            lab.expect(server, 1)

    def test_go_bad_certificate_alert_but_no_other_failure_or_success_qualifies(self):
        for reason in ('SSLV3_ALERT_BAD_CERTIFICATE', 'TLSV1_UNRECOGNIZED_NAME', 'EOF', None):
            with self.subTest(reason=reason):
                server = fixture(lab.FIRST, 31001)
                if reason:
                    error = ssl.SSLError()
                    error.reason = reason
                    server.tls.wrap_socket.side_effect = error
                    with self.assertRaises(ssl.SSLError):
                        lab.Witness(server).wrap_socket(None, server_side=True)
                else:
                    lab.Witness(server).wrap_socket(None, server_side=True)
                if reason == 'SSLV3_ALERT_BAD_CERTIFICATE':
                    lab.expect(server, 1)
                else:
                    with self.assertRaises(Failure):
                        lab.expect(server, 1)
                server.record('head204')
                with self.assertRaises(Failure):
                    lab.expect(server, 1)


class ScenarioTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(patch.dict(os.environ, TMPDIR=tmp))
        self.args = lab.SIGNED['SIGNED']['signed_parser']('test').parse_args(
            ['--disposable', '--previous', 'alpha5.apk', '--preview', '8', '--apk', 'candidate.apk'])
        self.first = fixture(lab.FIRST, 31001)
        self.second = fixture(lab.SECOND, 31002)
        self.e = e = Mock()
        e.peer.side_effect = [nullcontext(self.first), nullcontext(self.second)]
        e.candidate.return_value = (self.args.apk, 19007)
        self.enterContext(patch.dict(vars(lab), local_peer=e.peer, shell=e.shell, ui=e.ui, tap=e.tap))
        self.enterContext(patch.dict(lab.PROBE, generate=e.generate))
        self.enterContext(patch.dict(lab.PREP, guard=e.guard, system_ui=e.system, confirm=e.confirm))
        self.enterContext(patch.dict(lab.SIGNED, candidate=e.candidate))
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.installed))
        self.enterContext(patch.dict(lab.LAB, expect_tunnels=e.tunnels))
        self.enterContext(patch.dict(lab.SUB, import_file=e.file, app_screens=e.screens))
        self.enterContext(patch.dict(lab.ROUTES, connection=e.connection))
        e.connection.return_value = (('123', 'tun0'), (1, 2))
        e.ui.side_effect = lambda name, *args, **kwargs: name
        e.tap.side_effect = self.tap
        self.frames = [
            [lab.FIRST, lab.STOP, lab.ACTIVE],
            [lab.FIRST, lab.STOP, lab.ACTIVE, 'HTTPS не прошёл · повторите проверку'],
            [lab.FIRST, lab.POWER, lab.OFF, 'HTTPS не прошёл · выбор не изменён'],
            [lab.FIRST, lab.POWER, lab.OFF],
        ]
        e.screens.side_effect = lambda **kw: [[{'content-desc': '\n'.join(self.frames.pop(0))}]]

    def tap(self, button):
        if button == lab.PROBE['CHECK']:
            self.first.record('certificate rejected')
        elif button == 'Проверить через серверы':
            self.first.record('certificate rejected')
            self.second.record('certificate rejected')

    def test_guards_and_candidate_check_precede_key_generation_and_install(self):
        self.args.disposable = False
        with self.assertRaises(Failure):
            lab.run(self.args)
        self.e.guard.assert_not_called()
        self.args.disposable = True
        self.e.guard.side_effect = Failure('outside')
        with self.assertRaisesRegex(Failure, 'outside'):
            lab.run(self.args)
        self.e.candidate.assert_not_called()
        self.e.guard.side_effect = None
        self.e.candidate.side_effect = Failure('signer')
        with self.assertRaisesRegex(Failure, 'signer'):
            lab.run(self.args)
        self.e.generate.assert_not_called()
        self.e.peer.assert_not_called()
        self.e.install.assert_not_called()

    def test_signed_candidate_active_then_idle_and_cold_start(self):
        lab.run(self.args)
        e = self.e
        e.guard.assert_called_once_with(disposable_local=True, active_ping=True)
        e.candidate.assert_called_once_with(self.args)
        e.install.assert_called_once_with(self.args.apk, 19007, replace=False)
        self.assertFalse(e.generate.call_args.args[0].parent.exists())
        self.assertEqual(e.file.call_args.kwargs['data'].splitlines(), [
            b'socks5://lab:UntrustedA@192.0.2.37:31001#UntrustedA',
            b'socks5://lab:UntrustedB@192.0.2.37:31002#UntrustedB'])
        self.assertEqual(e.shell.call_args_list, [
            call(lab.START, timeout=45), call('am force-stop app.velum'), call(lab.START, timeout=45)])
        self.assertEqual(e.tunnels.call_args_list, [call(0)] * 3)
        self.assertFalse(self.frames)

    def test_missing_tls_alert_fails_even_with_failure_message(self):
        self.e.tap.side_effect = None
        with self.assertRaisesRegex(Failure, 'certificate alerts'):
            lab.run(self.args)
        self.e.tunnels.assert_called_once_with(0)

    def test_unexpected_verified_status_fails_and_disconnects(self):
        self.frames[1].append(lab.PROBE['VERIFIED'])
        with self.assertRaisesRegex(Failure, 'verified'):
            lab.run(self.args)
        self.e.tunnels.assert_called_once_with(0)

    def test_replaced_vpn_is_not_continuity(self):
        self.e.connection.side_effect = [(('123', 'tun0'), (1, 2)), (('124', 'tun0'), (3, 4))]
        with self.assertRaisesRegex(Failure, 'VPN network'):
            lab.run(self.args)
        self.e.tunnels.assert_called_once_with(0)

    def test_idle_only_first_peer_checked(self):
        self.e.tap.side_effect = lambda button: self.first.record('certificate rejected') if button in (
            lab.PROBE['CHECK'], 'Проверить через серверы') else None
        with self.assertRaisesRegex(Failure, 'certificate alerts'):
            lab.run(self.args)

    def test_changed_selection_after_restart_fails(self):
        self.frames[-1][0] = lab.SECOND
        with self.assertRaisesRegex(Failure, 'Missing'):
            lab.run(self.args)


if __name__ == '__main__':
    unittest.main()
