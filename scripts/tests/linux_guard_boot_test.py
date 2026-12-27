"""Offline checks for the guard reboot experiment. No guest or network calls."""
from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import Mock, call, patch

scripts = Path(__file__).resolve().parents[1]
wrapper = runpy.run_path(str(scripts / 'test-linux-systemd-vm.py'))
guest = runpy.run_path(str(scripts / 'testdata/linux-guard-boot.py'))
lab = runpy.run_path(str(scripts / 'testdata/linux-guard-recovery.py'))
boots = ['a751bb88-bd48-469c-ba2d-feb4e0420121', 'dd30f82f-b31b-4c0c-b9e3-bb692de83fc9']
first, second = [f'VELUM_GUARD_BOOT:{phase}:{boot}\r\nGUEST_EXIT:0\r\n'
                 for phase, boot in zip(wrapper['GUARD_BOOT_PHASES'], boots)]


class GuardBootTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.log = self.root / 'serial'
        self.vm = Mock(TUN=self.root / 'tun', wait=lambda f: self.assertTrue(f()))
        self.lab = Mock(ENDPOINTS=('198.18.0.2', '198.18.0.3'), GUARD_RUNTIME=self.root,
                        journal_snapshot=lab['journal_snapshot'])
        self.journal = self.root / 'net-a.json'

    def test_requires_two_distinct_boot_ids_in_order_with_exact_guest_exits(self):
        self.log.write_text(first + second)
        self.assertEqual(wrapper['read_guard_boot'](self.log)['boots'], boots)
        for bad in (first, second, second + first, first * 2 + second,
                    first + second.replace(boots[1], boots[0]), first + second.replace(boots[1], 'bad'),
                    first + second.replace('EXIT:0', 'EXIT:1'), first + second + 'GUEST_EXIT:0\n',
                    first + 'VELUM_SYSTEMD_RESULT:{}\n' + second, first + second.replace('unlocked', 'locked')):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                self.log.write_text(bad)
                wrapper['read_guard_boot'](self.log)

    def test_only_explicit_reboot_mode_allows_reset_on_the_same_isolated_overlay(self):
        package = self.root / 'nftables.deb'
        package.write_bytes(b'fixture')
        args = ['vm', '--image', str(package), '--guard-package', str(package), '--nft-debs', str(self.root),
                '--log', str(self.log)]
        pin = {'nftables': hashlib.sha256(package.read_bytes()).hexdigest()}

        def run(command, **kwargs):
            if command[0] == 'genisoimage':
                seed = Path(command[-1])
                for name in ('guard-boot.py', 'boot.py'):
                    self.assertEqual((seed / name).is_file(), reboot)
                self.assertEqual('per-boot' in (seed / 'user-data').read_text(), reboot)
                self.assertEqual((seed / 'nft-debs/nftables.deb').read_bytes(), package.read_bytes())
            elif command[0] == 'qemu-system-x86_64':
                self.assertEqual(command[command.index('-nic') + 1], 'none')
                self.assertEqual('-no-reboot' not in command, reboot)
                ordinary = dict(success=True, mode='guard-package', xray=True, passed=wrapper['GUARD_SCENARIOS'])
                kwargs['stdout'].write(first + second if reboot else
                                       'VELUM_SYSTEMD_RESULT:' + json.dumps(ordinary) + '\nGUEST_EXIT:0\n')
            else:
                self.assertEqual(command[0], 'qemu-img')

        with (patch('os.geteuid', return_value=1000), patch.dict(wrapper['NFT_DEBS'], pin, clear=True),
              patch('subprocess.run', side_effect=run) as runner, redirect_stdout(io.StringIO())):
            for reboot in (True, False):
                with patch('sys.argv', args + (['--guard-reboot'] if reboot else [])):
                    wrapper['main']()
                    self.assertEqual(runner.call_count, 3)
                    runner.reset_mock()
            for extra in (['--resolved-debs', 'dns'], ['--split-recovery']):
                with (patch('sys.argv', args + ['--guard-reboot', *extra]), redirect_stderr(io.StringIO()),
                      self.assertRaises(SystemExit) as error):
                    wrapper['main']()
                self.assertEqual(error.exception.code, 2)
                runner.assert_not_called()

    def test_outside_guest_no_helpers_run(self):
        with patch('runpy.run_path') as load, self.assertRaises(RuntimeError):
            guest['main']()
        load.assert_not_called()

    def test_before_recreating_the_network_boot_two_requires_an_absent_guard(self):
        (self.root / 'bin').mkdir()
        (self.root / 'bin/xray').touch()
        pending = self.root / 'pending'
        before = dict(boot=boots[0], bundle=str(self.root), nonce='first')
        pending.write_text(json.dumps(before))
        events = []
        guard = Mock(return_value={'state': 'locked'})
        boot = dict(PENDING=pending, require_guest=Mock(), check_service=Mock(return_value=dict(boot=boots[1])),
                    verify_reboot=Mock(), remove=Mock())
        vm = dict(wait=Mock())
        helpers = dict(service_clients=Mock(return_value=(Mock(), guard, Mock())), setup_network=Mock(),
                       verify_guard=Mock(), wg_peer=Mock())
        for name, function in [('verify_reboot', boot['verify_reboot']), ('verify_guard', helpers['verify_guard']),
                               ('setup_network', helpers['setup_network']), ('remove', boot['remove'])]:
            function.side_effect = lambda *a, event=name: events.append(event)
        with (patch.dict(guest['main'].__globals__, ROOT=self.root, __file__=str(self.root / 'guest.py'),
                         rearm=Mock(return_value='original'), baseline=Mock(return_value='original'), direct=Mock()),
              patch.object(Path, 'is_mount', return_value=True),
              patch('runpy.run_path', side_effect=[boot, vm, helpers] * 2),
              patch('pwd.getpwnam', return_value=Mock(pw_dir=str(self.root))),
              redirect_stdout(io.StringIO()) as output):
            with self.assertRaises(AssertionError):
                guest['main']()
            self.assertTrue(pending.exists())
            self.assertEqual(events, ['verify_reboot', 'verify_guard'])
            self.assertFalse(output.getvalue())
            events.clear()
            guard.return_value = {'state': 'disabled'}
            guest['main']()
            self.assertEqual(events, ['verify_reboot', 'verify_guard', 'setup_network', 'verify_guard', 'remove'])
            self.assertFalse(pending.exists())
            self.assertEqual(output.getvalue().strip(), second.splitlines()[0])

    def test_crash_rejects_rewritten_journal_even_with_valid_status(self):
        ip = self.lab.ENDPOINTS[0]
        record = json.dumps(dict(boot=boots[0], active=dict(policy=dict(nonce='first'))))
        self.journal.write_text(record)
        status = dict(state='locked', endpoint=ip, tunPresent=False)
        guard = Mock(side_effect=lambda op, *a: {'tunPresent': True} if op == 'allow-tun' else status)
        for rewrite in (False, True):
            self.vm.invocation.side_effect = ['first', 'second']
            if rewrite:
                def replace():
                    self.journal.rename(self.root / 'backup')
                    self.journal.write_text(record)
                self.vm.kill_cgroup.side_effect = replace
                with self.assertRaises(AssertionError):
                    guest['crash'](self.vm, self.lab, Mock(), guard, lambda: True, Mock(), boots[0])
            else:
                nonce = guest['crash'](self.vm, self.lab, Mock(), guard, lambda: True, Mock(), boots[0])
                self.assertEqual(nonce, 'first')
                self.assertEqual(self.lab.blocked.call_count, 4)
                self.assertEqual(self.lab.verify_guard.call_args.args[2], 'stale')

    def test_egress_probes_continue_while_service_is_down_and_fail_closed(self):
        ip = self.lab.ENDPOINTS[0]
        self.journal.write_text(json.dumps(dict(boot=boots[0], active=dict(policy=dict(nonce='first')))))
        guard = Mock(side_effect=[dict(state='locked', endpoint=ip, tunPresent=False), dict(tunPresent=True)])
        self.vm.invocation.return_value = 'same'
        self.lab.blocked.side_effect = [None, None, None, OSError('probe failed')]

        def poll(ready):
            self.assertFalse(ready())
            ready()

        self.vm.wait = poll
        with self.assertRaisesRegex(AssertionError, 'packet denial'):
            guest['crash'](self.vm, self.lab, Mock(), guard, lambda: False, Mock(), boots[0])
        self.assertEqual(self.lab.blocked.call_count, 4)

    def test_never_remove_changed_or_adopted_foreign_table(self):
        for failure in ('success', 'wrong-error', 'adopted', 'changed', None):
            vm = Mock()
            if failure == 'changed':
                vm.snapshot.side_effect = ['original', 'changed']
            if failure == 'adopted':
                self.journal.touch()
            with patch('subprocess.run') as cli:
                cli.return_value.returncode = 0 if failure == 'success' else 1
                cli.return_value.stderr = 'other' if failure == 'wrong-error' else 'ownership journal, refusing operation'
                if failure:
                    with self.assertRaises(AssertionError):
                        guest['refuse_foreign'](vm, self.lab, self.root)
                    self.assertNotIn(call('nft', 'delete', 'table', 'inet', 'velum_guard'), vm.run.call_args_list)
                else:
                    guest['refuse_foreign'](vm, self.lab, self.root)
                    self.assertEqual([x.args[0][-1] for x in cli.call_args_list], ['recover', 'disable'])
                    vm.run.assert_called_with('nft', 'delete', 'table', 'inet', 'velum_guard')
            self.journal.unlink(missing_ok=True)

    def test_new_ownership_required_on_each_rearm(self):
        def guard(op, *args):
            if op == 'enable':
                self.journal.write_text(json.dumps(dict(active=dict(policy=dict(nonce=next(nonces))))))
                return dict(state='locked', endpoint=args[args.index('--endpoint') + 1], tunPresent=False)
            self.journal.unlink(missing_ok=True)
            return dict(state='disabled')

        with patch.dict(guest['rearm'].__globals__, refuse_foreign=Mock()):
            for values in (['previous'], ['a', 'a']):
                nonces = iter(values)
                with self.assertRaises(AssertionError):
                    guest['rearm'](self.vm, self.lab, Mock(), guard, self.root, 'previous')
            nonces = iter(['a', 'b'])
            cli = Mock(side_effect=guard)
            guest['rearm'](self.vm, self.lab, Mock(), cli, self.root, 'previous')
            self.assertEqual([c.args[0] for c in cli.call_args_list], ['enable', 'disable', 'disable', 'status'] * 2)


if __name__ == '__main__':
    unittest.main()
