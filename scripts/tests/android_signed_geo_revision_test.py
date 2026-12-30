"""Offline checks for the signed Geo revision lab. No adb or sockets."""
from argparse import Namespace
from collections import Counter
from contextlib import nullcontext
import hashlib
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'signed_revision', Path(__file__).resolve().parents[1] / 'test-android-signed-geo-revision.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class SignedRevisionTests(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.args = Namespace(disposable=True, ndk=Path('ndk'), snapshots=root)
        self.old = b'{"ip_cidr":["31.40.200.0/22"]}'
        self.new = b'{"ip_cidr":["2.27.74.0/24"]}'
        pins = []
        for (version, _), data in zip(lab.PINS, (self.old, self.new), strict=True):
            self.path = root / version / 'geo/geoip/ru.json'
            self.path.parent.mkdir(parents=True)
            self.path.write_bytes(data)
            pins.append((version, hashlib.sha256(data).hexdigest()))
        e = self.e = Mock()
        e.candidate.return_value = ('signed.apk', 19007)
        e.ui.side_effect = lambda text, *a, **kw: text
        e.control.return_value = 'profile'
        self.enterContext(patch.dict(vars(lab), PINS=pins, shell=e.shell, tap=e.tap, ui=e.ui))
        self.enterContext(patch.dict(lab.PREP, guard=e.guard))
        self.enterContext(patch.dict(lab.PREP['PEER'], isolation=e.isolated))
        self.enterContext(patch.dict(lab.SIGNED, candidate=e.candidate))
        self.enterContext(patch.dict(lab.UPGRADE, guard=e.check, launch=e.launch, install=e.install))
        self.enterContext(patch.dict(lab.CATALOG, open_catalog=e.catalog, control=e.control))
        self.enterContext(patch.dict(lab.CATALOG['SUBSCRIPTION'], pick_file=e.pick))
        self.enterContext(patch.dict(lab.SIGNED['ROUTING'], restart_editor=e.editor))
        self.enterContext(patch.dict(lab.PRESET, choose_preset=e.preset))
        self.enterContext(patch.dict(lab.LAB, control_center=lambda node: (60, 120),
                                     active=e.active, expect_tunnels=e.tunnels))
        self.enterContext(patch.dict(lab.TRAFFIC, guest_probe=e.probe, direct_sink=e.sink))
        self.enterContext(patch.dict(lab.PEER, enable_geo=e.enable, route_peer=e.peer, GEO_TCP=set()))
        self.enterContext(patch.dict(lab.ROUTES, connection=e.connection))
        self.enterContext(patch.dict(lab.ROUTES, exchange=e.exchange))
        self.enterContext(patch.dict(lab.VPN, exercise=lambda snapshot, check: check(snapshot)))
        self.hits = Counter()
        self.version = lab.OLD
        self.applied = []
        e.tap.side_effect = self.tap
        e.exchange.side_effect = self.exchange
        e.connection.side_effect = [('tun0', (i, i)) for i in range(6)]
        e.peer.return_value = nullcontext(self.hits.copy)
        e.sink.side_effect = lambda address: nullcontext(address.encode())
        e.probe.return_value = nullcontext()

    def tap(self, label):
        if label == 'Применить версию':
            self.version = lab.NEW if self.version == lab.OLD else lab.OLD
            self.applied.append(self.version)

    def exchange(self, protocol, address, port, payload):
        self.assertEqual(port, 18080)
        self.assertIn(b'Host: ' + address.encode() + b'\r\n', payload)
        direct = {'2.16.21.17', '2.27.74.17' if self.version == lab.NEW else '31.40.201.17'}
        if protocol == 'PREFLIGHT' or address in direct:
            return b'DATA\n' + address.encode() + payload
        self.hits[protocol, address, port] += 1
        return b'DATA\n' + payload

    def test_published_pair_keeps_certificate_checks_enabled(self):
        parser = lab.snapshot_parser('Velum')
        paths = ['--disposable', '--previous', 'old.apk', '--apk', 'new.apk',
                 '--snapshots', 'snapshots', '--ndk', 'ndk']
        args = parser.parse_args([*paths, '--preview', '11', '--official'])
        self.assertTrue(args.official)
        self.assertEqual(args.preview, 11)
        self.assertEqual(args.previous, Path('old.apk'))
        self.assertEqual(args.apk, Path('new.apk'))
        self.assertEqual(args.snapshots, Path('snapshots'))
        local = parser.parse_args([*paths, '--preview', '8'])
        self.assertFalse(local.official)
        self.assertEqual(local.preview, 8)

    def test_signed_flow_checks_damage_cancel_activation_and_rollback(self):
        lab.run(self.args)
        e = self.e
        self.assertEqual(self.applied, [lab.NEW, lab.OLD])
        self.assertEqual(e.tunnels.call_args_list, [call(0)] * 3)
        self.assertEqual(self.hits, Counter({('TCP', '2.16.22.17', 18080): 4,
                                             ('TCP', '2.27.74.17', 18080): 3,
                                             ('TCP', '31.40.201.17', 18080): 1}))
        self.assertEqual([c.args[1] for c in e.exchange.call_args_list if c.args[0] == 'PREFLIGHT'],
                         ['2.16.21.17', '2.27.74.17', '31.40.201.17'])
        self.assertEqual([c.kwargs['data'] for c in e.shell.call_args_list if 'data' in c.kwargs],
                         [self.old, self.new.replace(b'74', b'75'), self.new])
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))
        timeline = iter(e.mock_calls)
        for step in (call.guard(disposable_local=True), call.candidate(self.args),
                     call.install('signed.apk', 19007, replace=False),
                     call.ui(lab.active(lab.OLD), lab.SIGNED['BUNDLE']['IMPORT'], 'Подготовить обновление'),
                     call.tap('Установить (1)'),
                     call.ui('Установлено из файла — 1 из 1.', lab.active(lab.OLD), lab.STAGE, timeout=60),
                     call.tap(lab.STAGE),
                     call.ui(lab.ERROR, lab.active(lab.OLD), lab.STAGE, timeout=60),
                     call.preset('GeoIP RU напрямую'), call.tap('Выбрать профиль'),
                     call.tap(lab.STAGE), call.tap('Подготовить'), call.tap('Отмена'),
                     call.shell('am force-stop app.velum'), call.active('VelumLab'),
                     call.tap('Подготовить обновление'), call.tap('Применить версию'),
                     call.shell('am force-stop app.velum'),
                     call.ui(lab.active(lab.NEW), lab.STAGE, timeout=60),
                     call.active('VelumLab'), call.tap('Подготовить возврат к стандартной версии'),
                     call.tap('Применить версию'), call.shell('am force-stop app.velum'),
                     call.ui(lab.active(lab.OLD), lab.STAGE, timeout=60),
                     call.active('VelumLab'), call.tunnels(0)):
            self.assertIn(step, timeline)

    def test_stale_fixture_fails_before_network_or_install(self):
        self.path.write_bytes(self.old)
        with self.assertRaisesRegex(Failure, 'Wrong GeoIP'):
            lab.run(self.args)
        self.e.sink.assert_not_called()
        self.e.install.assert_not_called()

    def test_missing_refusal_stops_before_activation_and_cleans_file(self):
        def observe(label, *args, **kwargs):
            if label == lab.ERROR:
                raise Failure('no error')
            return label

        self.e.ui.side_effect = observe
        with self.assertRaisesRegex(Failure, 'no error'):
            lab.run(self.args)
        path = '/sdcard/Download/' + self.e.pick.call_args.args[0]
        self.e.shell.assert_called_with(f'rm -f {path} && test ! -e {path}')
        self.e.preset.assert_not_called()

    def test_cancellation_must_leave_actual_routes_unchanged(self):
        def premature(label):
            if label == 'Отмена':
                self.version = lab.NEW
        self.e.tap.side_effect = premature
        with self.assertRaisesRegex(Failure, 'TCP witness'):
            lab.run(self.args)
        self.e.tunnels.assert_called_once_with(0)

    def test_no_effective_change_after_activation_is_a_failure(self):
        self.e.tap.side_effect = None
        with self.assertRaisesRegex(Failure, 'TCP witness'):
            lab.run(self.args)
        self.assertEqual(self.e.tunnels.call_count, 2)

    def test_rollback_must_revert_traffic_even_when_ui_claims_success(self):
        def sticky(label):
            if label == 'Применить версию':
                self.version = lab.NEW
        self.e.tap.side_effect = sticky
        with self.assertRaisesRegex(Failure, 'TCP witness'):
            lab.run(self.args)
        self.assertEqual(self.e.tunnels.call_count, 3)


if __name__ == '__main__':
    unittest.main()
