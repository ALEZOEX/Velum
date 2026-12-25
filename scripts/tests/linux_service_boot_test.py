"""Offline checks for the two-boot fixture. No VM, real systemd or HTTP calls."""
from contextlib import redirect_stdout
import errno
import io
import json
import os
from pathlib import Path
import runpy
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

scripts = Path(__file__).resolve().parents[1]
boot = runpy.run_path(str(scripts / 'testdata/linux-service-boot.py'))
guest = boot['main'].__globals__


class ServiceBootTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.token = self.root / 'token'
        self.token.write_text('synthetic')
        self.token.chmod(0o600)
        self.daemon = self.root / 'velumd'
        self.daemon.write_text('daemon')
        self.unit = self.root / 'velum.service'
        self.unit.write_text('unit')

    def test_refuses_to_load_or_invoke_guest_helpers_outside_the_seed(self):
        with (patch.dict(os.environ, VELUM_DISPOSABLE_VM='1'), patch('os.geteuid', return_value=0),
              patch('runpy.run_path') as load, patch('subprocess.check_output') as command):
            with self.assertRaises(RuntimeError):
                boot['main']()
            load.assert_not_called()
            command.assert_not_called()

    def test_exactly_one_successful_start_of_installed_binary_on_current_boot(self):
        boot_id = self.root / 'boot_id'
        boot_id.write_text('aa-bb')
        started = '{"_BOOT_ID":"aabb"}'
        properties = dict(FragmentPath=str(self.unit), NRestarts='0', MainPID='241')
        status = dict(state='disconnected', activeProfile='', serviceMode='systemd', tunAllowed=True, xrayAvailable=True)

        def run(*command):
            if command[:2] == ('journalctl', '--sync'):
                return ''
            if command[0] == 'journalctl':
                self.assertIn('-b', command)
                self.assertIn('_PID=1', command)
                self.assertIn('UNIT=velum.service', command)
                self.assertIn('MESSAGE_ID=' + boot['UNIT_STARTED'], command)
                return records
            self.assertEqual(command[0], 'systemctl')
            if command[1] == 'show':
                return properties[command[3]]
            return {'is-enabled': 'enabled', 'is-active': 'active'}[command[1]]

        vm = SimpleNamespace(run=run, wait=lambda f: f(), invocation=lambda: 'new',
                             CONFIG=self.root, UNIT=self.unit, BASE=self.root)
        with (patch.dict(guest, BOOT_ID=boot_id), patch('socket.if_nameindex', return_value=[(1, 'lo')]),
              patch.object(Path, 'samefile', return_value=True) as installed,
              patch('urllib.request.build_opener') as client):
            client.return_value.open.side_effect = lambda *a, **k: io.BytesIO(json.dumps(status).encode())

            def check():
                return boot['check_service'](vm, self.token)

            records = started
            self.assertEqual(check()['boot'], 'aa-bb')
            installed.assert_called_once_with(self.daemon)
            for records in ('', started + '\n' + started, '{"_BOOT_ID":"ccdd"}'):
                with self.subTest(records=records), self.assertRaises(AssertionError):
                    check()
            records = started
            for target, key, value in [(properties, 'NRestarts', '1'), (properties, 'FragmentPath', '/other'),
                                       (status, 'activeProfile', 'unexpected'), (status, 'serviceMode', 'user')]:
                with self.subTest(key=key), patch.dict(target, {key: value}), self.assertRaises(AssertionError):
                    check()
            installed.return_value = False
            with self.assertRaises(AssertionError):
                check()

    def test_reboot_requires_fresh_ids_and_unchanged_payload(self):
        old = dict(boot='one', invocation='alpha', daemon='archive', unit='installed', token='token')
        new = dict(old, boot='two', invocation='beta')
        boot['verify_reboot'](old, new)
        for key in old:
            bad = old[key] if key in ('boot', 'invocation') else 'replaced'
            with self.subTest(key=key), self.assertRaises(AssertionError):
                boot['verify_reboot'](old, {**new, key: bad})

    def test_only_the_packaged_daemon_can_arm_a_reboot(self):
        pending = self.root / 'pending'
        (self.root / 'bin').mkdir()
        packaged = self.root / 'bin/velumd'
        packaged.write_bytes(b'archive')
        user = SimpleNamespace(pw_name='velumtest')
        calls = []
        vm = dict(BUNDLE=self.root, POLICY=self.root / 'policy', require_disposable_vm=lambda: None,
                  unpack_package=lambda archive: self.root, gui_token=lambda: (user, self.token),
                  run=lambda *a: calls.append(a))
        before = dict(daemon='other')
        with (patch.dict(guest, PENDING=pending, require_guest=lambda: None, check_service=lambda *a: before),
              patch('runpy.run_path', return_value=vm), redirect_stdout(io.StringIO()) as output):
            with self.assertRaises(AssertionError):
                boot['main']()
            self.assertFalse(pending.exists())
            before['daemon'] = boot['digest'](packaged)
            boot['main']()
            self.assertEqual(json.loads(pending.read_text()), before)
            self.assertEqual(calls[-1], (self.root / 'scripts/install-linux-service.sh', '--user',
                                         'velumtest', '--token-file', self.token))
            self.assertEqual(output.getvalue(), 'VELUM_BOOT:installed\n')

    def test_second_boot_only_uninstalls_and_rejects_dangling_enable_link(self):
        pending = self.root / 'pending'
        before = dict(boot='one', invocation='alpha', daemon='archive', unit='installed', token=boot['digest'](self.token))
        pending.write_text(json.dumps(before))
        user = SimpleNamespace(pw_dir=str(self.root), pw_uid=self.token.stat().st_uid)
        link = self.root / 'multi-user.target.wants/velum.service'
        link.parent.mkdir()
        link.symlink_to(self.unit)
        base = self.root / 'base'
        self.unit.unlink()
        vm = dict(BASE=base, CONFIG=self.root / 'etc', UNIT=self.unit, POLICY=self.root / 'policy',
                  RUNTIME=self.root / 'runtime', TUN=self.root / 'tun')
        commands = {
            (base / 'uninstall-service.sh',): '',
            ('systemctl', 'show', '-p', 'LoadState', '--value', 'velum.service'): 'not-found',
            ('systemctl', 'show', '-p', 'ActiveState', '--value', 'velum.service'): 'inactive',
        }
        after = dict(before, boot='two', invocation='beta')
        with (patch.dict(guest, PENDING=pending, require_guest=lambda: None, check_service=lambda *a: after),
              patch('runpy.run_path', return_value=dict(vm, run=lambda *a: commands[a])),
              patch('pwd.getpwnam', return_value=user), patch('socket.socket') as create,
              redirect_stdout(io.StringIO()) as output):
            with self.assertRaises(AssertionError):
                boot['main']()
            self.assertTrue(pending.exists())
            self.assertNotIn('VELUM_BOOT:removed', output.getvalue())
            link.unlink()
            probe = create.return_value.__enter__.return_value
            probe.connect_ex.return_value = 0
            with self.assertRaises(AssertionError):
                boot['main']()
            probe.connect_ex.return_value = errno.ECONNREFUSED
            boot['main']()
            self.assertFalse(pending.exists())
            self.assertTrue(output.getvalue().endswith('VELUM_BOOT:autostart-once\nVELUM_BOOT:removed\n'))


if __name__ == '__main__':
    unittest.main()
