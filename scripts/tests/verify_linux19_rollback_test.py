"""Offline installer transactions. All filesystem and systemd operations are mocks."""
import importlib.util
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

script = Path(__file__).parents[1] / 'linux_service_installer.py'
spec = importlib.util.spec_from_file_location('offline_installer', script)
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


class RollbackTest(unittest.TestCase):
    def setUp(self):
        self.files = {}
        self.actions = []
        self.installed = False
        self.enabled = False
        self.args = SimpleNamespace(action='install', uid=1000, token_file='/fixture/token',
                                    bin_dir=None, interface='', no_start=True)

        def directory(path):
            folder = Mock(path=path)
            folder.exists.side_effect = lambda name: path / name in self.files
            folder.snapshot.side_effect = lambda name: self.files.get(path / name)
            if path == installer.CONFIG:
                folder.write.side_effect = OSError('token publication failed')
            return folder

        def run(argv, **kwargs):
            action = argv[1]
            self.actions.append(action)
            code, out, err = 0, '', ''
            if action == 'show' and self.installed:
                out = str(installer.UNIT)
            elif action == 'is-active':
                code = 3
            elif action == 'is-enabled':
                code = 1
                if self.installed:
                    err = 'injected systemctl failure: is-enabled'
            elif action == 'stop' and not self.installed:
                code, err = 5, 'Unit velum.service not loaded.'
            elif action in ('enable', 'disable'):
                self.enabled = action == 'enable'
            return SimpleNamespace(returncode=code, stdout=out, stderr=err)

        self.restore = Mock()
        adapter = patch.multiple(
            installer, Directory=directory, os=Mock(), subprocess=Mock(run=run),
            read_file=Mock(return_value=(b'a' * 64, 0o600)),
            tree=Mock(return_value=(Mock(), {name: (b'', 0o755) for name in installer.NAMES})),
            require_tun_cleanup=Mock(), RecoveryBackup=Mock(), clear_recovery=Mock(),
            restore_tree=self.restore, secrets=Mock(token_hex=lambda _: 'fixture'))
        adapter.start()
        self.addCleanup(adapter.stop)

    def test_first_install_can_restore_tree_before_unit_exists(self):
        with self.assertRaisesRegex(OSError, 'token publication failed'):
            installer.transact(self.args, script)
        self.restore.assert_called_once()

    def existing_installation(self):
        self.installed = self.enabled = True
        self.files[installer.BASE] = True
        self.files[installer.UNIT] = (installer.unit_bytes(True, ''), 0o644)
        self.files[installer.CONFIG] = True
        self.files[installer.CONFIG / 'token'] = (b'a' * 64, 0o600)

    def test_stop_reports_pending_tun_recovery(self):
        self.existing_installation()
        self.args.action = 'stop'
        installer.require_tun_cleanup.side_effect = installer.InstallError('pending recovery')
        with self.assertRaisesRegex(installer.InstallError, 'pending recovery'):
            installer.transact(self.args, script)
        self.assertIn('stop', self.actions)

    def test_uninstall_does_not_disable_service_after_failed_state_query(self):
        self.existing_installation()
        self.args.action = 'uninstall'
        installer.require_tun_cleanup.side_effect = installer.InstallError('pending recovery')
        with self.assertRaises(installer.InstallError):
            installer.transact(self.args, script)
        self.assertTrue(self.enabled, self.actions)
        self.assertNotIn('disable', self.actions)


if __name__ == '__main__':
    unittest.main()
