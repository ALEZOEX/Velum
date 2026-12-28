"""Offline checks for the hosted Geo download scenario. No sockets or AVD."""
import hashlib
import importlib.util
import io
from pathlib import Path
import ssl
import struct
from tempfile import TemporaryDirectory
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch
import zipfile


spec = importlib.util.spec_from_file_location(
    'geo_auto', Path(__file__).resolve().parents[1] / 'test-android-geo-auto.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
ROOT = Path(__file__).resolve().parents[2]
PREFIX = f'/MetaCubeX/meta-rules-dat/{lab.VERSION}/geo/'
RU, EPIC = PREFIX + 'geoip/ru.json', PREFIX + 'geosite/epicgames.json'


class GeoAutoTest(unittest.TestCase):
    def setUp(self):
        for target in ('socket.socket', 'subprocess.Popen'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.tmp = Path(self.enterContext(TemporaryDirectory()))
        self.args = SimpleNamespace(disposable=True, hosted=True, apk=self.tmp / 'lab.apk',
                                    catalog=self.tmp / 'geo')
        self.guard, self.install = Mock(), Mock()
        self.enterContext(patch.dict(lab.PREP, guard=self.guard))
        self.enterContext(patch.dict(lab.HTTPS, install_lab=self.install))

    def test_only_disposable_hosted_can_reach_apk_check(self):
        for key in ('disposable', 'hosted'):
            with self.subTest(key=key), self.assertRaisesRegex(Failure, 'hosted'):
                lab.run(SimpleNamespace(**{**vars(self.args), key: False}))
        self.guard.assert_not_called()
        self.guard.side_effect = lab.PREP['LAB']['Failure']('fresh AVD required')
        with self.assertRaisesRegex(lab.PREP['LAB']['Failure'], 'fresh AVD'):
            lab.run(self.args)
        self.guard.assert_called_once_with(False)
        self.install.assert_not_called()

    def test_subscription_marker_alone_and_wrong_native_abi_are_rejected(self):
        with zipfile.ZipFile(self.args.apk, 'w') as archive:
            archive.writestr('assets/flutter_assets/kernel_blob.bin', 'velum-subscription-lab.pem')
            archive.writestr('lib/arm64-v8a/libvelum.so', 'velum-geo-lab.pem')
            archive.writestr('lib/x86_64/libvelum.so', 'ordinary')
        with self.assertRaisesRegex(Failure, 'native Geo'):
            lab.run(self.args)
        self.install.assert_not_called()

    def test_wrong_route_blocks_both_listeners_and_install(self):
        with zipfile.ZipFile(self.args.apk, 'w') as archive:
            archive.writestr('lib/x86_64/libvelum.so', 'velum-geo-lab.pem')
        with patch.object(lab, 'fixtures', return_value=({}, {})), \
                patch.dict(lab.PREP['PEER'], isolation=Mock()), \
                patch('subprocess.check_output', return_value=b'[{"dev":"lo","type":"unicast"}]'), \
                self.assertRaisesRegex(Failure, 'private Geo'):
            lab.run(self.args)
        self.install.assert_not_called()

    def test_local_dns_and_sni_match_only_the_test_name(self):
        prefix = struct.pack('!6H', 23, 0x0100, 1, 0, 0, 0)
        answer = lab.RETRY['answer']
        query = prefix + b'\x03geo\x05velum\x04test\x00' + struct.pack('!HH', 1, 1)
        self.assertTrue(answer(query, lab.QNAME).endswith(bytes([198, 51, 100, 27])))
        self.assertIsNone(answer(query))
        self.assertIsNone(answer(prefix + lab.RETRY['QNAME'] + query[-4:], lab.QNAME))
        peer = self.peer()
        self.assertIsNone(peer.check_name(None, 'geo.velum.test', None))
        self.assertFalse(peer.unexpected)
        for name in (None, lab.RETRY['NAME'], 'other.test'):
            self.assertEqual(peer.check_name(None, name, None), ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME)
            self.assertTrue(peer.unexpected)

    def test_only_public_ca_is_transferred_inside_app(self):
        peer = self.peer()

        def issue(command, **kwargs):
            self.assertIn('subjectAltName=DNS:geo.velum.test', command)
            self.assertNotIn(lab.RETRY['NAME'], ' '.join(command))
            Path(command[command.index('-keyout') + 1]).write_text('private')
            Path(command[command.index('-out') + 1]).write_text('public')

        ca = Mock(return_value=b'validated')
        with patch.dict(lab.UPGRADE, guard=Mock()), patch.dict(lab.LAB, lab_ca=ca), \
                patch('subprocess.run', side_effect=issue), patch('ssl.SSLContext'), \
                patch.object(lab, 'shell') as shell:
            lab.install_ca(peer)
        ca.assert_called_once_with('public')
        shell.assert_called_once()
        self.assertIn('run-as app.velum', shell.call_args.args[0])
        self.assertIn('cat >no_backup/velum-geo-lab.pem', shell.call_args.args[0])
        self.assertEqual(shell.call_args.kwargs, {'data': b'validated'})

    def test_real_revision_and_pins_and_only_two_verified_datasets(self):
        source = (ROOT / 'daemon/geodata/catalog.go').read_text()
        self.assertRegex(source, rf'(?m)^\s*Version\s*=\s*"{lab.VERSION}"$')
        catalog = lab.GEO['CATALOG']
        pins = catalog['catalog_pins']()
        self.assertEqual({name: pins[name] for name in catalog['PINS']}, catalog['PINS'])
        pins = {}
        for name in ('geoip:ru', 'geosite:epicgames', 'geosite:steam'):
            family, key = name.split(':')
            path = self.args.catalog / family / (key + '.json')
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(name.encode())
            pins[name] = hashlib.sha256(name.encode()).hexdigest()
        with patch.dict(catalog['fixtures'].__globals__, catalog_pins=lambda: pins), \
                patch.dict(catalog, PINS=pins):
            paths, files = lab.fixtures(self.args.catalog)
            self.assertEqual(paths, {RU: pins['geoip:ru'], EPIC: pins['geosite:epicgames']})
            self.assertEqual(set(files.values()), {b'geoip:ru', b'geosite:epicgames'})
            (self.args.catalog / 'geoip/ru.json').write_bytes(b'damaged')
            with self.assertRaisesRegex(lab.GEO['LAB']['Failure'], 'Wrong SHA-256'):
                lab.fixtures(self.args.catalog)

    @staticmethod
    def peer():
        peer = object.__new__(lab.CatalogServer)
        peer.unexpected = False
        peer.provider = SimpleNamespace(steps=[], unexpected=False)
        peer.remaining = {RU: 'a', EPIC: 'b'}
        peer.files = {'a': b'ru', 'b': b'epic'}
        peer.started, peer.release, peer.finished = threading.Event(), threading.Event(), threading.Event()
        peer.release.set()
        return peer

    @staticmethod
    def request(peer, target, method='GET', host='geo.velum.test', extra=''):
        raw = (f'{method} {target} HTTP/1.1\r\nHost: {host}\r\nUser-Agent: Go-http-client/1.1\r\n'
               f'Connection: close\r\n{extra}\r\n')
        sock = Mock()
        sock.makefile.return_value = io.BytesIO(raw.encode())
        lab.Catalog(sock, ('127.0.0.1', 42), peer)
        return b''.join(c.args[0] for c in sock.sendall.call_args_list)

    def test_requires_exactly_two_gets_in_either_order(self):
        for first, last in ((EPIC, RU), (RU, EPIC)):
            peer = self.peer()
            for target in (first, last):
                with self.assertRaises(Failure):
                    peer.check_downloads()
                response = self.request(peer, target)
                self.assertTrue(response.startswith(b'HTTP/1.0 200 '))
                self.assertTrue(response.endswith(b'\r\n\r\n' + (b'ru' if target == RU else b'epic')))
            peer.check_downloads()
            self.assertTrue(peer.finished.is_set())
            self.request(peer, first)
            with self.assertRaises(Failure):
                peer.check_downloads()

    def test_rejects_malformed_or_credentialed_requests_and_early_download(self):
        cases = [dict(target=target) for target in (
            RU + '?extra', '/' + RU, PREFIX + 'geoip/cn.json', RU.replace(lab.VERSION, 'main'))]
        cases += [dict(method='POST'), dict(host=lab.RETRY['NAME'])]
        cases += [dict(extra=f'{header}: test\r\n') for header in (
            'Host', 'Cookie', 'Authorization', 'Proxy-Authorization', 'X-Api-Key')]
        for case in [*cases, {}]:
            with self.subTest(case=case):
                peer = self.peer()
                if not case:
                    peer.provider.steps = [1]
                self.request(peer, **{'target': RU, **case})
                self.assertTrue(peer.unexpected)
                self.assertFalse(peer.started.is_set())
                self.assertEqual(len(peer.remaining), 2)

    def test_requires_verified_cache_and_unchanged_pending_state_before_consent(self):
        peer = self.peer()
        peer.started.set()
        peer.release.clear()
        peer.finished.set()
        peer.remaining.clear()
        policy = lab.REVIEW['expected_policy']('epicgames')
        rows, sub, settings = ['first'], {'suggestedRouting': policy}, {'routeMode': 'global'}
        pending = rows, sub, settings
        approved = rows, dict(sub, approvedRouting=policy), settings
        cache = Mock()
        snapshot = Mock(side_effect=[pending, pending, approved, approved])
        guard, launch = Mock(), Mock()

        def consent(button):
            self.assertTrue(peer.release.is_set())
            self.assertEqual(button, 'accept')
            self.assertEqual(snapshot.call_args_list, [call(policy), call(policy)])
            self.assertEqual(cache.call_args_list, [call({}), call(peer.files)])
            self.assertFalse(launch.called)

        with patch.dict(lab.REVIEW, snapshot=snapshot, paste=Mock(), review=Mock(return_value='accept')), \
                patch.dict(lab.GEO, check_store=cache), patch.dict(lab.UPGRADE, guard=guard, launch=launch), \
                patch.object(lab, 'shell', return_value=b'') as shell, patch.object(lab, 'ui'), \
                patch.object(lab, 'tap', side_effect=consent) as tap, patch('builtins.print'):
            lab.exercise(peer, peer.started)
            tap.assert_called_once()
            self.assertIn(call('am force-stop app.velum'), shell.call_args_list)
            launch.assert_called_once_with(lab.HTTPS['FIRST'])
            self.assertEqual(snapshot.call_args_list[2:], [call(policy, approved=True)] * 2)
            self.assertEqual(cache.call_args_list, [call({}), call(peer.files), call(peer.files)])
            self.assertEqual(guard.call_args_list, [call(installed=True)] * 3)
            snapshot.side_effect = [pending, ([], sub, settings)]
            with self.assertRaisesRegex(Failure, 'profiles or settings'):
                lab.exercise(peer, peer.started)
            tap.assert_called_once()
            snapshot.side_effect = [pending, pending]
            lab.REVIEW['review'].side_effect = lambda *_: self.request(peer, EPIC)
            with self.assertRaisesRegex(Failure, 'Geo request sequence'):
                lab.exercise(peer, peer.started)
            tap.assert_called_once()


if __name__ == '__main__':
    unittest.main()
