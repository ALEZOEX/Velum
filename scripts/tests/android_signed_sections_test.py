"""Offline checks for the signed two-section DocumentsUI probe."""
import base64
import json
from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock, call, patch


lab = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'test-android-signed-sections.py'))
probe = lab['PROBE']


class SignedSectionsTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No network')))

    def test_independent_padding_and_all_groups(self):
        first, rest = lab['fixture']().split(b'\r\n\r\n')
        for data, start, count in [(first, 1, 1), (rest, 2, 93)]:
            self.assertTrue(data.endswith(b'='))
            groups = json.loads(base64.b64decode(data, validate=True))
            self.assertEqual(len(groups), count)
            for i, group in enumerate(groups, start):
                self.assertEqual(group['remarks'], f'Group{i:03}')
                tcp, xhttp, direct = group['outbounds']
                self.assertEqual([tcp['tag'], xhttp['tag']], ['TCP', 'XHTTP'])
                self.assertEqual(tcp['streamSettings']['realitySettings']['serverName'], 'tcp.invalid')
                self.assertEqual(xhttp['streamSettings']['tlsSettings']['serverName'], 'xhttp.invalid')
                self.assertEqual(direct, {'tag': 'direct', 'protocol': 'freedom',
                                          'settings': {}, 'streamSettings': {}, 'mux': {}})

    def test_signed_flow_uses_encoded_file_and_preview(self):
        args = lab['SIGNED']['signed_parser']('test').parse_args(
            ['--disposable', '--previous', 'alpha5.apk', '--apk', 'candidate.apk'])
        e = Mock()
        e.candidate.return_value = (args.apk, 24000)
        e.shell.return_value = b''
        self.enterContext(patch('builtins.print'))
        self.enterContext(patch.dict(lab['GEO'], candidate=e.candidate))
        self.enterContext(patch.dict(probe['UPGRADE'], install=e.install, guard=e.guard, launch=e.launch))
        self.enterContext(patch.dict(lab['LAB'], control_center=lambda node: (100, 360)))
        # Patch only device boundaries, leaving the actual file and search helpers in place.
        for helper in (lab['run'], probe['SUB']['import_file'].func, lab['SIGNED']['choose']):
            self.enterContext(patch.dict(helper.__globals__, ui=e.ui, shell=e.shell, tap=e.tap,
                                         control=e.control, pick_file=e.pick))
        lab['run'](args)
        e.pick.assert_called_once()
        name, = e.pick.call_args.args
        timeline = iter(e.mock_calls)
        for expected in [
            call.candidate(args), call.install(args.apk, 24000, replace=False),
            call.shell(f'cat >> /sdcard/Download/{name}', data=lab['fixture']()), call.pick(name),
            call.ui('JSON Xray в Base64 · новых профилей — 188 из 188', timeout=60),
            call.shell('input text Group094%sxhttp.invalid && input keyevent ENTER'),
            call.ui('Профилей 1 из 188'),
            call.control('Group094 · XHTTP', 'SNI · xhttp.invalid', 'VLESS · XHTTP · TLS'),
            call.shell('am force-stop app.velum'), call.shell('pidof app.velum || true'),
            call.launch('Group094 · XHTTP'),
            call.shell('input text Group001%stcp.invalid && input keyevent ENTER'),
            call.ui('Профилей 1 из 188'),
            call.control('Group001 · TCP', 'SNI · tcp.invalid', 'VLESS · TCP · REALITY'),
            call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)


if __name__ == '__main__':
    unittest.main()
