"""Offline checks for the disposable Android Xray import scenario."""
from argparse import Namespace
import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'subscription_ui', Path(__file__).resolve().parents[1] / 'test-android-subscription-ui.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


def saved():
    rows = []
    for i in range(1, 189):
        group, transport = ('North', 'type=tcp&security=reality') if i % 2 else (
            'South', 'type=xhttp&security=tls')
        rows.append({'name': f'{group}{i:03}', 'id': str(i),
                     'uri': f'vless://fixture@192.0.2.1:443?{transport}&sni=front{i}.invalid'})
    return {'version': 2, 'selected': 187, 'profiles': rows}


class SubscriptionUITests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.shell = self.enterContext(patch.object(lab, 'shell'))
        self.guard = Mock()
        self.install = Mock()
        self.enterContext(patch.dict(lab.UPGRADE, guard=self.guard, install=self.install, version=lambda _: 42))
        self.args = Namespace(disposable=True, apk=Path(__file__))

    def test_two_groups_one_endpoint_distinct_sni(self):
        payload = lab.fixture()
        self.assertLess(len(payload), 1024 * 1024)
        rows = json.loads(payload)
        self.assertEqual(len(rows), 188)
        self.assertEqual(rows[0]['remarks'], 'North001')
        self.assertEqual(rows[-1]['remarks'], 'South188')
        for i, row in enumerate(rows, 1):
            outbound, = row['outbounds']
            endpoint, = outbound['settings']['vnext']
            self.assertEqual((endpoint['address'], endpoint['port']), ('192.0.2.1', 443))
            stream = outbound['streamSettings']
            security = 'reality' if i % 2 else 'tls'
            self.assertEqual(stream['security'], security)
            self.assertEqual(stream['network'], 'tcp' if i % 2 else 'xhttp')
            self.assertEqual(stream[security + 'Settings']['serverName'], f'front{i}.invalid')

    def test_requires_disposable_before_install(self):
        self.args.disposable = False
        with self.assertRaises(Failure):
            lab.run(self.args)
        self.install.assert_not_called()
        self.shell.assert_not_called()

    def test_detects_partial_import_wrong_sni_transport_or_selection(self):
        for change in (
            lambda s: s.update(selected=0),
            lambda s: s['profiles'].pop(),
            lambda s: s['profiles'][10].update(id='1'),
            lambda s: s['profiles'][-1].update(uri=s['profiles'][-3]['uri']),
            lambda s: s['profiles'][1].update(uri=s['profiles'][1]['uri'].replace('xhttp', 'tcp')),
            lambda s: s['profiles'][0].update(uri=s['profiles'][0]['uri'] + '&sni=other.invalid'),
        ):
            state = saved()
            change(state)
            self.shell.return_value = json.dumps(state)
            with self.assertRaises(Failure):
                lab.check_store(187)

    def test_picker_requires_downloads_title_in_documents_ui(self):
        for resource in ('com.android.documentsui:id/title', 'com.android.documentsui:id/summary'):
            target = {'resource-id': resource}
            with patch.object(lab, 'ui', side_effect=[{'text': 'Recent'}, 'drawer', 'root', target]) as ui, \
                    patch.object(lab, 'tap') as tap:
                if resource.endswith('title'):
                    lab.pick_file('sample.txt')
                    tap.assert_called_with(target)
                else:
                    with self.assertRaises(Failure):
                        lab.pick_file('sample.txt')
                    self.assertEqual(tap.call_args_list, [call('drawer'), call('root')])
                ui.assert_called_with('sample.txt', 'Downloads', 'Files in Downloads', unique=True,
                                      timeout=45, system=True, package='com.android.documentsui')

    def test_cleanup_on_failed_picker_and_no_overwrite_on_collision(self):
        self.shell.side_effect = Failure('collision')
        with self.assertRaisesRegex(Failure, 'collision'):
            lab.import_file()
        self.assertEqual(self.shell.call_count, 1)
        self.assertIn('set -C', self.shell.call_args.args[0])
        self.shell.reset_mock(side_effect=True)
        with patch.object(lab, 'tap'), patch.object(lab, 'ui'), \
                patch.object(lab, 'pick_file', side_effect=Failure('picker')), self.assertRaisesRegex(Failure, 'picker'):
            lab.import_file()
        self.guard.assert_called_once_with(installed=True)
        self.assertTrue(self.shell.call_args.args[0].startswith('rm -f /sdcard/Download/vl-'))

    def test_confirm_import_search_by_sni_and_persist_selection(self):
        state = saved()
        before = dict(state, selected=0)
        reads = iter([before, state])

        def shell(command, **kwargs):
            if command.startswith('run-as'):
                self.assertEqual(command, 'run-as app.velum cat no_backup/profiles.json')
                return json.dumps(next(reads))
            if command.startswith('uiautomator'):
                return (b'<node package="app.velum" class="android.widget.EditText" focused="true">'
                        b'<node package="other" class="android.widget.EditText"/>'
                        + '<node package="app.velum" content-desc="South188&#10;VLESS · XHTTP · TLS&#10;SNI · front188.invalid"/></node>'.encode())

        self.shell.side_effect = shell
        with patch.object(lab, 'ui', side_effect=lambda title, *a, **kw: title) as ui, \
                patch.object(lab, 'tap') as tap, patch.object(lab, 'pick_file'), \
                patch.dict(lab.LAB, control_center=lambda _: (120, 400)), patch('builtins.print'):
            lab.run(self.args)
        self.install.assert_called_once_with(self.args.apk.resolve(), 42, replace=False)
        self.assertEqual([c.kwargs['data'] for c in self.shell.call_args_list if 'data' in c.kwargs],
                         [lab.fixture()])
        self.assertTrue(all(len(c.args[0]) < 512 for c in self.shell.call_args_list))
        self.assertIn(call('input text front188.invalid && input keyevent ENTER'), self.shell.call_args_list)
        self.assertIn(call('Профилей 1 из 188'), ui.call_args_list)
        self.assertIn(call('Добавить сервер'), tap.call_args_list)
        self.assertEqual(tap.call_args.args[0].get('content-desc').splitlines()[0], 'South188')
        self.assertIsNone(next(reads, None))


if __name__ == '__main__':
    unittest.main()
