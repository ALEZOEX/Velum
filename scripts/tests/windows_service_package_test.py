"""Offline ZIP service tests. No Windows calls, sockets or executable launches."""
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import call, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_service_package as scm

TOKEN = '9a' * 32
IDLE = dict(state='disconnected', engineState='stopped', serviceMode='windows-service',
            connectionPending=False, tunAllowed=False, xrayAvailable=True)
EMPTY = dict(registered=False, key=False, event=False, images=[], listeners=[])


class ServicePackageTest(unittest.TestCase):
    def setUp(self):
        self.temp = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.source = self.temp / 'velum-windows-runtime'
        self.source.mkdir()
        self.root = self.temp / 'Velum'
        self.token = self.root / 'token'
        self.bin = self.root / 'bin'
        for name in scm.IMAGES:
            (self.source / name).write_bytes(name.encode())
        self.hashes = {name: scm.digest(self.source / name) for name in scm.IMAGES}
        self.running = dict(registered=True, key=True, event=True, running=True, process=1234, owners=['Velum'],
                            command=scm.subprocess.list2cmdline([
                                self.bin / 'velumd.exe', '--service', 'run', '--core', self.bin / 'sing-box.exe',
                                '--token-file', self.token, '--xray', self.bin / 'xray.exe']),
                            images=[dict(pid=1234, path=str(self.bin / 'velumd.exe'))], listeners=['127.0.0.1|1234'])
        self.ps = self.enterContext(patch.object(scm.runtime, 'powershell', return_value='acl'))
        self.launch = self.enterContext(patch.object(scm.subprocess, 'run', side_effect=self.install))
        self.api = self.enterContext(patch.object(scm.runtime, 'api', return_value=IDLE))
        self.client = self.enterContext(patch.object(scm.http.client, 'HTTPConnection')).return_value
        self.client.getresponse.return_value.status = 401

        # Distinguish handles from PIDs, including high bits on x64.
        native = self.enterContext(patch.object(scm.ctypes, 'windll', create=True))
        self.kernel = native.kernel32
        self.manager = native.advapi32
        self.manager.OpenSCManagerW.return_value = 41
        self.manager.OpenServiceW.return_value = 42
        self.manager.QueryServiceStatusEx.side_effect = self.status
        self.kernel.CreateFileW.side_effect = range(50, 56)
        self.kernel.OpenProcess.side_effect = lambda access, inherit, pid: ((1 + (access & 1)) << 32) + pid
        self.kernel.GetProcessId.side_effect = lambda handle: handle.value & 0xffffffff
        self.kernel.QueryFullProcessImageNameW.side_effect = self.image
        self.kernel.GetProcessTimes.side_effect = self.times
        self.kernel.WaitForSingleObject.side_effect = lambda handle, timeout: 0 if timeout else 258
        self.kernel.TerminateProcess.side_effect = self.restart
        self.enterContext(patch.object(scm, 'file_time', side_effect=range(100, 200, 10)))

    def status(self, service, level, fields, size, needed):
        self.assertEqual((service.value, level, size), (42, 0, 36))
        fields[0], fields[1], fields[7] = 16, 4, self.running['process']
        return True

    def times(self, process, created, *unused):
        created._obj.value = {1234: 105, 5678: 125, 6789: 145}[process.value & 0xffffffff]
        return True

    def image(self, process, flags, image, size):
        image.value = str(self.bin / 'velumd.exe')
        return True

    def restart(self, process, code):
        self.assertEqual((process.value, code), ((2 << 32) + 1234, 1))
        self.running = self.running | dict(process=5678, listeners=['127.0.0.1|5678'],
                                           images=[dict(pid=5678, path=str(self.bin / 'velumd.exe'))])
        return True

    def install(self, command, **options):
        self.assertEqual(command[:2], [self.source / 'velumd.exe', '--service'])
        self.assertEqual(len(command), 3)
        self.assertTrue(options['check'])
        if command[2] == 'install':
            if self.root.exists():
                self.running = self.running | dict(process=6789, listeners=['127.0.0.1|6789'],
                                                   images=[dict(pid=6789, path=str(self.bin / 'velumd.exe'))])
            self.root.mkdir(exist_ok=True)
            if not self.token.exists():
                self.token.write_bytes(TOKEN.encode() + b'\n')
            shutil.copytree(self.source, self.bin)
        else:
            self.assertEqual(command[2], 'uninstall')
            for name in scm.IMAGES:
                (self.bin / name).unlink()
            self.bin.rmdir()

    def exercise(self):
        with patch.object(scm, 'check_host', return_value=self.root), \
                patch.object(scm, 'scm_state', side_effect=lambda: self.running if self.bin.exists() else EMPTY):
            self.checks = []
            scm.exercise(self.root, self.source, self.hashes, self.checks)

    def test_only_hosted_scm_case_reaches_vm_guard(self):
        with patch.object(scm.runtime, 'check_vm', side_effect=RuntimeError('host')) as gate:
            for job, opt in [('other', 'disposable-hosted'), ('windows-package-runtime', 'true')]:
                with patch.dict(os.environ, GITHUB_JOB=job, VELUM_SCM_VM=opt), self.assertRaises(RuntimeError):
                    scm.run()
            gate.assert_not_called()
            with patch.dict(os.environ, GITHUB_JOB='windows-package-runtime', VELUM_SCM_VM='disposable-hosted'), \
                    self.assertRaisesRegex(RuntimeError, 'host'):
                scm.run()
            gate.assert_called_once_with(from_package=True)
        self.launch.assert_not_called()

    def test_reinstall_reuses_credential_and_removes_only_created_objects(self):
        self.exercise()
        self.assertFalse(self.root.exists())
        self.assertEqual([c.args[0][-1] for c in self.launch.call_args_list], ['install', 'uninstall'] * 2)
        self.assertEqual(self.api.call_args_list, [call(TOKEN, 'status')] * 3)
        self.assertEqual(self.client.request.call_count, 6)
        self.kernel.TerminateProcess.assert_called_once()
        self.assertEqual(self.kernel.OpenProcess.call_args_list,
                         [call(0x101000, False, 1234), call(0x101001, False, 1234),
                          call(0x101000, False, 5678), call(0x101000, False, 6789)])
        self.assertEqual([c.args[0].value for c in self.kernel.CloseHandle.call_args_list],
                         [(2 << 32) + 1234, *range(55, 49, -1),
                          (1 << 32) + 5678, (1 << 32) + 1234, (1 << 32) + 6789])
        self.assertEqual([c.args[0].value for c in self.manager.CloseServiceHandle.call_args_list], [42, 41])
        self.assertEqual(sum('automatically restarted' in entry for entry in self.checks), 1)
        for index, request in enumerate(self.client.request.call_args_list):
            self.assertEqual(request.args, ('GET', '/v1/status'))
            self.assertEqual(bool(request.kwargs['headers']), bool(index % 2))
            self.assertNotIn(TOKEN, str(request.kwargs))

    def test_wrong_service_or_listener_never_receives_token_or_uninstall(self):
        for change in (dict(command=self.running['command'] + ' --tun'), dict(process=0), dict(owners=['Velum', 'other']),
                       dict(event=False), dict(key=False), dict(running=False), dict(images=[]),
                       dict(listeners=['0.0.0.0|1234']), dict(listeners=['127.0.0.1|999']),
                       dict(listeners=['127.0.0.1|1234'] * 2)):
            with self.subTest(change=change), self.assertRaises(RuntimeError):
                scm.check_service(self.root, self.running | change)
        self.running['listeners'] = ['127.0.0.1|999']
        with self.assertRaises(RuntimeError):
            self.exercise()
        self.api.assert_not_called()
        self.assertEqual(self.launch.call_count, 1)

    def assert_probe_refused(self):
        with self.assertRaises(RuntimeError):
            self.exercise()
        self.kernel.TerminateProcess.assert_not_called()
        self.assertEqual(self.launch.call_count, 1)
        self.assertTrue(self.token.exists())

    def test_handle_access_denied(self):
        self.kernel.OpenProcess.side_effect = [(1 << 32) + 1234, None]
        self.assert_probe_refused()
        self.assertEqual(self.kernel.CloseHandle.call_count, 7)
        self.assertEqual(self.manager.CloseServiceHandle.call_count, 2)

    def test_wrong_live_image(self):
        def foreign(process, flags, image, size):
            image.value = str(self.source / 'velumd.exe')
            return True
        self.kernel.QueryFullProcessImageNameW.side_effect = foreign
        self.assert_probe_refused()

    def test_wrong_live_pid(self):
        self.kernel.GetProcessId.side_effect = lambda handle: 9999
        self.assert_probe_refused()

    def test_process_created_outside_install_window(self):
        self.kernel.GetProcessTimes.side_effect = lambda *args: True
        self.assert_probe_refused()

    def test_shared_service_process(self):
        def shared(*args):
            self.status(*args)
            args[2][0] = 32
            return True
        self.manager.QueryServiceStatusEx.side_effect = shared
        self.assert_probe_refused()

    def test_pid_changes_after_verifying_cim(self):
        def changed(*args):
            self.status(*args)
            args[2][7] = 9999
            return True
        self.manager.QueryServiceStatusEx.side_effect = changed
        self.assert_probe_refused()

    def test_reused_pid_on_reopen(self):
        self.kernel.WaitForSingleObject.side_effect = [258, 258, 258, 0]
        self.assert_probe_refused()

    def test_changed_image_on_reopen(self):
        def changed(process, flags, image, size):
            if process.value >> 32 == 2:
                image.value = str(self.source / 'velumd.exe')
                return True
            return self.image(process, flags, image, size)
        self.kernel.QueryFullProcessImageNameW.side_effect = changed
        self.assert_probe_refused()
        self.api.assert_called_once()

    def test_exited_process_before_bearer_request(self):
        self.kernel.WaitForSingleObject.side_effect = [258, 0, 0]
        self.assert_probe_refused()
        self.api.assert_not_called()

    def test_invalid_file_handle(self):
        self.kernel.CreateFileW.side_effect = [scm.ctypes.c_void_p(-1).value]
        self.assert_probe_refused()
        self.assertEqual(self.kernel.OpenProcess.call_count, 1)

    def test_api_error_cannot_authorize_uninstall_of_reused_pid(self):
        self.client.getresponse.return_value.status = 200
        self.kernel.WaitForSingleObject.side_effect = [258, 0]
        self.assert_probe_refused()

    def test_stale_handle(self):
        self.kernel.WaitForSingleObject.side_effect = lambda *args: 0
        self.assert_probe_refused()

    def test_same_bytes_different_installed_image(self):
        def replace(*args):
            path = self.bin / 'velumd.exe'
            path.rename(self.temp / 'old')
            shutil.copyfile(self.temp / 'old', path)
            return IDLE
        self.api.side_effect = replace
        self.assert_probe_refused()

    def test_unconfirmed_exit_never_retries_or_uninstalls(self):
        self.kernel.WaitForSingleObject.side_effect = lambda *args: 258
        with self.assertRaisesRegex(RuntimeError, 'unexpected exit'):
            self.exercise()
        self.kernel.TerminateProcess.assert_called_once()
        self.assertEqual(self.launch.call_count, 1)
        self.api.assert_called_once()

    def test_same_pid_never_counts_as_restart(self):
        self.kernel.TerminateProcess.side_effect = lambda *args: True
        with patch.object(scm.time, 'monotonic', side_effect=[1, 32]), self.assertRaisesRegex(RuntimeError, 'restart'):
            self.exercise()
        self.kernel.TerminateProcess.assert_called_once()
        self.assertEqual(self.launch.call_count, 1)
        self.api.assert_called_once()

    def test_wrong_listener_after_restart_never_receives_token_or_uninstall(self):
        def changed(*args):
            self.restart(*args)
            self.running['listeners'] = ['127.0.0.1|999']
            return True
        self.kernel.TerminateProcess.side_effect = changed
        with self.assertRaisesRegex(RuntimeError, 'listener'):
            self.exercise()
        self.api.assert_called_once()
        self.assertEqual(self.launch.call_count, 1)

    def test_replaced_token_after_restart_blocks_authentication_and_cleanup(self):
        def changed(*args):
            self.restart(*args)
            self.token.rename(self.temp / 'old')
            self.token.write_bytes(TOKEN.encode() + b'\n')
            return True
        self.kernel.TerminateProcess.side_effect = changed
        with self.assertRaisesRegex(RuntimeError, 'credential changed'):
            self.exercise()
        self.api.assert_called_once()
        self.assertEqual(self.launch.call_count, 1)

    def test_recovery_waits_for_scm(self):
        states = iter([(4, 1234), (1, 0), (2, 5678)])
        def pending(*args):
            self.status(*args)
            args[2][1], args[2][7] = next(states, (4, 5678))
            return True
        self.manager.QueryServiceStatusEx.side_effect = pending
        with patch.object(scm.time, 'sleep') as sleep:
            self.exercise()
        self.assertEqual(sleep.call_count, 2)
        self.kernel.TerminateProcess.assert_called_once()

    def test_recovered_service_must_be_disconnected(self):
        self.api.side_effect = [IDLE, IDLE | dict(state='connected')]
        with self.assertRaisesRegex(RuntimeError, 'disconnected'):
            self.exercise()
        self.assertEqual(self.launch.call_count, 1)

    def test_bad_auth_fails_but_known_install_is_cleaned(self):
        self.client.getresponse.return_value.status = 200
        with self.assertRaisesRegex(RuntimeError, '401|rejected'):
            self.exercise()
        self.assertFalse(self.root.exists())
        self.api.assert_not_called()

    def test_idle_status_requires_bool_and_no_active_engine(self):
        for change in (dict(connectionPending=True), dict(engineState='running'), dict(state='connecting'),
                       dict(tunAllowed=0), dict(tunAllowed=True), dict(serviceMode='console'),
                       dict(xrayAvailable=False)):
            self.api.return_value = IDLE | change
            with self.subTest(change=change), patch.object(scm, 'scm_state', return_value=self.running), \
                    self.assertRaises(RuntimeError):
                scm.check_idle(TOKEN, self.running, 123)

    def test_listener_swap_blocks_bearer_request(self):
        with patch.object(scm, 'scm_state', return_value=EMPTY), self.assertRaisesRegex(RuntimeError, 'owner'):
            scm.check_idle(TOKEN, self.running, 123)
        self.api.assert_not_called()

    def test_preexisting_objects_and_incomplete_query_block_clean_entry(self):
        self.assertTrue(scm.absent(EMPTY))
        for change in (dict(registered=True), dict(key=True), dict(event=True),
                       dict(images=['foreign']), dict(listeners=['::1|3456']), dict(listeners=None)):
            with self.subTest(change=change):
                self.assertFalse(scm.absent(EMPTY | change))

    def test_partial_install_does_not_authorize_deletion(self):
        def partial(*args, **kwargs):
            self.root.mkdir()
            self.token.write_bytes(b'unknown')
            raise RuntimeError('partial install')
        self.launch.side_effect = partial
        with self.assertRaisesRegex(RuntimeError, 'partial install'):
            self.exercise()
        self.assertEqual(self.token.read_bytes(), b'unknown')
        self.assertEqual(self.launch.call_count, 1)

    def test_unexpected_content_blocks_destructive_cleanup(self):
        extra = self.root / 'foreign'
        self.api.side_effect = lambda *args: extra.write_bytes(b'preserve') and IDLE
        with self.assertRaisesRegex(RuntimeError, 'Unexpected service tree'):
            self.exercise()
        self.assertEqual(extra.read_bytes(), b'preserve')
        self.assertEqual(self.launch.call_count, 1)

    def test_replaced_token_refused_even_when_contents_match(self):
        def replace_same_token(*args):
            self.token.rename(self.temp / 'old')
            self.token.write_bytes((self.temp / 'old').read_bytes())
            return IDLE
        self.api.side_effect = replace_same_token
        with self.assertRaisesRegex(RuntimeError, 'changed during check'):
            self.exercise()
        self.assertTrue(self.token.exists())
        self.assertEqual(self.launch.call_count, 1)

    def test_modified_published_binary_blocks_uninstall(self):
        self.api.side_effect = lambda *args: (self.bin / 'xray.exe').write_bytes(b'other') and IDLE
        with self.assertRaisesRegex(RuntimeError, 'executable mismatch'):
            self.exercise()
        self.assertEqual(self.launch.call_count, 1)

    def test_failure_report_never_includes_credential_or_acl(self):
        with patch.dict(os.environ, RUNNER_TEMP=str(self.temp), GITHUB_SHA='revision'), \
                patch.object(scm, 'check_host', return_value=self.root), \
                patch.object(scm, 'scm_state', side_effect=lambda: self.running if self.bin.exists() else EMPTY), \
                patch.object(scm.runtime, 'stage_packaged_engines', return_value='archive') as stage, \
                patch.object(scm.runtime, 'snapshot'), patch.object(scm.runtime, 'check_baseline'), \
                patch.object(scm.runtime, 'wait_for_baseline', side_effect=RuntimeError('baseline')), \
                self.assertRaisesRegex(RuntimeError, 'baseline'):
            scm.run()
        stage.assert_called_once_with(self.temp, include_xray=True)
        raw = (self.temp / 'velum-runtime-scm.json').read_text(encoding='utf-8')
        self.assertNotIn(TOKEN, raw)
        self.assertNotIn('acl', raw)
        report = json.loads(raw)
        self.assertIs(report['passed'], False)
        self.assertEqual(report['sha256'], self.hashes)
        self.assertEqual(report['archive_sha256'], 'archive')


if __name__ == '__main__':
    unittest.main()
