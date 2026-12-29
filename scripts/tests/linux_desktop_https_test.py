"""Synthetic fixtures only. No listener, mount, certificate or route is created."""
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


def load(path):
    spec = importlib.util.spec_from_file_location('desktop_lab', Path(__file__).parents[1] / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ui = load('test-linux-desktop-ui.py')
lab = load('testdata/linux-desktop-https.py')


class DesktopSubscriptionTest(unittest.TestCase):
    def test_gui_status_check_has_loopback_before_any_fixture_listeners(self):
        order = []

        def verify_start():
            order.append('console')
            raise RuntimeError('stop before constructing any servers')

        with patch.object(lab, 'snapshot', return_value=({}, {})), \
                patch.object(lab, 'prepare', side_effect=lambda *, traffic: order.append(
                    'tun' if traffic else 'lo')), \
                self.assertRaisesRegex(RuntimeError, 'stop before constructing'):
            with lab.peers(Path('/unused'), before_listen=verify_start):
                self.fail('unexpected network listener')
        self.assertEqual(order, ['lo', 'console'])

    def test_isolation_precedes_gtk_and_the_provider(self):
        for isolated in (False, True):
            with self.subTest(isolated=isolated), \
                    patch.object(ui.sys, 'argv', ['test', '--bundle', '/bundle',
                                                  '--subscription-catalog', '/geo']), \
                    patch.object(ui, 'check_isolation',
                                 side_effect=None if isolated else ui.Failure('unsafe namespace')), \
                    patch.object(ui.os, 'getpid', return_value=45), \
                    patch.object(ui, 'process') as child, patch.object(ui, 'subscription') as feed, \
                    self.assertRaisesRegex(ui.Failure, 'namespace init' if isolated else 'unsafe namespace'):
                ui.main()
            child.assert_not_called()
            feed.assert_not_called()

    def test_mount_propagation_checked_before_any_mutation(self):
        for modes in ([b'shared'], [b'private', b'slave'], [b'private', b'private,shared']):
            with self.subTest(modes=modes), patch.object(lab.os, 'getpid', return_value=1), \
                    patch.dict(lab.os.environ, XDG_RUNTIME_DIR='/run/ui'), \
                    patch.object(Path, 'resolve', autospec=True, side_effect=lambda path, **kw: path), \
                    patch.object(Path, 'is_file', return_value=True), \
                    patch.object(lab.subprocess, 'check_output', side_effect=modes), \
                    patch.object(lab, 'command') as command, self.assertRaises(ValueError):
                lab.prepare()
            command.assert_not_called()

    def test_both_fixture_addresses_must_be_local(self):
        for dev, kind in (('lo', 'local'), ('lo', 'unicast'), ('eth0', 'local')):
            with patch.object(lab.subprocess, 'check_output', return_value=json.dumps(
                    [{'dev': dev, 'type': kind}])):
                self.assertEqual(lab.local(lab.ADDRESS), dev == 'lo' and kind == 'local')

    def test_wrong_digest_link_or_missing_fixture_never_reaches_network_setup(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(lab, 'prepare') as prepare:
            root = Path(tmp)
            (root / 'geoip').mkdir()
            path = root / 'geoip' / 'ru.json'
            for mode in ('missing', 'wrong digest', 'link'):
                if mode == 'wrong digest':
                    path.write_bytes(b'wrong')
                elif mode == 'link':
                    path.rename(root / 'other')
                    path.symlink_to(root / 'other')
                with self.subTest(mode=mode), self.assertRaises(ValueError), lab.peers(root):
                    self.fail('accepted invalid catalog')
            prepare.assert_not_called()

    def test_only_expected_snapshot_and_matching_inventory(self):
        data = {key: key.encode() for key in ('geoip:ru', 'geosite:epicgames')}
        pins = {k: hashlib.sha256(v).hexdigest() for k, v in data.items()}
        with tempfile.TemporaryDirectory() as tmp, patch.dict(lab.CATALOG, PINS=pins, TOTAL=2), \
                patch.object(lab.runpy, 'run_path', return_value={'catalog': lambda: ('revision', pins)}):
            root = Path(tmp)
            files = {}
            rows = []
            for name, value in data.items():
                target = name.replace(':', '/') + '.json'
                (root / target).parent.mkdir()
                (root / target).write_bytes(value)
                files['/MetaCubeX/meta-rules-dat/revision/geo/' + target] = pins[name]
                rows.append(dict(id=name, installed=False, updateAvailable=False))
            self.assertEqual(lab.snapshot(root), (files, {pins[k]: v for k, v in data.items()}))
            with patch.object(lab, 'get', return_value=dict(entries=rows)):
                self.assertTrue(lab.inventory(False))
                self.assertFalse(lab.inventory(True))
                rows[0].update(installed=True, installedSha256=pins[rows[0]['id']])
                self.assertFalse(lab.inventory(False))
                self.assertFalse(lab.inventory(True))
                rows[1].update(installed=True, installedSha256=pins[rows[1]['id']])
                self.assertTrue(lab.inventory(True))
                rows[1].update(installedSha256='wrong')
                self.assertFalse(lab.inventory(True))
                rows[1] = rows[0]
                self.assertFalse(lab.inventory(True))


if __name__ == '__main__':
    unittest.main()
