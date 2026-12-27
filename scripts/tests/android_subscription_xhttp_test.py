"""Check the lab-only full Xray path without networking or an Android SDK."""
import argparse
from contextlib import nullcontext
import importlib.util
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import Mock, patch


spec = importlib.util.spec_from_file_location(
    'https_xhttp', Path(__file__).resolve().parents[1] / 'test-android-subscription-xhttp.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class SubscriptionXhttpTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.uri = ('vless://00000000-0000-4000-8000-000000000001@10.0.2.2:19447'
                    '?security=reality&type=xhttp&sni=localhost&packetEncoding=xudp'
                    '&tcpKeepAliveIdle=30&tcpKeepAliveInterval=15&xPaddingBytes=100-1000'
                    '&xmuxHKeepAlivePeriod=25&xmuxHMaxReusableSecs=3600-7200&xmuxMaxConnections=4')
        self.profile = {'subscriptionId': 'one', 'name': 'VelumLab', 'uri': self.uri}
        self.sub = {'id': 'one', 'url': lab.HTTPS['URL'], 'importFormat': 'xray',
                    'fullXray': True, 'error': ''}
        self.state = {'profiles': [self.profile], 'subscriptions': [self.sub],
                      'selected': 0, 'version': 2}

    def test_exact_endpoint_and_extensions_required(self):
        lab.verify_store(self.state)
        for invalid in [self.uri.replace('10.0.2.2', '192.0.2.20'), self.uri + '&sni=other',
                        *(self.uri.replace(k + '=', 'missing=') for k in (
                            'sni', 'security', 'type', 'packetEncoding', 'tcpKeepAliveIdle',
                            'tcpKeepAliveInterval', 'xPaddingBytes', 'xmuxHKeepAlivePeriod',
                            'xmuxHMaxReusableSecs', 'xmuxMaxConnections'))]:
            self.profile['uri'] = invalid
            with self.assertRaises(lab.LAB['Failure']):
                lab.verify_store(self.state)

    def test_wrong_source_or_missing_opt_in_fails(self):
        for field, value in [('fullXray', False), ('id', 'other'), ('importFormat', 'links')]:
            with patch.dict(self.sub, {field: value}), self.assertRaises(lab.LAB['Failure']):
                lab.verify_store(self.state)

    def test_require_the_exact_policy_and_no_global_changes(self):
        state = dict(self.state, settings={'routeMode': 'global', 'rules': []})
        self.sub['suggestedRouting'] = lab.POLICY
        after = dict(state, subscriptions=[dict(self.sub, approvedRouting=lab.POLICY)])
        self.enterContext(patch.dict(lab.REVIEW, review=Mock()))
        self.enterContext(patch.dict(lab.HTTPS, tap=Mock(), ui=Mock()))
        with patch.object(lab, 'stored', return_value=after):
            lab.approve(state)
            with patch.dict(self.sub, approvedRouting=lab.POLICY), self.assertRaises(lab.LAB['Failure']):
                lab.approve(state)
            with patch.dict(after, settings={'routeMode': 'rules'}), self.assertRaises(lab.LAB['Failure']):
                lab.approve(state)

    def test_distinguishes_direct_from_eof_and_unexpected_contact(self):
        accepted = threading.Event()
        marker = b'lab:'

        def direct(protocol, address, port, request):
            self.assertEqual((protocol, address, port), ('TCP', '2.16.21.17', 18080))
            accepted.set()
            return b'DATA\n' + marker + request

        with patch.dict(lab.ROUTES, exchange=direct):
            lab.direct(marker, accepted, 'fakeepicgames.com')
            with self.assertRaises(lab.LAB['Failure']):
                lab.direct(b'stale:', accepted, 'fakeepicgames.com')
        with patch.dict(lab.ROUTES, exchange=Mock(return_value=b'EOF\n')):
            lab.direct(marker, accepted, 'store.epicgames.com', block=True)
            with self.assertRaises(lab.LAB['Failure']):
                lab.direct(marker, accepted, 'fakeepicgames.com')

        def leak(*args):
            accepted.set()
            return b'RESET\n'

        with patch.dict(lab.ROUTES, exchange=leak), self.assertRaises(lab.LAB['Failure']):
            lab.direct(marker, accepted, 'store.epicgames.com', block=True)

    def test_geo_control_order_and_dns_refused_for_both_families(self):
        e = Mock()
        e.exchange.return_value = b'reply'
        e.query.side_effect = [b'first', b'allow-a', b'second', b'allow-aaaa']
        with patch.object(lab, 'direct', e.direct), patch.dict(lab.LAB, http=e.http), patch.dict(
                lab.ROUTES, dns_query=e.query, exchange=e.exchange, check_dns=e.dns):
            lab.traffic(b'marker', None, b'nonce')
        self.assertEqual([c.args[2] for c in e.direct.call_args_list],
                         ['2.16.21.17', 'store.epicgames.com', 'fakeepicgames.com', 'store.epicgames.com'])
        self.assertEqual([c.kwargs for c in e.direct.call_args_list],
                         [{}, {'block': True}, {}, {'block': True, 'address': '198.51.100.10'}])
        e.http.assert_called_once_with('198.51.100.10', b'nonce', xhttp=True)
        self.assertEqual([c.args for c in e.query.call_args_list],
                         [('store.epicgames.com', 1), ('other.test', 1),
                          ('store.epicgames.com', 28), ('other.test', 28)])
        self.assertEqual([c.args for c in e.dns.call_args_list],
                         [(b'first', b'reply', None), (b'allow-a', b'reply', '198.51.100.13'),
                          (b'second', b'reply', None), (b'allow-aaaa', b'reply', '2001:db8::13')])

    def test_missing_extra_or_denied_proxy_traffic_fails(self):
        trace = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'peer.routes'
        expected = b'HHH46'
        for observed in (b'', b'HH46', b'HHH!46', b'HHH46!', b'HHH64'):
            trace.write_bytes(observed)
            with self.assertRaises(lab.LAB['Failure']):
                lab.check_witness(trace, expected)
        trace.write_bytes(expected)
        lab.check_witness(trace, expected)

    def test_incomplete_lab_options_fail_before_setup(self):
        with patch.dict(lab.PREP, guard=Mock(side_effect=AssertionError('unexpected setup'))):
            for catalog, ndk in ((None, Path('ndk')), (Path('catalog'), None)):
                with self.assertRaises(lab.LAB['Failure']):
                    lab.run(argparse.Namespace(disposable=True, catalog=catalog, ndk=ndk))

    def test_https_then_traffic_using_imported_server(self):
        e = Mock()
        peer = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'peer.json'
        witness = peer.with_name('peer.json.sni')
        witness.write_bytes(b'')
        args = argparse.Namespace(disposable=True, apk=Path('lab.apk'), xhttp=peer,
                                  catalog=None, ndk=None)
        server = argparse.Namespace()
        e.provider.return_value = nullcontext(server)
        e.fixture.return_value = (b'payload', b'nonce')
        e.shell.return_value = json.dumps(self.state).encode()
        self.enterContext(patch.dict(lab.PREP, guard=e.guard))
        self.enterContext(patch.dict(lab.LAB, shell=e.shell, expect_tunnels=e.expect))
        self.enterContext(patch.dict(lab.PEER, fixture=e.fixture, check_traffic=e.traffic))
        self.enterContext(patch.dict(lab.FULL, consumed=e.consumed))
        self.enterContext(patch.dict(lab.HTTPS, install_lab=e.install, local_provider=e.provider,
                                     import_url=e.load))
        lab.run(args)
        e.guard.assert_called_once_with(disposable_local=True)
        e.install.assert_called_once_with(args)
        e.fixture.assert_called_once_with(peer, full_xray=True)
        e.provider.assert_called_once_with(lab.HTTPS['DEFAULT_AGENT'], steps=[(200, b'payload', None)])
        self.assertIs(server.RequestHandlerClass, lab.FULL['Provider'])
        self.assertEqual(server.expected_path, '/velum?format=xray')
        e.load.assert_called_once_with(full_xray=True, first='VelumLab', review_rules=False)
        e.consumed.assert_called_once_with(server)
        e.expect.assert_called_once_with(0)
        e.traffic.assert_called_once_with(witness, b'nonce', routes=None)
        self.assertEqual([c[0] for c in e.mock_calls], [
            'guard', 'fixture', 'install', 'provider', 'shell', 'load', 'consumed',
            'shell', 'expect', 'traffic',
        ])


if __name__ == '__main__':
    unittest.main()
