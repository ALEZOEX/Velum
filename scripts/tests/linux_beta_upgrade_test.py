"""Offline Linux service transactions with inert preview payloads."""
import hashlib
import importlib.util
import json
import subprocess
import xml.etree.ElementTree as ET
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock


class BetaUpgradeTest(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        source = Path(__file__).resolve().parents[1] / 'linux_service_installer.py'
        spec = importlib.util.spec_from_file_location('installer', source)
        service = self.service = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(service)
        service.BASE = self.root / 'lib/velum'
        service.CONFIG = self.root / 'config/velum'
        service.UNIT = self.root / 'units/velum.service'
        service.POLICY = self.root / 'policies/app.velum.service.policy'
        for target in (service.BASE, service.CONFIG, service.UNIT, service.POLICY):
            target.parent.mkdir()

        # Replace host ownership and system operations on this private module only.
        def open_fixture(path, owners=(0,), source=False):
            Path(path).relative_to(self.root)
            return os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)

        service.open_dir = open_fixture
        service.check_info = Mock()
        service.check_acl = Mock()
        service.systemctl = Mock()
        service.verify_unit_fragment = Mock()
        service.verify_owner_path = Mock()
        service.service_state = Mock(return_value=(True, True))
        service.require_tun_cleanup = Mock()
        self.guard_lease = service.guard_lease
        service.guard_lease = Mock()
        service.GUARD_RUN = self.root / 'velum-guard'
        service.subprocess = SimpleNamespace(run=Mock(side_effect=FileNotFoundError),
                                             SubprocessError=subprocess.SubprocessError)
        token = self.root / 'client/token'
        token.parent.mkdir()
        token.write_bytes(b'a' * 64 + b'\n')
        token.chmod(0o600)
        self.args = SimpleNamespace(action='install', uid=1000, gid=1001, interface=None,
                                    token_file=token, no_start=True, bin_dir=None)

    def bundle(self, version):
        root = self.root / version / 'bundle'
        script = root / 'scripts/linux_service_installer.py'
        for name, path in self.service.layout(script).items():
            path.parent.mkdir(parents=True, exist_ok=True)
            header = '#!/usr/bin/python3 -IS\n' if name == self.service.GUARD else ''
            path.write_text(f'{header}{version} {name}')
            path.chmod(0o644 if name.endswith('.policy') else 0o755)
        return script

    def test_installed_reinstall_then_explicit_bundle_upgrade(self):
        service = self.service
        old = self.bundle('preview.1')
        new = self.bundle('preview.2')
        profile = self.args.token_file.parent / 'profile.json'
        profile.write_bytes(b'{"name":"saved"}')
        service.transact(self.args, old)
        extra = service.CONFIG / 'local-data'
        extra.write_bytes(b'keep')
        service.transact(self.args, service.BASE / 'linux_service_installer.py')
        self.assertEqual((service.BASE / 'velumd').read_text(), 'preview.1 velumd')

        service.transact(self.args, new)
        for name, source in service.layout(new).items():
            installed = service.BASE / name
            self.assertEqual(installed.read_bytes(), source.read_bytes())
            self.assertEqual(installed.stat().st_mode & 0o777, source.stat().st_mode & 0o777)
        self.assertEqual(service.POLICY.read_bytes(), (service.BASE / service.POLICY.name).read_bytes())
        self.assertEqual(profile.read_bytes(), b'{"name":"saved"}')
        self.assertEqual(extra.read_bytes(), b'keep')
        self.assertEqual(self.args.token_file.read_bytes(), b'a' * 64 + b'\n')
        self.assertEqual(service.subprocess.run.call_count, 2)
        for call in service.subprocess.run.call_args_list:
            self.assertEqual(call.args[0], ['nft', '-jan', 'list', 'tables', 'inet'])


    def test_busy_guard_lease_preserves_installed_helper_and_service(self):
        service = self.service
        bundle = self.bundle('new')
        service.transact(self.args, bundle)
        service.systemctl.reset_mock()
        service.guard_lease = self.guard_lease
        namespace = self.root / 'namespace'
        namespace.touch()
        service.open = lambda path, *args, **kwargs: open(namespace, *args, **kwargs)
        service.os = SimpleNamespace(**vars(os))
        service.os.stat = lambda path, **kw: os.stat(namespace if path == '/proc/1/ns/net' else path, **kw)
        with namespace.open('rb') as guard:
            service.fcntl.flock(guard, service.fcntl.LOCK_EX | service.fcntl.LOCK_NB)
            for action in ('install', 'uninstall'):
                self.args.action = action
                with self.assertRaisesRegex(service.InstallError, 'in progress'):
                    service.transact(self.args, bundle)
        service.systemctl.assert_not_called()
        self.assertTrue((service.BASE / service.GUARD).exists())

    def test_guard_action_requires_active_admin_each_time(self):
        policy = Path(__file__).resolve().parents[2] / 'packaging/linux/app.velum.service.policy'
        root = ET.parse(policy).getroot()
        guard, = root.findall("action[@id='app.velum.guard.control']")
        self.assertEqual({element.tag: element.text for element in guard.find('defaults')},
                         {'allow_any': 'no', 'allow_inactive': 'no', 'allow_active': 'auth_admin'})
        annotation, = guard.findall('annotate')
        self.assertEqual(annotation.get('key'), 'org.freedesktop.policykit.exec.path')
        self.assertEqual(annotation.text, '/usr/local/lib/velum/velum_guard.py')
        self.assertEqual([a.text for a in root.findall('action/annotate')
                          if a.get('key') == annotation.get('key') and a.text == annotation.text],
                         [annotation.text])

    def test_previous_owner_unit_upgrade_and_guard_rollback(self):
        service = self.service
        old, new = self.bundle('old'), self.bundle('new')
        service.transact(self.args, old)
        guard = service.BASE / service.GUARD
        guard.unlink()
        manifest = service.BASE / 'manifest.json'
        data = json.loads(manifest.read_bytes())
        del data['files'][service.GUARD]
        manifest.write_text(json.dumps(data))
        old_unit = service.unit_bytes(True, 'lo', owner_uid=1000, guard=False)
        service.UNIT.write_bytes(old_unit)
        self.args.interface = None
        source = service.layout(new)[service.GUARD]
        source.chmod(0o644)
        safe_source = source.read_bytes()
        source.write_bytes(b'#!/usr/bin/python3\n')
        with self.assertRaisesRegex(service.InstallError, 'isolated Python'):
            service.transact(self.args, new)
        self.assertFalse(guard.exists())
        source.write_bytes(safe_source)
        def fail_reload(command, *args):
            if command == 'daemon-reload':
                service.systemctl.side_effect = None
                raise OSError('injected reload failure')
        service.ready = Mock()
        service.systemctl.side_effect = fail_reload
        with self.assertRaisesRegex(OSError, 'injected reload'):
            service.transact(self.args, new)
        self.assertFalse(guard.exists())
        self.assertEqual(json.loads(manifest.read_bytes()), data)
        self.assertEqual(service.UNIT.read_bytes(), old_unit)
        self.assertEqual(service.POLICY.read_bytes(), service.layout(old)[service.POLICY.name].read_bytes())
        service.transact(self.args, new)
        self.assertEqual(guard.stat().st_mode & 0o777, 0o755)
        self.assertEqual(guard.read_bytes(), source.read_bytes())
        self.assertEqual(json.loads(manifest.read_bytes())['files'][service.GUARD],
                         hashlib.sha256(source.read_bytes()).hexdigest())
        self.assertEqual(service.UNIT.read_bytes(), service.unit_bytes(True, 'lo', owner_uid=1000))
        guard.write_bytes(b'changed')
        with self.assertRaisesRegex(service.InstallError, 'differs from ownership manifest'):
            service.transact(self.args, new)
        manifest.unlink()
        with self.assertRaisesRegex(service.InstallError, 'unowned Kill Switch'):
            service.transact(self.args, new)

    def test_guard_state_blocks_update_and_uninstall_before_stop(self):
        service = self.service
        bundle = self.bundle('new')
        service.transact(self.args, bundle)
        service.systemctl.reset_mock()
        service.GUARD_RUN.mkdir(mode=0o700)
        journal = service.GUARD_RUN / 'net-1-2.json'
        journal.write_bytes(b'unknown journal')
        for action in ('install', 'uninstall'):
            self.args.action = action
            with self.assertRaisesRegex(service.InstallError, 'Unresolved Velum Kill Switch'):
                service.transact(self.args, bundle)
        self.assertEqual(journal.read_bytes(), b'unknown journal')
        journal.unlink()
        marker = service.GUARD_RUN / 'nft-used'
        marker.touch(mode=0o600)
        with self.assertRaisesRegex(service.InstallError, 'Restore nft'):
            service.transact(self.args, bundle)
        service.subprocess.run.side_effect = subprocess.TimeoutExpired('nft', 5)
        with self.assertRaisesRegex(service.InstallError, 'Cannot verify'):
            service.transact(self.args, bundle)
        service.subprocess.run.side_effect = None
        service.subprocess.run.return_value = SimpleNamespace(stdout=b'{}', stderr=b'')
        with self.assertRaisesRegex(service.InstallError, 'Cannot verify'):
            service.transact(self.args, bundle)
        marker.unlink()
        tables = [{'metainfo': {}}, {'table': {'family': 'inet', 'name': 'velum_guard'}}]
        service.subprocess.run.return_value.stdout = json.dumps({'nftables': tables})
        with self.assertRaisesRegex(service.InstallError, 'table still present'):
            service.transact(self.args, bundle)
        service.systemctl.assert_not_called()
        self.assertTrue((service.BASE / service.GUARD).exists())
        tables[1]['table']['name'] = 'another'
        service.subprocess.run.return_value.stdout = json.dumps({'nftables': tables})
        service.transact(self.args, bundle)
        self.assertFalse(service.BASE.exists())

    def test_owner_socket_activation_and_sandbox(self):
        service = self.service
        service.transact(self.args, self.bundle('new'))
        main = service.UNIT.read_text().splitlines()
        for line in ('RuntimeDirectory=velum velum-tun velum-guard', 'RuntimeDirectoryMode=0700',
                     'RuntimeDirectoryPreserve=yes', 'ProtectSystem=strict',
                     'Environment=VELUM_OWNER_UID=1000', 'Requires=velum-owner.socket',
                     'After=velum-owner.socket', 'CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW',
                     'AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW'):
            self.assertIn(line, main)
        socket = (service.UNIT.parent / 'velum-owner.socket').read_text().splitlines()
        helper = (service.UNIT.parent / 'velum-owner.service').read_text().splitlines()
        self.assertEqual([x for x in socket if x.startswith('Listen')],
                         ['ListenSequentialPacket=/run/velum-owner/lookup.sock'])
        for unit in (socket, helper):
            self.assertNotIn('[Install]', unit)
            self.assertIn('PartOf=velum.service', unit)
        for line in ('SocketUser=root', 'SocketGroup=root', 'SocketMode=0600', 'DirectoryMode=0700',
                     'RemoveOnStop=yes', 'Accept=no'):
            self.assertIn(line, socket)
        for line in ('User=1000', 'Group=1001', 'BindsTo=velum-owner.socket',
                     'ExecStart=/usr/local/lib/velum/velumd --socket-owner',
                     'NoNewPrivileges=yes', 'ProtectSystem=strict', 'ProtectHome=yes',
                     'CapabilityBoundingSet=', 'AmbientCapabilities=', 'RestrictAddressFamilies=AF_UNIX',
                     'SystemCallFilter=~ptrace process_vm_readv process_vm_writev'):
            self.assertIn(line, helper)
        self.assertFalse(any('CAP_' in line or 'token' in line for line in helper))
        self.assertFalse(any(call.args[0] in ('enable', 'start') for call in service.systemctl.call_args_list))

    def test_foreign_or_missing_owner_units_block_install_and_uninstall(self):
        service = self.service
        bundle = self.bundle('new')
        helper = service.UNIT.parent / 'velum-owner.service'
        helper.write_bytes(b'foreign')
        with self.assertRaisesRegex(service.InstallError, 'Unowned'):
            service.transact(self.args, bundle)
        self.assertEqual(helper.read_bytes(), b'foreign')
        service.systemctl.assert_not_called()
        helper.unlink()
        service.transact(self.args, bundle)
        service.systemctl.reset_mock()
        original = helper.read_bytes()
        for replacement in (None, original.replace(b'User=1000', b'User=0'),
                            original.replace(b'Group=1001', b'Group=1002')):
            helper.unlink(missing_ok=True)
            if replacement:
                helper.write_bytes(replacement)
            for action in ('install', 'uninstall', 'start'):
                self.args.action = action
                with self.assertRaisesRegex(service.InstallError, 'Unowned'):
                    service.transact(self.args, bundle)
                self.assertEqual(helper.read_bytes() if helper.exists() else None, replacement)
        service.systemctl.assert_not_called()

    def test_unit_appearing_during_publication_is_not_adopted_or_removed(self):
        service = self.service
        bundle = self.bundle('new')
        helper = service.UNIT.parent / service.OWNER_SOCKET
        expected, mode = service.owner_units(self.args.uid, self.args.gid)[helper.name]
        write = service.Directory.write
        def concurrent_write(directory, name, *values):
            write(directory, name, *values)
            if directory.path == service.UNIT.parent and name == service.UNIT.name:
                helper.write_bytes(expected)
                helper.chmod(mode)
        service.Directory.write = concurrent_write
        with self.assertRaisesRegex(service.InstallError, 'ROLLBACK INCOMPLETE.*Unit changed'):
            service.transact(self.args, bundle)
        self.assertEqual(helper.read_bytes(), expected)
        self.assertFalse((helper.parent / service.OWNER_SERVICE).exists())
        service.systemctl.assert_not_called()

    def test_changed_unit_during_removal_is_preserved(self):
        service = self.service
        bundle = self.bundle('new')
        service.transact(self.args, bundle)
        helper = service.UNIT.parent / service.OWNER_SOCKET
        self.args.action = 'uninstall'
        service.systemctl.reset_mock()
        service.os = SimpleNamespace(**vars(os))
        def concurrent_change(name, **kwargs):
            os.unlink(name, **kwargs)
            if name == service.UNIT.name:
                helper.write_bytes(b'changed during removal')
        service.os.unlink = concurrent_change
        with self.assertRaisesRegex(service.InstallError, 'UNINSTALL ROLLBACK INCOMPLETE.*Unit changed'):
            service.transact(self.args, bundle)
        self.assertEqual(helper.read_bytes(), b'changed during removal')
        self.assertFalse(any(call.args[0] == 'start' for call in service.systemctl.call_args_list))

    def test_changed_helper_blocks_rollback_and_preserves_originals(self):
        service = self.service
        bundle = self.bundle('new')
        service.transact(self.args, bundle)
        helper = service.UNIT.parent / 'velum-owner.service'
        original = helper.read_bytes()
        def replace_during_reload(*args, **kwargs):
            if args[0] == 'daemon-reload':
                helper.write_bytes(b'changed during reload')
                raise OSError('injected reload failure')
        service.systemctl.side_effect = replace_during_reload
        self.args.gid = 1002
        with self.assertRaisesRegex(service.InstallError, 'ROLLBACK INCOMPLETE.*Unit changed'):
            service.transact(self.args, bundle)
        self.assertEqual(helper.read_bytes(), b'changed during reload')
        backup, = service.CONFIG.parent.glob('.velum-recovery-*')
        self.assertEqual((backup / helper.name).read_bytes(), original)
        self.assertEqual((backup / helper.name).stat().st_mode & 0o777, 0o600)
        self.assertFalse(any(call.args[0] == 'start' for call in service.systemctl.call_args_list))

    def test_legacy_migration_and_rollback_preserve_exact_unit_set(self):
        service = self.service
        bundle = self.bundle('new')
        service.transact(self.args, bundle)
        service.UNIT.write_bytes(service.unit_bytes(True, 'lo'))
        helpers = [service.UNIT.parent / name for name in ('velum-owner.service', 'velum-owner.socket')]
        for helper in helpers:
            helper.unlink()
        (service.BASE / service.GUARD).unlink()
        (service.BASE / 'manifest.json').unlink()
        def fail_reload(*args, **kwargs):
            if args[0] == 'daemon-reload':
                service.systemctl.side_effect = None
                raise OSError('injected reload failure')
        service.ready = Mock()
        service.systemctl.side_effect = fail_reload
        with self.assertRaisesRegex(OSError, 'injected reload'):
            service.transact(self.args, bundle)
        self.assertFalse(any(path.exists() for path in helpers))
        self.assertFalse((service.BASE / 'manifest.json').exists())
        self.assertEqual(service.UNIT.read_bytes(), service.unit_bytes(True, 'lo'))
        service.transact(self.args, bundle)
        self.assertIn(b' --interface lo\n', service.UNIT.read_bytes())
        originals = {path: path.read_bytes() for path in (service.UNIT, *helpers)}
        self.args.action = 'uninstall'
        service.systemctl.side_effect = fail_reload
        with self.assertRaisesRegex(OSError, 'injected reload'):
            service.transact(self.args, bundle)
        self.assertEqual(originals, {path: path.read_bytes() for path in originals})
        service.transact(self.args, bundle)
        self.assertFalse(any(path.exists() for path in originals))
        self.assertFalse(list(service.CONFIG.parent.glob('.velum-recovery-*')))


if __name__ == '__main__':
    unittest.main()
