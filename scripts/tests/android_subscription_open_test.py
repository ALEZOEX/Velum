"""Offline checks for opening a provider's servers in disposable VelumLab."""
from argparse import Namespace
from contextlib import contextmanager
import gzip
import importlib.util
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'open_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-open.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class OpenTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch('builtins.print'))
        self.shell = self.enterContext(patch.object(lab, 'shell', return_value=b''))
        self.ui = self.enterContext(patch.object(lab, 'ui', side_effect=lambda name, *a, **k: name))
        self.search = {'focused': 'true'}
        self.control = self.enterContext(patch.object(
            lab, 'control', side_effect=lambda *lines: lines or self.search))
        self.tap = self.enterContext(patch.object(lab, 'tap'))
        self.saved = (list(range(188)), {'id': 'provider'})
        self.snapshot = self.enterContext(patch.object(lab, 'snapshot', return_value=self.saved))
        self.launch = Mock()
        self.enterContext(patch.dict(lab.UPGRADE, guard=Mock(), launch=self.launch))

    @contextmanager
    def provider(self, agent, *, steps):
        self.assertEqual(agent, 'Velum/0.2')
        (status, data, encoding), = steps
        self.assertEqual((status, encoding), (200, 'gzip'))
        rows = json.loads(gzip.decompress(data))
        self.assertEqual(len(rows), 188)
        self.assertEqual(rows[-1]['remarks'], 'South188')
        stream = rows[-1]['outbounds'][0]['streamSettings']
        self.assertEqual(stream['network'], 'xhttp')
        self.assertEqual(stream['tlsSettings']['serverName'], 'front188.invalid')
        self.server = SimpleNamespace(steps=steps, unexpected=False)
        yield self.server

    def simulate(self):
        self.enterContext(patch.dict(lab.HTTPS, install_lab=Mock(), local_provider=self.provider,
                                     import_url=lambda: self.server.steps.pop()))
        lab.run(Namespace(disposable=True))

    def test_requires_disposable(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(Namespace(disposable=False))
        self.shell.assert_not_called()

    def test_provider_button_scoped_search_and_automatic_return(self):
        self.simulate()
        details = ('South188', 'SNI · front188.invalid', 'VLESS · XHTTP · TLS')
        self.assertEqual(self.tap.call_args_list, [
            call('Подписки'), call('Серверы · 188'), call(self.search), call(details)])
        self.assertEqual(self.ui.call_args_list, [
            call('Подписки', 'North001', 'Подключить VPN', unique=True),
            call('Серверы · 188', 'VelumLab', unique=True),
            call('South188', 'Подключить VPN', unique=True)])
        self.assertEqual(self.control.call_args_list, [
            call('Профилей 188 из 188  ·  TCP-адресов 1'), call(), call(),
            call('Все серверы этой подписки'), call('Профилей 1 из 188  ·  TCP-адресов 1'),
            call(*details), call(*details), call(*details)])
        self.assertEqual(self.shell.call_args_list, [
            call('am start -W -n app.velum/.MainActivity', timeout=45),
            call('input text front188.invalid && input keyevent ENTER'),
            call('am force-stop app.velum'), call('pidof app.velum || true')])
        self.launch.assert_called_once_with('South188')
        self.assertEqual(self.snapshot.call_args_list, [
            call(0, 188), call(187, 188), call(187, 188)])

    def test_no_typing_without_search_focus(self):
        self.search['focused'] = 'false'
        with self.assertRaisesRegex(Failure, 'no focus'):
            self.simulate()
        self.shell.assert_called_once_with('am start -W -n app.velum/.MainActivity', timeout=45)

    def test_restart_must_preserve_profile_order(self):
        self.snapshot.side_effect = [self.saved, self.saved, (self.saved[0][::-1], self.saved[1])]
        with self.assertRaisesRegex(Failure, 'Restart changed'):
            self.simulate()

    def test_restart_must_not_refetch(self):
        self.launch.side_effect = lambda _: setattr(self.server, 'unexpected', True)
        with self.assertRaisesRegex(Failure, 'request sequence'):
            self.simulate()


if __name__ == '__main__':
    unittest.main()
