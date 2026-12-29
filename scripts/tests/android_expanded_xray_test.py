"""Offline checks for the two-supplier discovery and navigation lab."""
import base64
import hashlib
import importlib.util
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import call, patch
from urllib.parse import urlsplit


spec = importlib.util.spec_from_file_location(
    'expanded_lab', Path(__file__).resolve().parents[1] / 'test-android-expanded-xray.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class ExpandedTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.short, cls.full, cls.reordered = lab.responses()

    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch('builtins.print'))
        self.server = SimpleNamespace(steps=[], unexpected=False)

    def test_signed_response_keeps_nodes_and_exercises_scalar_selectors(self):
        title = 'VelumLab | Авто'
        source, *nodes = json.loads(self.full[1])
        payload = lab.signed_body(self.full, title)
        self.assertTrue(1024 ** 2 < len(payload) < 8 * 1024 ** 2)
        auto, *profiles = json.loads(payload)
        self.assertEqual(profiles, nodes)
        self.assertEqual(auto['outbounds'], source['outbounds'])
        self.assertEqual(auto['remarks'], title)
        self.assertEqual(auto['routing']['balancers'], [
            dict(tag='best', selector='own-,partner-', strategy=dict(type='leastping', settings={}))])
        self.assertEqual(auto['routing']['rules'], [
            dict(type='field', balancerTag='best', ruleTag=network, network=[network])
            for network in ('UDP', 'tcp')])

    def test_requires_disposable(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(SimpleNamespace(disposable=False))

    def test_ordinary_four_then_two_suppliers_and_two_manual_only(self):
        links = base64.b64decode(self.short[1], validate=True).decode().splitlines()
        self.assertEqual(len(links), 4)
        self.assertTrue(all(urlsplit(line).scheme == 'vless' for line in links))
        auto, *rows = json.loads(self.full[1])
        self.assertEqual(len(rows), 193)
        self.assertEqual(auto['routing']['balancers'], [
            dict(tag='best', selector=['own-', 'partner-'], strategy=dict(type='leastPing'))])
        self.assertEqual(len(auto['outbounds']), 191)
        for i, row in enumerate(rows, 1):
            proxy = row['outbounds'][0]
            stream = proxy['streamSettings']
            self.assertEqual(stream[stream['security'] + 'Settings']['serverName'], f'front{i}.invalid')
            self.assertEqual(proxy['settings'], rows[0]['outbounds'][0]['settings'])
            if i <= 191:
                prefix = 'own' if i <= 4 else 'partner'
                self.assertEqual(auto['outbounds'][i - 1], dict(proxy, tag=f'{prefix}-{i:03}'))
            if i <= 4:
                self.assertIn(f'sni=front{i}.invalid', links[i - 1])
                self.assertEqual(urlsplit(links[i - 1]).fragment, row['remarks'])
        self.assertEqual(json.loads(self.reordered[1]), [auto, *reversed(rows)])

    def test_body_headers_only_precede_the_four_original_links(self):
        code, wire, encoding = lab.preamble_response(self.short)
        self.assertEqual((code, encoding), (200, None))
        fields = base64.b64decode(wire, validate=True).decode().splitlines()
        self.assertEqual(fields[4:], base64.b64decode(self.short[1], validate=True).decode().splitlines())
        self.assertEqual(fields[0], '#profile-title: base64:VmVsdW1MYWI=')
        self.assertEqual(fields[1], '#profile-update-interval: 12')
        self.assertEqual(fields[2], '#subscription-userinfo: upload=1; download=2; total=100')
        self.assertEqual(base64.b64decode(fields[3].removeprefix('#announce: base64:'), validate=True).decode(),
                         lab.ANNOUNCEMENT)

    def test_wire_aliases_have_exactly_the_four_original_tls_identities(self):
        code, wire, header = lab.compact_aliases(self.short)
        self.assertEqual((code, header), (200, None))
        links = base64.b64decode(wire, validate=True).decode().splitlines()
        originals = base64.b64decode(self.short[1], validate=True).decode().splitlines()
        for i, key in enumerate(('serverName', 'peer', 'SNI', 'server_name')):
            self.assertIn(f'&{key}=front{i + 1}.invalid', links[i])
            restored = links[i].replace(f'&{key}=', '&sni=')
            self.assertEqual(restored.replace('&flow=&', '&'), originals[i])
        self.assertIn('&flow=&peer=', links[1])

    def saved(self):
        links = base64.b64decode(self.short[1]).decode().splitlines()
        rows = [dict(uri=line, id=i) for i, line in enumerate(links)]
        for i in range(5, 194):
            line = links[(i - 1) % 4].replace(f'front{(i - 1) % 4 + 1}.', f'front{i}.')
            rows.append(dict(uri=line, id=i))
        members = [hashlib.sha256(row['uri'].split('#')[0].encode()).hexdigest() for row in rows[:191]]
        return rows, dict(lastUpdated='old', fullXray=True, autoTransports=members)

    def test_rejects_wrong_auto_member_even_at_correct_count(self):
        rows, sub = self.saved()
        self.enterContext(patch.dict(lab.HTTPS, snapshot=lambda *_: (rows, sub)))
        lab.discovered(self.short)
        sub['autoTransports'][0] = hashlib.sha256(rows[191]['uri'].split('#')[0].encode()).hexdigest()
        with self.assertRaisesRegex(Failure, 'Auto group'):
            lab.discovered(self.short)

    def test_rejects_changed_credentials_outside_auto(self):
        rows, sub = self.saved()
        rows[-1]['uri'] = rows[-1]['uri'].replace('000001@', '000002@')
        self.enterContext(patch.dict(lab.HTTPS, snapshot=lambda *_: (rows, sub)))
        with self.assertRaisesRegex(Failure, 'shared credentials'):
            lab.discovered(self.short)

    def simulate(self, *, selection=1, stale=False, lost=False):
        rows, sub = self.saved()
        updated = dict(sub, lastUpdated='old' if stale else 'new')
        if lost:
            updated.pop('autoTransports')
        state = dict(version=2, selected=selection, profiles=rows[::-1], subscriptions=[updated])
        self.enterContext(patch.object(lab, 'shell', side_effect=lambda command, **kw:
                                      json.dumps(state) if command.startswith('run-as') else ''))
        self.enterContext(patch.object(lab, 'ui', side_effect=lambda name, *a, **kw: name))
        self.enterContext(patch.object(lab, 'screen', side_effect=lambda name, *a, **kw:
                                      'menu' if kw.get('menu') else name))
        self.enterContext(patch.object(lab, 'control', side_effect=lambda *a:
                                      a[0] if a else {'focused': 'true'}))

        def tap(name):
            if name == 'Проверить':
                self.assertEqual(self.server.steps.pop(), self.full)

        def refresh(*args):
            self.assertEqual(self.server.steps.pop(), self.reordered)

        self.enterContext(patch.object(lab, 'tap', side_effect=tap))
        self.enterContext(patch.dict(lab.HTTPS, snapshot=lambda *_: (rows, sub),
                                     import_url=lambda: None, home=lambda *_: None, refresh=refresh))
        self.enterContext(patch.dict(lab.UPGRADE, guard=lambda **kw: None, launch=lambda *_: None))
        self.enterContext(patch.dict(lab.X, label_lines=lambda line: [line],
                                     app_screens=lambda **kw: [['VelumLab', 'Серверы · 193', 'Обновить']]))
        lab.exercise(self.server, self.short, self.full, self.reordered)

    def test_back_returns_to_filtered_row_then_refresh_keeps_identity(self):
        self.simulate()
        self.assertEqual([c.args[0] for c in lab.tap.call_args_list if isinstance(c.args[0], str)],
                         ['North001', 'South190', 'Серверы', 'menu', 'Открыть подписку',
                          'Проверить ответ подписки', 'Проверить', 'South192', 'Серверы'])
        self.assertIn(call('input text front190.invalid && input keyevent ENTER'), lab.shell.call_args_list)
        self.assertIn(call('input text front192.invalid && input keyevent ENTER'), lab.shell.call_args_list)
        self.assertEqual(lab.shell.call_args_list.count(call('input keyevent BACK')), 2)
        self.assertIn(call(*lab.SUMMARY), lab.control.call_args_list)
        self.assertIn('С SNI — 193', lab.SUMMARY)
        self.assertEqual(lab.screen.call_args_list.count(
            call('Авто', 'Профилей 191 · VelumLab', 'Профилей 193  ·  TCP-адресов 1')), 2)

    def test_stale_selection_lost_auto_or_uncommitted_refresh_fails(self):
        for fault in [dict(selection=191), dict(lost=True), dict(stale=True)]:
            with self.subTest(fault=fault), self.assertRaisesRegex(Failure, 'Reordering|committed'):
                self.simulate(**fault)


if __name__ == '__main__':
    unittest.main()
