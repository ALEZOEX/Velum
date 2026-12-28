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

    def check_empty(self, **options):
        events = Mock()
        events.ui.side_effect = lambda label, *args, **kwargs: label
        self.enterContext(patch.dict(probe['SUB'], ui=events.ui, tap=events.tap))
        self.enterContext(patch.dict(lab['LAB'], shell=events.shell))
        camera = dict(LAB=lab['LAB'], permission=events.permission, consent=events.consent,
                      screen=events.screen, SCAN='scan', FILE='file', ERROR='error')
        with patch('runpy.run_path', return_value=camera):
            lab['empty_imports'](**options)
        return events

    def test_default_only_opens_manual_controls(self):
        events = self.check_empty()
        pair = [call('Добавить сервер или подписку'), call('Добавить')]
        self.assertEqual(events.shell.call_args_list, [call('input keyevent BACK')] * 6)
        self.assertEqual(events.tap.call_args_list, pair + [call('Серверы')] + pair +
                         [call('Подписки')] + pair + [call('VPN')])
        events.permission.assert_not_called()

    def test_isolated_guest_paste_and_deny(self):
        events = self.check_empty(isolated_clipboard=True, deny_camera=True)
        self.assertEqual(events.tap.call_args_list.count(call('Вставить ссылку')), 3)
        self.assertEqual(sum(item.args[0] == 'В буфере обмена нет текста.'
                             for item in events.ui.call_args_list), 3)
        events.assert_has_calls([call.permission(False), call.tap('Сканировать QR-код'),
                                 call.consent(False), call.screen('scan', 'file', 'error'),
                                 call.permission(False)])
        self.assertEqual(events.tap.call_args_list[-1], call('VPN'))
        self.assertEqual(events.shell.call_args_list, [call('input keyevent BACK')] * 10)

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

    def test_nested_labels_only_move_group_identity_to_outbound_names(self):
        nested = lab['fixture'](nested_labels=True).split(b'\r\n\r\n')
        original = lab['fixture']().split(b'\r\n\r\n')
        for data, reference in zip(nested, original, strict=True):
            self.assertTrue(data.endswith(b'='))
            groups = json.loads(base64.b64decode(data, validate=True))
            for group in groups:
                self.assertEqual(group['remarks'], 'Lab')
                tcp, xhttp, direct = group['outbounds']
                self.assertEqual([tcp.pop('remarks'), xhttp.pop('remarks')], ['TCP', 'XHTTP'])
                group['remarks'] = tcp.pop('name')
                self.assertEqual(xhttp.pop('name'), group['remarks'])
            self.assertEqual(groups, json.loads(base64.b64decode(reference, validate=True)))

    def test_signed_flow_uses_encoded_file_and_preview(self):
        self.check_flow([], 'Group001 · TCP', 'Group094 · XHTTP')

    def test_nested_labels_survive_restart_and_both_sni_searches(self):
        self.check_flow(['--nested-labels', '--preview', '4'],
                        'Lab · TCP · Group001', 'Lab · XHTTP · Group094')

    def check_flow(self, flags, first, last):
        args = lab['section_parser']().parse_args(
            ['--disposable', '--previous', 'alpha5.apk', '--apk', 'candidate.apk', *flags])
        nested = '--nested-labels' in flags
        self.assertEqual(args.nested_labels, nested)
        code = lab['SIGNED']['CANDIDATES'][args.preview][1]
        e = Mock()
        e.candidate.return_value = (args.apk, code)
        e.shell.return_value = b''
        self.enterContext(patch('builtins.print'))
        self.enterContext(patch.dict(lab['GEO'], candidate=e.candidate))
        self.enterContext(patch.dict(probe['UPGRADE'], install=e.install, guard=e.guard, launch=e.launch))
        self.enterContext(patch.dict(lab['LAB'], control_center=lambda node: (100, 360)))
        # Patch only device boundaries, leaving the actual file and search helpers in place.
        for helper in (probe['run'], probe['SUB']['import_file'], lab['SIGNED']['choose']):
            self.enterContext(patch.dict(helper.__globals__, ui=e.ui, shell=e.shell, tap=e.tap,
                                         control=e.control, pick_file=e.pick))
        lab['run'](args)
        e.pick.assert_called_once()
        name, = e.pick.call_args.args
        timeline = iter(e.mock_calls)
        for expected in [
            call.candidate(args), call.install(args.apk, code, replace=False),
            call.shell(f'cat >> /sdcard/Download/{name}', data=lab['fixture'](nested_labels=nested)),
            call.pick(name),
            call.ui('JSON Xray в Base64 · новых профилей — 188 из 188', timeout=60),
            call.ui(first, 'Подключить VPN', unique=True, timeout=60),
            call.shell('input text Group094%sxhttp.invalid && input keyevent ENTER'),
            call.ui('Профилей 1 из 188'),
            call.control(last, 'SNI · xhttp.invalid', 'VLESS · XHTTP · TLS'),
            call.ui(last, 'Подключить VPN', unique=True),
            call.shell('am force-stop app.velum'), call.shell('pidof app.velum || true'),
            call.launch(last),
            call.shell('input text Group001%stcp.invalid && input keyevent ENTER'),
            call.ui('Профилей 1 из 188'),
            call.control(first, 'SNI · tcp.invalid', 'VLESS · TCP · REALITY'),
            call.ui(first, 'Подключить VPN', unique=True),
            call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)


if __name__ == '__main__':
    unittest.main()
