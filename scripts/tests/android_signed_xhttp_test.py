"""Verify the signed XHTTP harness without an emulator, network or credentials."""
from argparse import Namespace
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'signed_xhttp', Path(__file__).resolve().parents[1] / 'test-android-signed-xhttp.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class SignedXhttpTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.peer = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'peer.json'
        self.witness = self.peer.with_name('peer.json.sni')
        # A startup probe is already present before the app starts.
        self.witness.write_bytes(b'+')
        self.data = {
            'xhttp': 'vless://00000000-0000-4000-8000-000000000001@10.0.2.2:19447'
                     '?security=reality&type=xhttp&sni=localhost&fp=chrome'
                     '&path=%2Fxhttp-test&mode=auto&pbk=' + 'A' * 43 + '&sid=01020304',
            'nonce': 'synthetic-response',
        }
        self.peer.write_text(json.dumps(self.data))
        self.args = Namespace(disposable=True, apk=Path('candidate.apk'), xhttp=self.peer)
        self.e = e = Mock()
        e.candidate.return_value = (self.args.apk, 19006)
        self.enterContext(patch.dict(lab.PREP, guard=e.guard))
        self.enterContext(patch.dict(lab.SIGNED, candidate=e.candidate))
        self.enterContext(patch.dict(lab.VPN['UPGRADE'], install=e.install))
        self.enterContext(patch.dict(lab.LAB, http=e.http))
        self.enterContext(patch.dict(lab.VPN, exercise=e.exercise))
        e.exercise.side_effect = lambda before, traffic, **kw: traffic(before)

    def test_official_cli_accepts_numbered_preview(self):
        args = lab.xhttp_parser().parse_args([
            '--disposable', '--previous', 'old.apk', '--apk', 'new.apk',
            '--official', '--preview', '9', '--hosted', '--xhttp', 'peer.json'])
        self.assertTrue(args.official)
        self.assertEqual(args.preview, 9)
        self.assertTrue(args.hosted)

    def test_import_passes_json_and_challenges_both_families(self):
        self.e.http.side_effect = lambda *a, **kw: self.witness.write_bytes(b'++')
        lab.run(self.args)
        self.assertEqual(self.e.mock_calls[:3], [
            call.guard(disposable_local=True), call.candidate(self.args),
            call.install(self.args.apk, 19006, replace=False),
        ])
        imported = json.loads(self.e.exercise.call_args.kwargs['data'])
        outbound, = imported[0]['outbounds']
        self.assertNotIn('packetEncoding', outbound['settings'])
        stream = outbound['streamSettings']
        self.assertEqual(stream['realitySettings']['serverName'], 'localhost')
        self.assertEqual(stream['xhttpSettings']['path'], '/xhttp-test')
        self.assertNotIn('extra', stream['xhttpSettings'])
        self.assertNotIn('sockopt', stream)
        self.assertEqual(self.e.http.call_args_list, [
            call(lab.LAB[family], b'synthetic-response', xhttp=True)
            for family in ('IPV4', 'IPV6')
        ])

    def test_full_https_fixture_keeps_bounded_transport_extensions(self):
        body, nonce = lab.fixture(self.peer, full_xray=True)
        outbound, = json.loads(body)[0]['outbounds']
        self.assertEqual(nonce, b'synthetic-response')
        self.assertEqual(outbound['settings']['packetEncoding'], 'xudp')
        stream = outbound['streamSettings']
        self.assertEqual(stream['realitySettings']['serverName'], 'localhost')
        self.assertEqual(stream['sockopt'], {'tcpKeepAliveIdle': 30, 'tcpKeepAliveInterval': 15})
        self.assertEqual(stream['xhttpSettings']['extra'], {
            'xPaddingBytes': '100-1000',
            'xmux': {'hKeepAlivePeriod': 25, 'maxConnections': 4, 'hMaxReusableSecs': '3600-7200'},
        })

    def test_old_or_unexpected_hello_cannot_prove_success(self):
        for result in (b'+', b'+-'):
            self.witness.write_bytes(b'+')
            self.e.http.side_effect = lambda *a, **kw: self.witness.write_bytes(result)
            with self.subTest(result=result), self.assertRaises(lab.LAB['Failure']):
                lab.run(self.args)

    def test_foreign_endpoint_rejected_before_install(self):
        self.data['xhttp'] = self.data['xhttp'].replace('10.0.2.2', '192.0.2.77')
        self.peer.write_text(json.dumps(self.data))
        with self.assertRaises(lab.LAB['Failure']):
            lab.run(self.args)
        self.e.install.assert_not_called()
        self.e.exercise.assert_not_called()

    def test_hosted_requires_official_before_guard(self):
        self.args.hosted = True
        with self.assertRaisesRegex(lab.LAB['Failure'], '--official'):
            lab.run(self.args)
        self.e.guard.assert_not_called()
        self.e.install.assert_not_called()

    def test_hosted_checks_ci_guard_and_handoff_uplinks(self):
        self.args.hosted = self.args.official = self.args.handoff = True
        self.args.ndk = Path('ndk')
        self.e.guard.return_value = {'WIFI': 1}
        with self.assertRaisesRegex(lab.LAB['Failure'], 'both uplinks'):
            lab.run(self.args)
        self.e.guard.assert_called_once_with(disposable_local=False)
        self.e.candidate.assert_not_called()
        self.e.install.assert_not_called()

    def test_refuses_unisolated_lab(self):
        self.e.guard.side_effect = lab.LAB['Failure']('No isolation')
        with self.assertRaises(lab.LAB['Failure']):
            lab.run(self.args)
        self.e.candidate.assert_not_called()
        self.e.install.assert_not_called()


if __name__ == '__main__':
    unittest.main()
