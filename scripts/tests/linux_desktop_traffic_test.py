"""Static and mocked checks only. No listener or namespace is created."""
import base64
import hashlib
import importlib.util
import json
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import Mock, patch
from urllib.parse import parse_qsl, urlsplit

DATA = Path(__file__).parents[1] / 'testdata'
spec = importlib.util.spec_from_file_location('traffic', DATA / 'linux-desktop-traffic.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
BASE = runpy.run_path(str(DATA / 'linux-desktop-subscription.py'))
PUBLIC = 'A' * 43
LINKS, FEED = lab.live_feed(BASE, PUBLIC)
LINK = LINKS[1]
FAILURE = lab.UI['Failure']
PROBE = Path(lab.UI['PROBE'])


class TrafficTest(unittest.TestCase):
    def test_port_refresh_moves_selection_and_changes_only_its_port_in_both_forms(self):
        links, (_, full) = lab.live_feed(BASE, PUBLIC, alias_refresh=True)
        rotated, reply = lab.port_response(links, full)
        expected = links.copy()
        expected[1], expected[3] = expected[3], expected[1].replace(':443?', ':8443?')
        self.assertEqual(rotated, expected)
        self.assertEqual(urlsplit(rotated[3]).port, 8443)
        self.assertEqual(dict(parse_qsl(urlsplit(rotated[3]).query))['sni'], 'front2.invalid')
        auto, *rows = json.loads(reply[1])
        self.assertEqual(rows[3]['remarks'], 'South002')
        for outbound in (rows[3]['outbounds'][0], auto['outbounds'][1]):
            endpoint, = outbound['settings']['vnext']
            self.assertEqual(endpoint['port'], 8443)
            endpoint['port'] = 443
        rows[1], rows[3] = rows[3], rows[1]
        self.assertEqual([auto, *rows], json.loads(full[1]))

    def test_ephemeral_identity_is_consistent_across_compact_json_and_auto(self):
        compact, full = FEED
        self.assertEqual(base64.b64decode(compact[1]).decode().splitlines()[1], LINK)
        self.assertIn('security=tls', BASE['LINKS'][1])
        self.assertIn('pbk=' + PUBLIC, LINK)
        self.assertEqual([i for i, original in enumerate(BASE['LINKS']) if original != LINKS[i]], [1, 3])
        auto, *rows = json.loads(full[1])
        self.assertEqual(len(rows), 187)
        stream = rows[1]['outbounds'][0]['streamSettings']
        self.assertEqual(stream, auto['outbounds'][1]['streamSettings'])
        self.assertNotIn('tlsSettings', stream)
        self.assertEqual(stream['realitySettings'], dict(serverName='front2.invalid',
                         publicKey=PUBLIC, shortId='abcd', fingerprint='chrome'))
        self.assertNotIn('privateKey', full[1].decode())

    def test_explicit_short_defaults_and_implicit_json_agree_on_host_and_sni(self):
        compact, full = FEED
        short = urlsplit(base64.b64decode(compact[1]).decode().splitlines()[3])
        saved = urlsplit(LINKS[3])
        self.assertEqual(short._replace(query=''), saved._replace(query=''))
        values = dict(parse_qsl(saved.query))
        self.assertEqual(values, dict(type='xhttp', security='tls', encryption='none',
                                      sni='front4.invalid', host='edge.invalid'))
        expected = dict(values, mode='auto', path='/', flow='')
        expected['serverName'] = expected.pop('sni')
        self.assertCountEqual(parse_qsl(short.query, keep_blank_values=True), expected.items())
        auto, *rows = json.loads(full[1])
        for outbound in (rows[3]['outbounds'][0], auto['outbounds'][3]):
            stream = outbound['streamSettings']
            self.assertEqual(stream['xhttpSettings'], dict(host='edge.invalid'))
            self.assertEqual(stream['tlsSettings']['serverName'], values['sni'])

    def test_alias_refresh_preserves_endpoint_and_requires_updated_selection(self):
        links, (first, full) = lab.live_feed(BASE, PUBLIC, alias_refresh=True)
        self.assertEqual(base64.b64decode(first[1]).decode().splitlines()[1], links[1])
        cfg = lab.server_config(links[1], 'fixture', alias_refresh=True)
        self.assertEqual(cfg['inbounds'][0]['streamSettings']['xhttpSettings'],
                         dict(mode='auto', path='/', host='edge.invalid'))
        updated, reply = lab.alias_response(links, full)
        before, *old = json.loads(full[1])
        after, *new = json.loads(reply[1])
        self.assertEqual(len(old), 187)
        self.assertEqual(len(new), 188)
        self.assertEqual(new[1], dict(new[2], remarks='SouthAlias'))
        self.assertEqual(new[2]['remarks'], 'South002')
        for outbound in (old[1]['outbounds'][0], before['outbounds'][1]):
            settings = outbound['streamSettings']['xhttpSettings']
            self.assertEqual(settings, dict(host='edge.invalid'))
            settings.update(mode='auto', path='/')
        self.assertEqual(before, after)
        self.assertEqual(old, new[:1] + new[2:])
        self.assertEqual(updated[2], links[1].replace('&host=', '&mode=auto&path=%2F&host='))
        self.assertNotEqual(updated[2], links[1])
        self.assertEqual(updated[1], updated[2].replace('#South002', '#SouthAlias'))
        self.check_saved_refresh(links, updated, new, renamed=False)

    def test_renamed_refresh_moves_unique_member_and_keeps_reality_sni(self):
        links, (_, full) = lab.live_feed(BASE, PUBLIC, alias_refresh=True)
        updated, reply = lab.alias_response(links, full, renamed=True)
        before, *old = json.loads(full[1])
        after, *new = json.loads(reply[1])
        self.assertEqual(len(new), 187)
        self.assertEqual(len(set(link.partition('#')[0] for link in updated)), 187)
        self.assertEqual(before['outbounds'][1]['tag'], 'node-own-002')
        before['outbounds'][1]['tag'] = 'node-renamed'
        old[1]['remarks'] = 'SouthRenamed'
        for outbound in (old[1]['outbounds'][0], before['outbounds'][1]):
            stream = outbound['streamSettings']
            self.assertEqual(stream['realitySettings']['serverName'], 'front2.invalid')
            self.assertEqual(stream['xhttpSettings'], dict(host='edge.invalid'))
            stream['xhttpSettings'].update(mode='auto', path='/')
        old[1], old[2] = old[2], old[1]
        self.assertEqual(before, after)
        self.assertEqual(old, new)
        self.assertEqual(updated[1], links[2])
        self.assertEqual(updated[2], links[1].replace('&host=', '&mode=auto&path=%2F&host=')
                         .replace('#South002', '#SouthRenamed'))
        self.check_saved_refresh(links, updated, new, renamed=True)

    def check_saved_refresh(self, links, updated, new, *, renamed):
        url = BASE['PROVIDER']['HTTPS']['URL']
        digests = {hashlib.sha256(link.partition('#')[0].encode()).hexdigest() for link in updated}
        self.assertEqual(len(digests), 187)
        sub = dict(id='lab', title='VelumLab', url=url, importFormat='xray', fullXray=True,
                   autoTitle=BASE['GROUP'], autoTransports=sorted(digests),
                   suggestedRouting=BASE['POLICY'], approvedRouting=BASE['POLICY'])
        profiles = [dict(subscriptionId='lab', name=row['remarks'], uri=link)
                    for row, link in zip(new, updated, strict=True)]
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'profiles.json'

            def matches(selected):
                path.write_text(json.dumps(dict(subscriptions=[sub], profiles=profiles,
                                                selected=selected, settings=BASE['SETTINGS'])))
                return BASE['matches'](path, url, links=updated, approved=True,
                                       alias_refresh=not renamed, renamed_refresh=renamed)

            self.assertTrue(matches(2))
            profiles[2]['name'] = 'stale'
            self.assertFalse(matches(2))
            profiles[2]['name'] = new[2]['remarks']
            profiles[2]['uri'] = links[1]
            self.assertFalse(matches(2))
            profiles[2]['uri'] = updated[2]
            self.assertFalse(matches(1))
            self.assertFalse(matches(0))
            sub['autoTransports'][0] = hashlib.sha256(links[1].partition('#')[0].encode()).hexdigest()
            self.assertFalse(matches(2))

    def test_auto_has_one_live_member_and_one_reachable_but_unlisted_server(self):
        links, (first, full) = lab.live_feed(BASE, PUBLIC, auto_probe=True)
        self.assertEqual(len(links), 187)
        self.assertEqual(links[1], LINK)
        self.assertEqual([urlsplit(link).port for link in links].count(443), 1)
        self.assertEqual([urlsplit(link).port for link in links].count(18444), 185)
        self.assertEqual(urlsplit(links[-1]).hostname, lab.DIRECT)
        self.assertEqual(urlsplit(links[-1]).port, lab.OUTSIDE_PORT)
        auto, *rows = json.loads(full[1])
        proxies = [o for o in auto['outbounds'] if o['protocol'] == 'vless']
        self.assertEqual([o['tag'] for o in proxies][-1], 'node-partner-186')
        self.assertEqual(len(proxies), 186)
        for link, row in zip(links, rows, strict=True):
            uri = urlsplit(link)
            endpoint, = row['outbounds'][0]['settings']['vnext']
            self.assertEqual((uri.hostname, uri.port), (endpoint['address'], endpoint['port']))
        for outbound, row in zip(proxies, rows[:-1], strict=True):
            self.assertEqual(outbound['settings'], row['outbounds'][0]['settings'])
        self.assertEqual([urlsplit(s).port for s in base64.b64decode(first[1]).decode().splitlines()],
                         [18444, 443, 18444, 18444])

    def test_south_reality_transport_and_only_echo_destination(self):
        for name in ('ECHO', 'CLIENT'):
            compile(getattr(lab, name), name, 'exec')
        cfg = lab.server_config(LINK, 'fixture')
        inbound, = cfg['inbounds']
        self.assertEqual((inbound['listen'], inbound['port']), ('192.0.2.1', 443))
        stream = inbound['streamSettings']
        self.assertEqual((stream['network'], stream['security']), ('xhttp', 'reality'))
        self.assertEqual(stream['realitySettings'], dict(dest='127.0.0.1:9443',
                         serverNames=['front2.invalid'], privateKey='fixture', shortIds=['abcd']))
        self.assertEqual(stream['xhttpSettings'], dict(host='edge.invalid', path='/stream', mode='auto'))
        self.assertEqual(cfg['outbounds'][0]['settings']['finalRules'],
                         [dict(action='allow', ip=['198.19.0.2/32'], port='8080')])
        for bad in ('front2.invalid', '192.0.2.1', 'stream-up', 'edge.invalid', PUBLIC, 'abcd'):
            with self.subTest(field=bad), self.assertRaises(FAILURE):
                lab.server_config(LINK.replace(bad, 'wrong'), 'fixture')

    def test_isolation_and_init_required_before_mutation(self):
        for isolated in (False, True):
            with patch.dict(lab.UI, check_isolation=Mock(
                    side_effect=None if isolated else FAILURE('unsafe'))), \
                    patch.object(lab.os, 'getpid', return_value=2), \
                    patch.object(lab, 'process') as child, \
                    patch.object(lab.shutil, 'copyfile') as copy, self.assertRaises(FAILURE):
                with lab.traffic(Path('/tmp/bundle/velum'), LINK, PROBE, 'fixture'):
                    self.fail()
            child.assert_not_called()
            copy.assert_not_called()

    def test_no_veth_before_distinct_verified_namespace(self):
        child = Mock(pid=20)
        child.poll.return_value = None
        with patch.object(Path, 'samefile', return_value=True), \
                patch.object(lab, 'command') as command, \
                patch.object(lab, 'wait', side_effect=lambda p, _, check: lab.require(check(), 'same')), \
                self.assertRaisesRegex(FAILURE, 'same'):
            lab.configure(child)
        command.assert_not_called()
        with patch.object(Path, 'samefile', return_value=False), self.assertRaises(FAILURE):
            lab.peer_namespace(child)

    def simulate(self, mode, sources, *, corrupt=False, duplicate=False):
        journal = Mock()
        journal.read_text.return_value = ''
        server = Mock()
        server.poll.return_value = None
        calls = []

        def exchange(argv, **kwargs):
            target, proto, nonce = argv[-3:]
            self.assertEqual(target, '198.19.0.2')
            source = sources[len(calls) // 2]
            calls.append((argv[0], proto, nonce))
            record = f'{proto} {"stale" if corrupt else nonce} {source}\n'
            journal.read_text.return_value += record * (2 if duplicate else 1)
            return Mock(returncode=0)

        with patch.object(lab, 'snapshot', return_value=[]), \
                patch.object(lab.socket, 'if_nameindex', return_value=[]), \
                patch.dict(lab.NETWORK, check_tun_routes=Mock()), \
                patch.object(lab.subprocess, 'run', side_effect=exchange):
            traffic = lab.Traffic(PROBE, journal, server)
            traffic.check(mode)
            traffic.clean()
        self.assertEqual([(exe, proto) for exe, proto, _ in calls],
                         [(exe, proto) for exe in (PROBE, lab.sys.executable)
                          for proto in ('tcp', 'udp')])
        self.assertEqual(len({nonce for _, _, nonce in calls}), 4)

    def test_packet_matrix_and_negative_controls(self):
        direct, proxy = '198.18.0.1', '198.19.0.2'
        with patch('builtins.print'):
            self.simulate('direct', [direct, proxy])
            self.simulate('only', [proxy, direct])
            self.simulate('provider', [proxy, proxy])
            for sources, flags in (([direct, proxy], {}), ([proxy, direct], {}),
                                   ([proxy, proxy], dict(corrupt=True)),
                                   ([proxy, proxy], dict(duplicate=True))):
                with self.subTest(sources=sources, flags=flags), self.assertRaises(FAILURE):
                    self.simulate('provider', sources, **flags)

    def test_clean_rejects_residual_interface_or_rules(self):
        for interfaces, routes in (([(3, 'velum0')], []), ([], ['stale rule'])):
            with patch.object(lab, 'snapshot', side_effect=[[], routes]), \
                    patch.object(lab.socket, 'if_nameindex', side_effect=[[], interfaces]), \
                    patch.object(lab, 'wait', side_effect=lambda p, _, check: lab.require(check(), 'leak')), \
                    self.assertRaisesRegex(FAILURE, 'leak'):
                lab.Traffic(PROBE, Mock(), Mock()).clean()


if __name__ == '__main__':
    unittest.main()
