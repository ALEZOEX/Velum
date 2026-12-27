"""Offline checks for the isolated Linux lab's live GeoSite handover."""
import base64
import contextlib
import hashlib
import io
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, call, patch


path = Path(__file__).resolve().parents[1] / 'test-linux-network.py'
spec = importlib.util.spec_from_file_location('lab', path)
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class GeoRevisionTest(unittest.TestCase):
    def test_snapshots_reach_only_the_isolated_lab(self):
        with patch.object(lab.sys, 'platform', 'linux'), patch.object(lab, 'XRAY', Mock()), \
                patch.object(lab.os, 'readlink', return_value='host'), patch.object(lab.subprocess, 'run') as run, \
                patch.object(lab, 'isolated') as isolated, contextlib.redirect_stderr(io.StringIO()):
            for args in (['--geo-dir', 'other'], ['--sni-only'], ['--import-geo-api']):
                with self.assertRaises(SystemExit) as error:
                    lab.main(['--geo-snapshots', 'unused', *args])
                self.assertEqual(error.exception.code, 2)
            run.assert_not_called()
            isolated.assert_not_called()
            lab.main(['--geo-snapshots', 'fixture'])
            command = run.call_args.args[0]
            self.assertIn('--net', command)
            lab.main(command[command.index('--isolated'):])
            isolated.assert_called_once_with(0, None, False, 0, (), geo_snapshots=Path('fixture').resolve())

    def test_snapshot_rejects_stale_inventory_bad_bytes_and_wrong_install(self):
        with tempfile.TemporaryDirectory() as root:
            version, name = lab.GEO_REVIEWED, 'geoip:ru'
            path = Path(root) / version / 'geo/geoip/ru.json'
            path.parent.mkdir(parents=True)
            data = b'fixture'
            digest = hashlib.sha256(data).hexdigest()
            row = {'id': name, 'version': version, 'size': len(data), 'sha256': digest}
            stale = dict(row, version=lab.GEO_DEFAULT)
            installed = dict(row, installed=True, installedVersion=version, installedSha256=digest)
            for raw, inventory, result in [(data, stale, installed), (b'changed', row, installed),
                                           (data, row, dict(installed, installedVersion=lab.GEO_DEFAULT))]:
                path.write_bytes(raw)
                api = Mock(side_effect=[{'entries': [inventory]}, {'entries': [result]}])
                with self.assertRaises(AssertionError):
                    lab.import_geo_snapshot(api, Path(root), version, name)
                self.assertEqual(api.call_count, 1 if result == installed else 2)
            path.write_bytes(data)
            api = Mock(side_effect=[{'entries': [row]}, {'entries': [installed]}])
            lab.import_geo_snapshot(api, Path(root), version, name)
            self.assertEqual(api.call_args_list, [
                call('geodata?revision=' + version),
                call('geodata/import', {'id': name, 'revision': version, 'data': base64.b64encode(data).decode()})])
            self.assertEqual(path.read_bytes(), data)

    def test_only_explicit_selection_changes_both_routes(self):
        @contextlib.contextmanager
        def policy(label, *, settings):
            self.assertNotIn('geoRevision', settings)
            yield {'uri': 'local', 'settings': settings}

        running = {'state': 'running'}
        api = Mock(side_effect=[{'error': 'geosite:category-ads'}, running, running, running])
        tcp, udp = Mock(), Mock()
        with patch.object(lab, 'import_geo_snapshot') as install, patch.object(lab, 'print'):
            lab.check_geo_revisions(api, 'root', policy, tcp, udp, 'proxy', 'direct')
        self.assertEqual(install.call_args_list, [
            call(api, 'root', version, name) for version in (lab.GEO_DEFAULT, lab.GEO_REVIEWED)
            for name in ('geoip:ru', 'geosite:category-ads')])
        rejected, status, selected, rollback = api.call_args_list
        self.assertEqual(rejected, call('connect', selected.args[1], 400))
        self.assertEqual(status, call('status'))
        default = rollback.args[1]
        self.assertNotIn('geoRevision', default['settings'])
        self.assertEqual(selected, call('connect', dict(default, settings=dict(
            default['settings'], geoRevision=lab.GEO_REVIEWED))))
        self.assertEqual(rollback, call('connect', default))
        for index in range(5):
            added, removed = '2.27.74.17', '31.40.201.17'
            new = index == 3
            a, b = ('direct', removed) if new else (added, 'direct')
            self.assertEqual(udp.call_args_list[index*2:index*2+2], [
                call(a, address=added), call(b, address=removed)])
            self.assertEqual(tcp.call_args_list[index*6:index*6+6], [
                call(a, added), call(b, removed), call('direct' if new else 'proxy', host='probe.doubleclick.ne.jp'),
                call('proxy' if new else 'direct', host='probe.51.la'),
                call('direct', host='probe.doubleclick.net'), call('proxy', host='fixture.test')])


class GeoRecoveryTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.data = b'{"domain_suffix":["epicgames.com"]}'
        self.digest = hashlib.sha256(self.data).hexdigest()
        self.source = root / (self.digest + '.json')
        self.source.write_bytes(self.data)
        self.copy = root / 'lab' / self.source.name
        self.copy.parent.mkdir()
        lab.publish_lab_copy(self.copy, self.data)
        self.name = 'geosite:epicgames'

    def test_api_option_requires_files_and_reaches_only_the_isolated_lab(self):
        with patch.object(lab.sys, 'platform', 'linux'), patch.object(lab, 'XRAY', Mock()), \
                patch.object(lab.os, 'readlink', return_value='host'), patch.object(lab.subprocess, 'run') as run, \
                patch.object(lab, 'isolated') as isolated, contextlib.redirect_stderr(io.StringIO()):
            for args in ([], ['--geo-dir', 'unused', '--sni-only']):
                with self.assertRaises(SystemExit) as error:
                    lab.main(['--import-geo-api', *args])
                self.assertEqual(error.exception.code, 2)
            run.assert_not_called()
            isolated.assert_not_called()
            lab.main(['--geo-dir', str(self.source.parent), '--import-geo-api', '--game-geosite', 'riot'])
            command = run.call_args.args[0]
            self.assertIn('--net', command)
            lab.main(command[command.index('--isolated'):])
            isolated.assert_called_once_with(0, self.source.parent.resolve(), False, 0, ['riot'], import_geo_api=True)

    def test_import_sends_verified_bytes_and_uses_daemon_files_for_packet_tests(self):
        root = self.source.parent
        cache = root / 'velum-core-fixture' / 'geo'
        cache.mkdir(parents=True)
        sources = {'geoip:ru': b'{"cidr":["192.0.2.0/24"]}', self.name: self.data,
                   'geosite:riot': b'{"domain_suffix":["riotgames.com"]}'}
        entries = []
        expected = {}
        for name, data in sources.items():
            digest = hashlib.sha256(data).hexdigest()
            entries.append({'id': name, 'sha256': digest, 'installed': False})
            expected[name] = cache / (digest + '.json')
            (root / expected[name].name).write_bytes(data)

        def api(path, body=None, expected_status=200):
            if path == 'geodata' and body is None:
                return {'entries': entries}
            if expected_status == 400:
                self.assertEqual(body, {'id': 'https://invalid.test'})
                return {'error': 'unknown'}
            self.assertEqual(path, 'geodata/import')
            self.assertEqual(set(body), {'id', 'data'})
            name = body['id']
            raw = base64.b64decode(body['data'], validate=True)
            self.assertEqual(raw, sources[name])
            self.assertFalse(expected[name].exists())
            expected[name].write_bytes(raw)
            return {'entries': [{'id': name, 'installed': True, 'installedSha256': expected[name].stem}]}

        with patch.object(lab, 'publish_lab_copy') as publish:
            self.assertEqual(lab.prepare_geo(api, root, root, ['riot'], import_geo_api=True), expected)
            publish.assert_not_called()
            (root / expected['geoip:ru'].name).write_bytes(b'changed')
            with self.assertRaisesRegex(AssertionError, 'digest mismatch'):
                lab.prepare_geo(api, root, root, ['riot'], import_geo_api=True)

    def test_repair_imports_original_while_the_rejected_policy_is_inactive(self):
        responses = [
            {'entries': [{'id': self.name, 'installed': False, 'localError': 'integrity'}]},
            {'error': self.name}, {'state': 'running'}]

        def api(path, body=None, expected=200):
            if responses:
                return responses.pop(0)
            if path == 'connect':
                return {'state': 'running'}
            self.assertEqual(path, 'geodata/import')
            self.assertNotEqual(self.copy.read_bytes(), self.data)
            self.assertEqual(body, {'id': self.name, 'data': base64.b64encode(self.data).decode('ascii')})
            self.copy.write_bytes(self.data)
            return {'entries': [{'id': self.name, 'installed': True, 'installedSha256': self.digest}]}

        tcp = Mock()
        with patch.object(lab, 'print'):
            lab.check_geo_recovery(api, self.copy, tcp, 'proxy', 'direct', import_geo_api=True)
        self.assertEqual([call.args[0] for call in tcp.call_args_list], ['direct', 'proxy', 'proxy', 'direct'])
        self.assertEqual(self.copy.read_bytes(), self.data)

    def test_repair_retries_the_rejected_policy_and_reverses_both_routes(self):
        events = []
        requests = []

        def api(path, body=None, expected=200):
            self.assertEqual(self.source.read_bytes(), self.data)
            data = self.copy.read_bytes()
            self.assertEqual(len(data), len(self.data))
            self.assertTrue(json.loads(data))
            events.append((path, expected, data == self.data))
            if path == 'geodata':
                if body is None:
                    return {'entries': [{'id': self.name, 'installed': False, 'localError': 'integrity'}]}
                self.assertEqual(body, {'id': self.name})
                return {'entries': [{'id': self.name, 'installed': True, 'installedSha256': self.digest}]}
            if path == 'connect':
                requests.append(json.dumps(body, sort_keys=True))
                if expected == 400:
                    return {'error': self.name}
            return {'state': 'running'}

        def tcp(peer, host):
            events.append((host, peer, self.copy.read_bytes() == self.data))

        with patch.object(lab, 'print'):
            lab.check_geo_recovery(api, self.copy, tcp, 'proxy', 'direct')
        self.assertEqual(requests[0], requests[1])
        self.assertEqual(events, [
            ('geodata', 200, False), ('connect', 400, False), ('status', 200, False),
            ('store.epicgames.com', 'direct', False), ('fakeepicgames.com', 'proxy', False),
            ('geodata', 200, True), ('connect', 200, True),
            ('store.epicgames.com', 'proxy', True), ('fakeepicgames.com', 'direct', True)])

    def test_failed_import_aborts_retry_and_restores_private_copy(self):
        api = Mock(side_effect=[
            {'entries': [{'id': self.name, 'installed': False, 'localError': 'integrity'}]},
            {'error': self.name}, {'state': 'running'}, AssertionError('import failed')])
        tcp = Mock()
        with self.assertRaisesRegex(AssertionError, 'import failed'):
            lab.check_geo_recovery(api, self.copy, tcp, 'proxy', 'direct', import_geo_api=True)
        self.assertEqual([call.args[0] for call in api.call_args_list],
                         ['geodata', 'connect', 'status', 'geodata/import'])
        self.assertEqual(tcp.call_count, 2)
        self.assertEqual(self.copy.read_bytes(), self.data)

    def test_failed_inventory_check_restores_private_copy_without_retry(self):
        api = Mock(return_value={'entries': [{'id': self.name, 'installed': False, 'localError': 'cache'}]})
        tcp = Mock()
        with self.assertRaises(AssertionError):
            lab.check_geo_recovery(api, self.copy, tcp, 'proxy', 'direct')
        api.assert_called_once_with('geodata')
        tcp.assert_not_called()
        self.assertEqual(self.copy.read_bytes(), self.data)
        self.assertEqual(self.copy.stat().st_mode & 0o777, 0o600)

    def test_publication_replaces_links_without_touching_input(self):
        for link in (self.copy.symlink_to, self.copy.hardlink_to):
            self.copy.unlink()
            link(self.source)
            lab.publish_lab_copy(self.copy, b'changed')
            self.assertFalse(self.copy.samefile(self.source))
            self.assertEqual(self.copy.read_bytes(), b'changed')
            self.assertEqual(self.source.read_bytes(), self.data)


if __name__ == '__main__':
    unittest.main()
