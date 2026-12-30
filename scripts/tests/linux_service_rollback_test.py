"""Offline installer transactions. All filesystem and systemd operations are mocks."""
import importlib.util
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, Mock, patch

script = Path(__file__).parents[1] / 'linux_service_installer.py'
spec = importlib.util.spec_from_file_location('offline_installer', script)
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


class RollbackTest(unittest.TestCase):
    def setUp(self):
        self.files = {}
        self.show_override = {}
        self.actions = []
        self.installed = False
        self.fail_after_publish = False
        self.fail_token = True
        self.enabled = False
        self.active_query = (3, 'inactive', '')
        self.enabled_query = (1, '', 'injected systemctl failure: is-enabled')
        self.args = SimpleNamespace(action='install', uid=1000, gid=1001, token_file='/fixture/token',
                                    bin_dir=None, interface='', no_start=True)

        def directory(path):
            folder = Mock(path=path)
            folder.exists.side_effect = lambda name: path / name in self.files
            folder.snapshot.side_effect = lambda name: self.files.get(path / name)
            if path == installer.CONFIG and self.fail_token:
                folder.write.side_effect = OSError('token publication failed')
            if path == installer.UNIT.parent:
                def unlink(name, *, dir_fd):
                    self.assertIs(dir_fd, folder.fd)
                    del self.files[path / name]
                installer.os.unlink.side_effect = unlink
                def publish(name, data, mode):
                    self.files[path / name] = (data, mode)
                    self.installed = True
                    if self.fail_after_publish:
                        raise OSError('unit fsync failed')
                folder.write.side_effect = publish
            return folder

        def run(argv, **kwargs):
            action = argv[1]
            self.actions.append(action)
            code, out, err = 0, '', ''
            if action == 'show':
                path = installer.UNIT.parent / argv[-1]
                fragment, state = (path, 'loaded') if path in self.files else ('', 'not-found')
                out = f'FragmentPath={fragment}\nLoadState={state}\nDropInPaths='
                out = self.show_override.get(argv[-1], out)
            elif action == 'is-active':
                code, out, err = self.active_query
            elif action == 'is-enabled':
                code, out, err = self.enabled_query
            elif action == 'stop' and not self.installed:
                code, err = 5, 'Unit velum.service not loaded.'
            elif action in ('enable', 'disable'):
                self.enabled = action == 'enable'
            return SimpleNamespace(returncode=code, stdout=out, stderr=err)

        self.verify_owner_path = installer.verify_owner_path
        self.restore = Mock()
        adapter = patch.multiple(
            installer, Directory=directory, os=Mock(), subprocess=Mock(run=run),
            read_file=Mock(side_effect=lambda path, **kw: (
                b'#!/usr/bin/python3 -IS\n' if Path(path).name == installer.GUARD else b'a' * 64, 0o600)),
            tree=Mock(return_value=(Mock(), {name: (b'', 0o755) for name in installer.NAMES - {'manifest.json'}})),
            guard_lease=Mock(), require_guard_disabled=Mock(),
            verify_owner_path=Mock(), require_tun_cleanup=Mock(), RecoveryBackup=Mock(), clear_recovery=Mock(),
            restore_tree=self.restore, ready=Mock(), socket=MagicMock(), secrets=Mock(token_hex=lambda _: 'fixture'))
        adapter.start()
        self.addCleanup(adapter.stop)

    def test_first_install_can_restore_tree_before_unit_exists(self):
        with self.assertRaisesRegex(OSError, 'token publication failed'):
            installer.transact(self.args, script)
        self.restore.assert_called_once()
        self.assertEqual(self.actions, ['show', 'show', 'show'])
        installer.clear_recovery.assert_called_once()

    def test_first_install_undoes_published_unit_after_directory_sync_failure(self):
        self.fail_token = False
        self.fail_after_publish = True
        with self.assertRaisesRegex(OSError, 'unit fsync failed'):
            installer.transact(self.args, script)
        self.assertEqual(self.actions, ['show', 'show', 'show', 'daemon-reload'])
        self.assertEqual(self.files, {})
        self.restore.assert_called_once()

    def test_post_reload_rejection_does_not_control_unverified_unit(self):
        self.fail_token = self.args.no_start = False
        run = installer.subprocess.run
        def add_override(argv, **kwargs):
            if argv[1] == 'daemon-reload':
                self.show_override[installer.OWNER_SERVICE] = 'DropInPaths=/run/override.conf'
            return run(argv, **kwargs)
        installer.subprocess.run = add_override
        with self.assertRaisesRegex(installer.InstallError, 'without drop-ins'):
            installer.transact(self.args, script)
        self.assertEqual([x for x in self.actions if x != 'show'], ['daemon-reload'] * 2)
        self.assertEqual(self.files, {})
        self.restore.assert_called_once()
        installer.clear_recovery.assert_called_once()

    def test_interrupted_enable_reverses_enablement_without_stopping(self):
        self.fail_token = self.args.no_start = False
        run = installer.subprocess.run
        def interrupt(argv, **kwargs):
            result = run(argv, **kwargs)
            if argv[1] == 'enable':
                raise OSError('interrupted during enable')
            return result
        installer.subprocess.run = interrupt
        with self.assertRaisesRegex(OSError, 'interrupted during enable'):
            installer.transact(self.args, script)
        self.assertEqual([x for x in self.actions if x != 'show'],
                         ['daemon-reload', 'enable', 'disable', 'daemon-reload'])
        self.assertFalse(self.enabled)
        self.assertEqual(self.files, {})

    def test_interrupted_first_start_stops_verified_service_and_disables_it(self):
        self.fail_token = self.args.no_start = False
        run = installer.subprocess.run
        def interrupt(argv, **kwargs):
            result = run(argv, **kwargs)
            if argv[1] == 'start':
                raise OSError('interrupted during start')
            return result
        installer.subprocess.run = interrupt
        with self.assertRaisesRegex(OSError, 'interrupted during start'):
            installer.transact(self.args, script)
        self.assertEqual([x for x in self.actions if x != 'show'],
                         ['daemon-reload', 'enable', 'reset-failed', 'start',
                          'stop', 'disable', 'daemon-reload', 'reset-failed'])
        self.assertFalse(self.enabled)
        self.assertEqual(self.files, {})

    def test_interrupted_stop_rechecks_and_restores_active_install(self):
        self.existing_installation()
        self.active_query = (0, 'active', '')
        self.enabled_query = (0, 'enabled', '')
        run = installer.subprocess.run
        def interrupt(argv, **kwargs):
            result = run(argv, **kwargs)
            if argv[1] == 'stop' and self.actions.count('stop') == 1:
                raise OSError('interrupted during stop')
            return result
        installer.subprocess.run = interrupt
        with self.assertRaisesRegex(OSError, 'interrupted during stop'):
            installer.transact(self.args, script)
        self.assertEqual(self.actions.count('stop'), 2)
        self.assertEqual(self.actions[-1], 'start')
        installer.ready.assert_called_once()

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
        with self.assertRaisesRegex(installer.InstallError, 'is-enabled'):
            installer.transact(self.args, script)
        self.assertTrue(self.enabled, self.actions)
        self.assertEqual(self.actions, ['show', 'show', 'show', 'is-active', 'is-enabled'])
        installer.RecoveryBackup.assert_not_called()

    def test_update_rejects_ambiguous_enablement_before_staging(self):
        self.existing_installation()
        for result in [(1, '', ''), (1, 'masked', ''), (0, 'enabled-runtime', ''),
                       (1, 'enabled', ''), (1, 'disabled', 'query failed')]:
            with self.subTest(result=result):
                self.actions.clear()
                self.enabled_query = result
                with self.assertRaisesRegex(installer.InstallError, 'is-enabled'):
                    installer.transact(self.args, script)
                self.assertEqual(self.actions, ['show', 'show', 'show', 'is-active', 'is-enabled'])
                installer.os.mkdir.assert_not_called()
                installer.os.rename.assert_not_called()

    def test_update_rejects_failed_or_transitional_activity_queries(self):
        self.existing_installation()
        for result in [(1, '', 'query failed'), (3, 'activating', ''), (0, 'inactive', '')]:
            with self.subTest(result=result):
                self.actions.clear()
                self.active_query = result
                with self.assertRaisesRegex(installer.InstallError, 'is-active'):
                    installer.transact(self.args, script)
                self.assertEqual(self.actions, ['show', 'show', 'show', 'is-active'])
                installer.os.mkdir.assert_not_called()

    def test_failed_upgrade_restores_previous_active_and_enabled_states(self):
        self.existing_installation()
        for active in (False, True):
            for enabled in (False, True):
                with self.subTest(active=active, enabled=enabled):
                    self.actions.clear()
                    self.enabled = enabled
                    self.active_query = (0, 'active', '') if active else (3, 'inactive', '')
                    self.enabled_query = (0, 'enabled', '') if enabled else (1, 'disabled', '')
                    with self.assertRaisesRegex(OSError, 'token publication failed'):
                        installer.transact(self.args, script)
                    self.assertIn('stop', self.actions)
                    self.assertEqual('start' in self.actions, active)
                    self.assertNotIn('disable', self.actions)
                    self.assertNotIn('enable', self.actions)
                    self.assertEqual(self.enabled, enabled)

    def test_owner_overrides_and_vendor_fragments_block_install_before_publication(self):
        for name in ('velum-owner.socket', 'velum-owner.service'):
            for properties in ('LoadState=loaded\nFragmentPath=/usr/lib/systemd/system/' + name + '\nDropInPaths=',
                               'LoadState=not-found\nFragmentPath=\nDropInPaths=/run/override.conf',
                               'LoadState=masked\nFragmentPath=\nDropInPaths='):
                with self.subTest(name=name, properties=properties):
                    self.show_override = {name: properties}
                    with self.assertRaisesRegex(installer.InstallError, name):
                        installer.transact(self.args, script)
                    self.assertEqual(set(self.actions), {'show'})
                    installer.os.mkdir.assert_not_called()

    def test_owner_socket_requires_private_directory_and_known_socket(self):
        self.files[installer.OWNER_PATH] = True
        directory = SimpleNamespace(st_mode=0o40700, st_gid=0)
        node = SimpleNamespace(st_mode=0o140600, st_uid=0, st_gid=0, st_nlink=1)
        installer.os.fstat.return_value = directory
        installer.os.stat.return_value = node
        self.verify_owner_path(True)
        with self.assertRaisesRegex(installer.InstallError, 'unsafe socket'):
            self.verify_owner_path(False)
        node.st_mode = 0o100600
        with self.assertRaisesRegex(installer.InstallError, 'unsafe socket'):
            self.verify_owner_path(True)
        directory.st_mode = 0o40755
        with self.assertRaisesRegex(installer.InstallError, 'socket directory'):
            self.verify_owner_path(True)

    def test_invalid_owner_identity_never_publishes_files(self):
        for uid, gid in [(0, 1000), (1000, 0), (1000, -1), ('1000', 1000), (True, 1)]:
            self.args.uid, self.args.gid = uid, gid
            with self.assertRaisesRegex(installer.InstallError, 'primary group'):
                installer.transact(self.args, script)
        installer.os.mkdir.assert_not_called()

    def test_clean_stop_checks_recovery_after_stopping(self):
        self.existing_installation()
        self.args.action = 'stop'
        installer.require_tun_cleanup.side_effect = lambda: self.actions.append('cleanup')
        installer.transact(self.args, script)
        self.assertEqual(self.actions, ['show', 'show', 'show', 'stop', 'cleanup'])


if __name__ == '__main__':
    unittest.main()
