"""Offline checks for authenticated package updates. No real PTY, signals, VM or HTTP."""
from contextlib import redirect_stderr, redirect_stdout
import errno
import hashlib
import io
import json
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import Mock, patch

SCRIPTS = Path(__file__).resolve().parents[1]
wrapper = runpy.run_path(str(SCRIPTS / 'test-linux-systemd-vm.py'))
guest = runpy.run_path(str(SCRIPTS / 'testdata/linux-polkit.py'))
PROOF = dict(success=True, mode='polkit-update', pkexec='real', agent='text', xray=True,
             action='app.velum.service.control', controller='LinuxServiceController',
             deniedExit=127, invalidTokenStatus=401, interruptExit=-2, oldTokenStatus=401,
             passed=['bootstrap-pkexec', 'installed-restart-denied-without-agent',
                     'installed-restart-interrupted-at-password', 'installed-stop-authenticated',
                     'installed-start-authenticated', 'installed-restart-authenticated',
                     'installed-reinstall-authenticated', 'updated-token-revoked-old-access',
                     'updated-restart-authenticated', 'installed-stop-before-uninstall',
                     'installed-uninstall-preserves-user-token', 'removed-unit-policy-and-api'])


def result(proof):
    return 'VELUM_SYSTEMD_RESULT:' + json.dumps(proof) + '\n'


class UpdateTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.log = self.root / 'log'

    def test_isolated_ci_mode_requires_real_polkit(self):
        self.launch()
        self.launch(upgrade=True)

    def launch(self, upgrade=False):
        image = self.root / 'image'
        image.touch()
        archive = self.root / 'package'
        archive.write_bytes(b'archive')
        (self.root / 'pkexec.deb').write_bytes(b'deb')
        args = ['vm', '--image', str(image), '--log', str(self.log), '--polkit-update']

        proof = PROOF
        extra = []
        legacy = self.root / 'old'
        legacy.write_bytes(b'old')
        digest = hashlib.sha256(b'old').hexdigest()
        if upgrade:
            extra = ['--upgrade-from', str(legacy), '--upgrade-from-sha256', digest]
            proof = dict(PROOF, upgradeFromSha256=digest, passed=[
                *PROOF['passed'][:6], 'bundle-upgrade-pkexec', *PROOF['passed'][6:]])

        def fake(cmd, **kwargs):
            if cmd[0] == 'dart':
                Path(cmd[-1]).touch()
            elif cmd[0] == 'genisoimage':
                seed = Path(cmd[-1])
                if upgrade:
                    self.assertEqual((seed / 'bundle/legacy.tar.gz').read_bytes(), b'old')
                else:
                    self.assertFalse((seed / 'bundle/legacy.tar.gz').exists())
                self.assertTrue((seed / 'polkit-update').is_file())
                self.assertEqual((seed / 'bundle/velum-linux-x64.tar.gz').read_bytes(), b'archive')
                self.assertEqual((seed / 'polkit-debs/pkexec.deb').read_bytes(), b'deb')
            elif cmd[0] == 'qemu-system-x86_64':
                self.assertEqual(cmd[cmd.index('-nic') + 1], 'none')
                kwargs['stdout'].write(result(proof) + 'GUEST_EXIT:0\n')
            else:
                self.assertEqual(cmd[0], 'qemu-img')

        with (patch('os.geteuid', return_value=1000), patch('subprocess.run', side_effect=fake) as run,
              patch.dict(wrapper['POLKIT_DEBS'], pkexec=hashlib.sha256(b'deb').hexdigest()),
              redirect_stderr(io.StringIO()), redirect_stdout(io.StringIO())):
            with patch('sys.argv', args + ['--gui-package', str(archive)]), self.assertRaises(SystemExit):
                wrapper['main']()
            run.assert_not_called()
            package = ['--polkit-package', str(archive), '--polkit-debs', str(self.root)]
            if upgrade:
                for invalid in [args[:-1] + package + extra, args + package + extra[:2],
                                args + package + extra[:-1] + ['0' * 64],
                                args + package + extra + ['--polkit-package', str(legacy)]]:
                    with patch('sys.argv', invalid), self.assertRaises(SystemExit):
                        wrapper['main']()
                    run.assert_not_called()
            with patch('sys.argv', args + package + extra):
                wrapper['main']()
            self.assertEqual(run.call_count, 4)

    def test_upgrade_requires_pinned_digest_and_separate_reinstall(self):
        digest = hashlib.sha256(b'old').hexdigest()
        steps = [*PROOF['passed'][:6], 'bundle-upgrade-pkexec', *PROOF['passed'][6:]]
        proof = dict(PROOF, upgradeFromSha256=digest, passed=steps)
        for data, pin in [(PROOF, digest), (proof, None), (proof, '0' * 64),
                          (dict(proof, passed=PROOF['passed']), digest),
                          (dict(proof, passed=steps[:7] + steps[8:]), digest)]:
            self.log.write_text(result(data) + 'GUEST_EXIT:0\n')
            with self.subTest(data=data, pin=pin), self.assertRaises(SystemExit):
                wrapper['read_result'](self.log, 'polkit-update', True, upgrade_sha256=pin)

    def test_rejects_partial_or_ambiguous_evidence(self):
        ok = 'GUEST_EXIT:0\n'
        valid = result(PROOF)
        for log in [valid, ok + valid, valid + ok * 2, valid * 2 + ok, valid + 'GUEST_EXIT:1\n',
                    *[result(dict(PROOF, **change)) + ok for change in (
                        dict(agent='mock'), dict(mode='polkit-package'), dict(interruptExit=0),
                        dict(interruptExit=127), dict(interruptExit=-2.0), dict(oldTokenStatus=200),
                        dict(oldTokenStatus=401.0), dict(extra='sensitive'), dict(passed=PROOF['passed'][::-1]))],
                    *[result({k: v for k, v in PROOF.items() if k != key}) + ok for key in PROOF],
                    *[result(dict(PROOF, passed=[p for p in PROOF['passed'] if p != skip])) + ok
                      for skip in PROOF['passed']]]:
            self.log.write_text(log)
            with self.subTest(log=log), self.assertRaises(SystemExit):
                wrapper['read_result'](self.log, 'polkit-update', True)

    def test_interrupt_only_the_verified_request_without_sending_password(self):
        prompt = (b'==== AUTHENTICATING FOR app.velum.service.control ====\r\n'
                  b'Authenticating as: velumtest\r\nPassword: ')
        for request, group, tail, interrupted in [
                (prompt, 71, b'', True), (b'no agent', 71, b'', False),
                (prompt.replace(b'velumtest', b'other'), 71, b'', False),
                (prompt.replace(b'control', b'other'), 71, b'', False),
                (prompt, 72, b'', False), (prompt, 71, b'AUTHENTICATION COMPLETE', True)]:
            with (self.subTest(request=request, group=group, tail=tail),
                  patch('select.select', return_value=([7], [], [])), patch('os.write') as write,
                  patch('os.read', side_effect=[request, tail, b'']), patch('os.killpg') as signal,
                  patch('os.tcgetpgrp', return_value=group), patch('termios.tcgetattr', return_value=[0] * 4)):
                def run():
                    return guest['dialogue'](7, guest['ACTION'], None, interrupt_pid=71)

                if interrupted and not tail:
                    self.assertEqual(run(), 'interrupted')
                else:
                    with self.assertRaises(RuntimeError):
                        run()
                write.assert_not_called()
                if interrupted:
                    signal.assert_called_once_with(71, guest['signal'].SIGINT)
                else:
                    signal.assert_not_called()

    def test_reject_old_token_against_active_service(self):
        old = b'a' * 64
        new = b'b' * 64
        unit = self.root / 'velum.service'
        vm = Mock(CONFIG=self.root, BASE=self.root, UNIT=unit)
        vm.wait.side_effect = lambda ready: self.assertTrue(ready())
        (self.root / 'manifest.json').write_text('{"gui_uid": 10}')
        token = self.root / 'token'
        token.write_bytes(new + b'\n')
        token.chmod(0o600)
        check = guest['check_service']
        with (patch.dict(check.__globals__, trusted=Mock()), patch.object(Path, 'iterdir', return_value=[Path('lo')]),
              patch('http.client.HTTPConnection') as client, patch('json.load', return_value=dict(
                  serviceMode='systemd', state='disconnected', tunAllowed=True, xrayAvailable=True))):
            for rejected in (401, 403, 200):
                vm.run.side_effect = ['active', str(unit)]
                conn = client.return_value
                conn.getresponse.side_effect = [Mock(status=200), Mock(status=rejected)]
                if rejected == 401:
                    self.assertEqual(check(vm, Mock(pw_uid=10), new, invalid=old), 401)
                else:
                    with self.assertRaises(AssertionError):
                        check(vm, Mock(pw_uid=10), new, invalid=old)
                self.assertEqual([c.kwargs['headers']['Authorization'] for c in conn.request.call_args_list],
                                 ['Bearer ' + t.decode() for t in (new, old)])
                conn.reset_mock()

    def test_removal_requires_unloaded_policy_and_closed_endpoint(self):
        vm = Mock(BASE=self.root / 'bin', CONFIG=self.root / 'etc', UNIT=self.root / 'velum.service')
        vm.wait.side_effect = lambda gone: self.assertTrue(gone())
        with patch('socket.socket') as sock:
            for load, action, port in [('not-found', '', errno.ECONNREFUSED), ('loaded', '', errno.ECONNREFUSED),
                                       ('not-found', guest['ACTION'], errno.ECONNREFUSED), ('not-found', '', 0)]:
                sock.return_value.__enter__.return_value.connect_ex.return_value = port
                vm.run.side_effect = [load, 'inactive', '0', action]
                if load == 'not-found' and not action and port == errno.ECONNREFUSED:
                    guest['check_removed'](vm)
                else:
                    with self.assertRaises(AssertionError):
                        guest['check_removed'](vm)

    def test_only_the_enabled_packaged_service_can_pass(self):
        bundle = self.root / 'bundle'
        (bundle / 'bin').mkdir(parents=True)
        for name in ('velumd', 'sing-box', 'xray'):
            (bundle / 'bin' / name).write_bytes(b'archive')
            (self.root / name).write_bytes(b'archive')
        vm = Mock(BASE=self.root)
        check = guest['check_payload']
        with patch.dict(check.__globals__, trusted=Mock()), patch.object(Path, 'samefile') as same:
            for enabled, pid, match, payload, valid in [
                    ('enabled', '42', True, b'archive', True), ('disabled', '42', True, b'archive', False),
                    ('enabled', '0', True, b'archive', False), ('enabled', '42', False, b'archive', False),
                    ('enabled', '42', True, b'changed', False)]:
                vm.run.side_effect = [enabled, pid]
                same.return_value = match
                (self.root / 'xray').write_bytes(payload)
                if valid:
                    check(vm, bundle)
                    same.assert_called_once_with(self.root / 'velumd')
                else:
                    with self.assertRaises(AssertionError):
                        check(vm, bundle)


if __name__ == '__main__':
    unittest.main()
