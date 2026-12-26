"""Offline checks for the isolated Linux lab's live GeoSite handover."""
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch


path = Path(__file__).resolve().parents[1] / 'test-linux-network.py'
spec = importlib.util.spec_from_file_location('lab', path)
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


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
