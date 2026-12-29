"""Offline checks for ordinary discovery, persistent selection and live witnesses."""
import base64
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'expanded_live', Path(__file__).resolve().parents[1] / 'test-android-expanded-live.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class ExpandedLiveTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.path = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'peer'
        uri = ('vless://00000000-0000-4000-8000-000000000001@10.0.2.2:19447'
               '?security=reality&type=xhttp&sni=localhost&fp=chrome'
               '&path=%2Fxhttp-test&mode=auto&pbk=' + 'A' * 43 + '&sid=01020304')
        self.path.write_text(json.dumps(dict(xhttp=uri, nonce='synthetic')))
        self.path.with_suffix('.routes').write_bytes(b'')
        self.path.with_suffix('.sni').write_bytes(b'+')
        data, nonce = lab.PEER['fixture'](self.path, full_xray=True)
        self.peer = lab.PEER['Handoff'](self.path, nonce)
        self.short, self.full, self.reordered = lab.responses(data)
        links = base64.b64decode(self.short[1], validate=True).decode().splitlines()
        profiles = []
        for i in range(193):
            link = links[i % 4].replace(f'front{i%4+1}.', f'front{i+1}.')
            profiles.append(dict(uri=link, id=str(i), subscriptionId='one'))
        profiles[189].update(name='VelumLab', uri=uri + '&packetEncoding=xudp&tcpKeepAliveIdle=30'
                             '&tcpKeepAliveInterval=15&xPaddingBytes=100-1000&xmuxHKeepAlivePeriod=25'
                             '&xmuxHMaxReusableSecs=3600-7200&xmuxMaxConnections=4')
        members = [hashlib.sha256(p['uri'].split('#')[0].encode()).hexdigest() for p in profiles[:191]]
        self.sub = dict(id='one', lastUpdated='old', title='VelumLab', url=lab.HTTPS['URL'],
                        autoTransports=members, autoTitle='VelumLab | Авто',
                        userAgent=lab.HTTPS['DEFAULT_AGENT'],
                        importFormat='xray', fullXray=True, error='')
        self.initial = dict(version=2, profiles=profiles, subscriptions=[self.sub], selected=0,
                            settings=dict(routeMode='global', rules=[]))
        self.selected = dict(self.initial, selected=189)
        self.updated = dict(self.initial, selected=3, profiles=profiles[::-1],
                            subscriptions=[dict(self.sub, lastUpdated='new')])

    def test_guards_before_install_or_peer(self):
        args = SimpleNamespace(disposable=False, hosted=False)
        with patch.dict(lab.PREP, guard=Mock(side_effect=Failure('isolated'))):
            with self.assertRaisesRegex(Failure, 'disposable'):
                lab.run(args)
            lab.PREP['guard'].assert_not_called()
            args.disposable = True
            with self.assertRaisesRegex(Failure, 'isolated'):
                lab.run(args)
            lab.PREP['guard'].assert_called_once_with(disposable_local=True)
            lab.PREP['guard'].reset_mock()
            args.hosted = True
            with self.assertRaisesRegex(Failure, 'isolated'):
                lab.run(args)
            lab.PREP['guard'].assert_called_once_with(disposable_local=False)

    def test_only_one_live_partner_and_exact_reversal(self):
        auto, *rows = json.loads(self.full[1])
        self.assertGreater(len(self.full[1]), 1024 * 1024)
        self.assertEqual(len(rows), 193)
        self.assertEqual(len(auto['outbounds']), 191)
        self.assertEqual(auto['remarks'], 'VelumLab | Авто')
        self.assertEqual(json.loads(self.reordered[1]), [auto, *reversed(rows)])
        self.assertNotIn(b'localhost', base64.b64decode(self.short[1]))
        self.assertEqual(self.full[1].count(b'localhost'), 2)
        live = rows[189]['outbounds'][0]
        self.assertEqual(live['streamSettings']['realitySettings']['serverName'], 'localhost')
        self.assertEqual(auto['outbounds'][189], dict(live, tag='partner-190'))
        lab.discovered(self.initial, self.short)
        with patch.dict(self.sub, autoTitle='Other'):
            with self.assertRaisesRegex(Failure, 'Auto label'):
                lab.discovered(self.initial, self.short)
        self.sub['autoTransports'][189] = '0' * 64
        with self.assertRaisesRegex(Failure, 'Auto'):
            lab.discovered(self.initial, self.short)

    def simulate(self, *, stale=False, missing_dns=False, wrong_session=False, unchanged=False):
        screens = Mock()
        self.enterContext(patch.dict(lab.EXPANDED, screen=screens))
        server = SimpleNamespace(steps=[self.short, self.full], unexpected=False)
        imported = Mock(side_effect=server.steps.clear)
        self.enterContext(patch.dict(lab.HTTPS, import_url=imported, home=Mock(),
                                     refresh=lambda *_: self.assertEqual(server.steps.pop(), self.reordered)))
        self.enterContext(patch.dict(lab.EXPANDED['X'], label_lines=lambda line: [line],
                                     app_screens=lambda **kw: [['VelumLab', 'Серверы · 193', 'Обновить']]))
        if unchanged:
            self.updated['selected'] = 189
        self.enterContext(patch.dict(lab.EXPANDED['refresh'].__globals__,
                                     shell=Mock(return_value=json.dumps(self.updated))))
        self.enterContext(patch.dict(lab.EXPANDED['UPGRADE'], guard=Mock()))
        self.enterContext(patch.dict(lab.FULL, control=Mock(return_value={'focused': 'true'})))
        self.enterContext(patch.dict(lab.PEER['VPN'], exercise_imported=lambda before, f: f(before)))
        self.enterContext(patch.object(lab, 'stored', side_effect=[
            self.initial, self.selected, self.selected, self.updated, self.updated]))
        session = dict(uri=self.initial['profiles'][0 if wrong_session else 189]['uri'],
                       profileSource=hashlib.sha256(b'one').hexdigest()[:16], exclusions=[],
                       settings=self.initial['settings'])
        self.enterContext(patch.dict(lab.TRAFFIC['check_session'].__globals__,
                                     shell=Mock(return_value=json.dumps(session))))
        self.enterContext(patch.dict(lab.TRAFFIC, restart=Mock()))
        for name in ('ui', 'tap', 'shell'):
            self.enterContext(patch.object(lab, name))

        def record(marker):
            self.peer.trace.write_bytes(self.peer.trace.read_bytes() + marker)

        def http(address, nonce, *, xhttp):
            self.assertTrue(xhttp)
            self.assertEqual(nonce, b'synthetic')
            if not stale or len(self.peer.expected) < 4:
                self.peer.sni.write_bytes(self.peer.sni.read_bytes() + b'+')
            record(b'H')

        def exchange(mode, host, port, query):
            self.assertEqual((mode, host, port), ('UDP', '172.28.0.2', 53))
            (kind, name), reply = lab.PEER['VPN']['PEER']['dns_reply'](query)
            self.assertEqual(name, 'other.test')
            if not missing_dns or len(self.peer.expected) != 7:
                record(b'4' if kind == 'A' else b'6')
            return b'DATA\n' + reply

        self.enterContext(patch.dict(lab.LAB, active=Mock(), expect_tunnels=Mock(), http=Mock(side_effect=http)))
        self.enterContext(patch.dict(lab.ROUTES, exchange=exchange,
                                     connection=Mock(side_effect=[('tun', (i, i)) for i in range(4)])))
        lab.exercise(server, self.short, self.reordered, self.peer)
        self.assertEqual(screens.call_args_list, [
            call('VelumLab | Авто', 'Разовый выбор в группе Auto провайдера'),
            call('VelumLab | Авто', 'Профилей 191 · VelumLab'),
        ])
        imported.assert_called_once_with()
        self.assertIs(server.RequestHandlerClass, lab.FULL['AutomaticProvider'])
        lab.shell.assert_any_call('input text localhost && input keyevent ENTER')
        lab.FULL['control'].assert_any_call('VelumLab', 'SNI · localhost', 'VLESS · XHTTP · REALITY')
        self.assertEqual(self.peer.expected, b'HH46HH46')
        self.assertEqual(lab.LAB['http'].call_args_list,
                         [call(lab.LAB[a], b'synthetic', xhttp=True) for a in ('IPV4', 'IPV6')] * 2)
        lab.TRAFFIC['restart'].assert_called_once_with()

    def test_dns_uses_exact_guest_binary_installed_by_the_fixture(self):
        # A second runpy load generates another random device path. Drive
        # exchange() for real up to its shell boundary, before any ADB call.
        install = lab.GAMES['ROUTES']
        query = lab.ROUTES['dns_query']('other.test', 28)
        with patch.dict(lab.ROUTES['exchange'].__globals__, shell=Mock()) as env:
            lab.ROUTES['exchange']('UDP', '172.28.0.2', 53, query)
            env['shell'].assert_called_once_with(
                f"{install['CLIENT']} UDP 172.28.0.2 53 {len(query)}", data=query, timeout=14)

    def test_discovery_search_reorder_restart_and_dual_stack_twice(self):
        self.simulate()

    def test_stale_sni_on_second_connection(self):
        with self.assertRaisesRegex(Failure, 'fresh'):
            self.simulate(stale=True)

    def test_dns_answer_without_second_aaaa_witness(self):
        with self.assertRaisesRegex(Failure, 'offset 8'):
            self.simulate(missing_dns=True)

    def test_wrong_active_profile(self):
        with self.assertRaisesRegex(Failure, 'Wrong server'):
            self.simulate(wrong_session=True)

    def test_old_selection_on_refresh(self):
        with self.assertRaisesRegex(lab.EXPANDED['LAB']['Failure'], 'Reordering'):
            self.simulate(unchanged=True)


if __name__ == '__main__':
    unittest.main()
