"""Offline checks. All VM launch, authentication and terminal I/O are mocked."""
from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import Mock, call, patch

SCRIPTS = Path(__file__).resolve().parents[1]
wrapper = runpy.run_path(str(SCRIPTS / 'test-linux-systemd-vm.py'))
guest = runpy.run_path(str(SCRIPTS / 'testdata/linux-polkit.py'))
PROOF = dict(success=True, mode='polkit-package', xray=True, pkexec='real', agent='text',
             action='app.velum.service.control', passed=wrapper['POLKIT_SCENARIOS'],
             deniedExit=127, invalidTokenStatus=401)


def marker(proof):
    return 'VELUM_SYSTEMD_RESULT:' + json.dumps(proof) + '\nGUEST_EXIT:0\n'


class PolkitVMTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.log = self.root / 'log'
        self.archive = self.root / 'archive'
        self.image = self.root / 'image'
        self.archive.write_bytes(b'archive')
        self.image.touch()
        self.deb = self.root / 'pkexec.deb'
        self.deb.write_bytes(b'pkexec fixture')
        self.args = ['wrapper', '--image', str(self.image), '--log', str(self.log),
                     '--polkit-package', str(self.archive), '--polkit-debs', str(self.root)]

    def test_isolated_seed_and_no_host_pkexec(self):
        def fake_process(command, **options):
            if command[0] == 'genisoimage':
                seed = Path(command[-1])
                self.assertIn('python3 -I /mnt/velum-f2/polkit-qa.py', (seed / 'user-data').read_text())
                self.assertTrue((seed / 'recovery.py').is_file())
                self.assertEqual(list((seed / 'polkit-debs').iterdir()), [seed / 'polkit-debs/pkexec.deb'])
                self.assertEqual((seed / 'polkit-debs/pkexec.deb').read_bytes(), self.deb.read_bytes())
                self.assertEqual((seed / 'polkit-qa.py').read_bytes(),
                                 (SCRIPTS / 'testdata/linux-polkit.py').read_bytes())
                self.assertEqual([p.name for p in (seed / 'bundle').iterdir()], ['velum-linux-x64.tar.gz'])
            elif command[0] == 'qemu-system-x86_64':
                self.assertEqual(command[command.index('-nic') + 1], 'none')
                options['stdout'].write(marker(PROOF))
            else:
                self.assertEqual(command[0], 'qemu-img')

        with (patch('os.geteuid', return_value=1000), patch('sys.argv', self.args),
              patch.dict(wrapper['POLKIT_DEBS'], {'pkexec': hashlib.sha256(self.deb.read_bytes()).hexdigest()}),
              patch('subprocess.run', side_effect=fake_process) as run, redirect_stdout(io.StringIO())):
            wrapper['main']()
        self.assertEqual(run.call_count, 3)

    def test_rejects_mixed_modes_and_root(self):
        for uid, extra in [(0, []), (1000, ['--gui-package', 'another']), (1000, ['--daemon', 'daemon']),
                           (1000, ['--nft-debs', 'debs']), (1000, ['--log', str(self.archive)])]:
            with (self.subTest(extra=extra), patch('os.geteuid', return_value=uid),
                  patch('sys.argv', self.args + extra), patch('subprocess.run') as run,
                  redirect_stderr(io.StringIO()), self.assertRaises(SystemExit)):
                wrapper['main']()
            run.assert_not_called()

    def test_require_matched_debs_and_pinned_bytes_before_launch(self):
        for args, error in [(self.args[:-2], SystemExit), (self.args[:5] + ['--gui-package', str(self.archive)]
                             + self.args[-2:], SystemExit), (self.args, ValueError)]:
            with (patch('os.geteuid', return_value=1000), patch('sys.argv', args),
                  patch('subprocess.run') as run, redirect_stderr(io.StringIO()), self.assertRaises(error)):
                wrapper['main']()
            run.assert_not_called()

    def test_real_evidence_required(self):
        for proof in [{k: v for k, v in PROOF.items() if k != key} for key in PROOF] + [
                dict(PROOF, pkexec='mocked'), dict(PROOF, agent='graphical'), dict(PROOF, deniedExit=0),
                dict(PROOF, action=guest['BOOTSTRAP']), dict(PROOF, invalidTokenStatus=200),
                dict(PROOF, passed=PROOF['passed'][1:])]:
            self.log.write_text(marker(proof))
            with self.subTest(proof=proof), self.assertRaises(SystemExit):
                wrapper['read_result'](self.log, 'polkit-package', True)

    def test_requires_disposable_guest_first(self):
        vm = Mock()
        vm.require_disposable_vm.side_effect = RuntimeError('refused')
        with patch('subprocess.run') as run, self.assertRaisesRegex(RuntimeError, 'refused'):
            guest['test_polkit'](vm)
        run.assert_not_called()
        self.assertEqual(vm.mock_calls, [call.require_disposable_vm()])


class PromptTest(unittest.TestCase):
    header = b'==== AUTHENTICATING FOR app.velum.service.control ====\r\n'
    single = b'Authenticating as: velumtest\r\n'
    choices = (b' 1.  debian\r\n 2.  velumtest\r\n'
               b'Choose identity to authenticate as (1-2): ')

    def dialogue(self, chunks, echo=0):
        self.write = Mock()
        with (patch('select.select', return_value=([7], [], [])),
              patch('os.read', side_effect=[*chunks, b'']), patch('os.write', self.write),
              patch('termios.tcgetattr', return_value=[0, 0, 0, echo])):
            guest['dialogue'](7, guest['ACTION'], b'fixture')

    def test_split_prompt_and_multiple_admins(self):
        for prompt, choices in [(self.single, []), (self.choices, [call(7, b'2\n')])]:
            self.dialogue([self.header, prompt, b'Pass', b'word: ', b'==== AUTHENTICATION COMPLETE ===='])
            self.assertEqual(self.write.call_args_list, [*choices, call(7, b'fixture\n')])

    def test_never_send_password_for_wrong_action_identity_or_echo(self):
        for header, identity, echo in [(b'==== AUTHENTICATING FOR other ====\n', self.single, 0),
                                       (self.header, self.single, guest['termios'].ECHO),
                                       (self.header, self.single.replace(b'velumtest', b'other'), 0),
                                       (self.header, self.choices.replace(b'debian', b'velumtest'), 0)]:
            with self.assertRaises(RuntimeError):
                self.dialogue([header, identity, b'Password: '], echo)
            self.write.assert_not_called()

    def test_denial_requires_diagnostic_and_exit_without_answering(self):
        for diagnostic, code, accepted in [(b'Not authorized', 127, True),
                                            (b'No authentication agent found.', 127, True),
                                            (b'not found', 127, False), (b'Not authorized', 0, False),
                                            (b'', 0, False)]:
            invoke = guest['invoke']
            safe_log = io.StringIO()
            with (patch.dict(invoke.__globals__, trusted=Mock()), redirect_stdout(safe_log),
                  patch('pty.fork', return_value=(99, 7)), patch('os.waitpid', return_value=(99, code << 8)),
                  patch('os.close'), patch('select.select', return_value=([7], [], [])),
                  patch('os.read', side_effect=[diagnostic + b' sensitive-output', b'']), patch('os.write') as write):
                user = Mock(pw_name='velumtest', pw_uid=1001)
                args = (user, [Path('/fixture'), 'restart'], guest['ACTION'])
                if accepted:
                    self.assertEqual(invoke(*args), 127)
                else:
                    with self.assertRaises(AssertionError):
                        invoke(*args)
                write.assert_not_called()
                self.assertNotIn('sensitive-output', safe_log.getvalue())

    def test_rejects_missing_authentication_complete(self):
        with self.assertRaises(RuntimeError):
            self.dialogue([self.header, self.single, b'Password: ', b'AUTHENTICATION FAILED'])


if __name__ == '__main__':
    unittest.main()
