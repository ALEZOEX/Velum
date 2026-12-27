"""Check the lab-only full Xray path without networking or an Android SDK."""
import argparse
from contextlib import nullcontext
import importlib.util
import json
from pathlib import Path
import tempfile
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

    def test_https_then_traffic_using_imported_server(self):
        e = Mock()
        peer = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'peer.json'
        witness = peer.with_name('peer.json.sni')
        witness.write_bytes(b'')
        args = argparse.Namespace(disposable=True, apk=Path('lab.apk'), xhttp=peer)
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
        e.load.assert_called_once_with(full_xray=True, first='VelumLab')
        e.consumed.assert_called_once_with(server)
        e.expect.assert_called_once_with(0)
        e.traffic.assert_called_once_with(witness, b'nonce')
        self.assertEqual([c[0] for c in e.mock_calls], [
            'guard', 'fixture', 'install', 'provider', 'shell', 'load', 'consumed',
            'shell', 'expect', 'traffic',
        ])


if __name__ == '__main__':
    unittest.main()
