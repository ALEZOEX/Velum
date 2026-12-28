"""Offline signed WireGuard scenarios. No APK, NDK, process, socket or ADB access."""
import importlib.util
import unittest
from contextlib import nullcontext, redirect_stderr
from io import StringIO
from pathlib import Path
from unittest.mock import Mock, call, patch

spec = importlib.util.spec_from_file_location(
    'signed_wg', Path(__file__).resolve().parents[1] / 'test-android-signed-wireguard.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
OPTIONS = ['--previous', 'old.apk', '--apk', 'new.apk', '--ndk', 'ndk', '--core', '.']
HOSTED = ['--disposable', '--official', '--hosted', '--preview', '9', '--outage', '--require-first-http4']


class SignedWireGuardTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.enterContext(patch('os.umask'))
        self.enterContext(patch('tempfile.TemporaryDirectory', return_value=nullcontext('tmp')))
        self.args = lab.parser().parse_args(['--disposable-local', *OPTIONS, '--preview', '8'])
        self.e = e = Mock()
        e.guard.return_value = {'WIFI': '1', 'MOBILE': '2'}
        e.candidate.return_value = self.args.apk, 19007
        e.guest.return_value = (b'boot', 10011)
        e.owner.return_value = e.process.return_value = b'123'
        e.traffic.return_value = (b'123', ('42', 'tun0'))
        self.connection = (('55', 'tun1'), (21, 32))
        e.connection.side_effect = [(('55', 'tun1'), (20, 30)), self.connection, self.connection]
        e.stage.return_value = nullcontext('peer')
        self.sample = {'peerPid': 8, 'rejected': 0, 'http4': 1, 'http6': 1,
                       'udp4': 1, 'udp6': 1, 'dnsA': 1, 'dnsAAAA': 1}
        e.transmit.return_value = e.counters.return_value = self.sample
        e.direct.return_value = b'nc: connect: Permission denied\n\nNC=1'
        e.stopped.return_value = True
        self.enterContext(patch.dict(vars(lab), shell=e.shell, socks=lambda: nullcontext(e.server)))
        self.guard = lab.PREP['guard']
        self.enterContext(patch.dict(lab.PREP, guard=e.guard))
        self.candidate = lab.SIGNED['candidate']
        self.enterContext(patch.dict(lab.SIGNED, candidate=e.candidate))
        self.enterContext(patch.dict(lab.REC['UPGRADE'], install=e.install))
        self.enterContext(patch.dict(lab.REC, guest=e.guest, configure=e.configure, traffic=e.traffic,
                                     owner=e.owner, process=e.process))
        self.enterContext(patch.dict(lab.REC['ROUTES'], connection=e.connection))
        self.enterContext(patch.dict(lab.LOCK, stopped=e.stopped, direct_tcp=e.direct))
        self.enterContext(patch.dict(lab.LAB, active=e.active, emulator=e.emulator))
        self.stage = lab.WG['stage']
        self.enterContext(patch.dict(lab.WG, build_probe=e.build, local_guard=e.local,
                                     guard=e.wg_guard, stage=e.stage,
                                     import_from_downloads=e.saf, transmit=e.transmit, outage=e.outage,
                                     select_profile=e.select, witness=e.witness, counters=e.counters))

    def test_explicit_local_opt_in_and_preview(self):
        for options in ([], ['--disposable'], ['--disposable-l'], ['--disposable-local', '--preview', '9999'],
                        ['--disposable-local', '--preview', '--preview']):
            with self.subTest(options=options), redirect_stderr(StringIO()), self.assertRaises(SystemExit):
                lab.parser().parse_args(OPTIONS + options)
        for option, number in (([], 0), (['--preview'], 1), (['--preview', '8'], 8)):
            args = lab.parser().parse_args(['--disposable-local', *OPTIONS, *option])
            self.assertEqual(args.preview, number)
        self.args.disposable_local = False
        with self.assertRaises(Failure):
            lab.run(self.args)
        self.e.guard.assert_not_called()

    def test_guard_uplinks_and_signature_before_build_or_install(self):
        e = self.e
        self.args.outage = True
        e.guard.side_effect = [Failure('private lab'), {'WIFI': '1'}, e.guard.return_value]
        e.candidate.side_effect = Failure('certificate mismatch')
        for message in ('private lab', 'uplinks', 'certificate mismatch'):
            with self.assertRaisesRegex(Failure, message):
                lab.run(self.args)
        e.candidate.assert_called_once_with(self.args)
        e.build.assert_not_called()
        e.install.assert_not_called()
        e.stage.assert_not_called()

    def test_incomplete_or_mixed_hosted_flags_fail_before_guest_access(self):
        for options in (['--hosted'], ['--hosted', '--disposable'], ['--hosted', '--official'],
                        ['--disposable', '--official'], ['--disposable-local', '--official'],
                        ['--disposable-local', '--disposable'], HOSTED[:3], HOSTED[:4],
                        [*HOSTED, '--disposable-local']):
            with self.subTest(options=options), redirect_stderr(StringIO()), self.assertRaises((SystemExit, Failure)):
                lab.run(lab.parser().parse_args(OPTIONS + options))
        self.e.guard.assert_not_called()
        self.e.install.assert_not_called()

    def test_hosted_verifies_adjacent_official_apks_and_strict_outage(self):
        args = lab.parser().parse_args(OPTIONS + HOSTED)
        e = self.e
        e.candidate.side_effect = self.candidate
        e.adjacent.return_value = (19007, 19008)
        with (patch.dict('os.environ', lab.PREP['HOSTED']),
              patch.object(Path, 'resolve', autospec=True, side_effect=lambda path, **kw: path),
              patch.dict(self.candidate.__globals__['CHECK'], check_apk=e.check_apk),
              patch.dict(lab.SIGNED['SIGNED'], verify_adjacent=e.adjacent, verify_pair=e.pair)):
            lab.run(args)
        e.guard.assert_called_once_with(disposable_local=False)
        e.adjacent.assert_called_once_with(args.previous, args.apk, 9, official=True)
        e.pair.assert_not_called()
        e.install.assert_called_once_with(args.apk, 19008, replace=False)
        e.local.assert_not_called()
        self.assertGreater(e.wg_guard.call_count, 1)
        self.assertEqual(e.emulator.call_count, e.wg_guard.call_count)
        e.guest.assert_any_call('lockdown', 19008)
        e.outage.assert_called_once_with('peer', require_first_http4=True)
        e.direct.assert_called_once()

    def test_hosted_dispatch_rechecked_before_import(self):
        args = lab.parser().parse_args(OPTIONS + HOSTED)
        with patch.dict('os.environ', {'RUNNER_ENVIRONMENT': 'self-hosted'}):
            with patch.dict(lab.PREP, guard=self.guard), self.assertRaisesRegex(lab.PREP['LAB']['Failure'], 'hosted'):
                lab.run(args)
            self.e.candidate.assert_not_called()
            # Simulate the dispatch changing after the initial guard.
            with self.assertRaisesRegex(Failure, 'dispatch'):
                lab.run(args)
        self.e.local.assert_not_called()
        self.e.wg_guard.assert_not_called()
        self.e.saf.assert_not_called()

    def test_hosted_lost_isolation_aborts_before_import(self):
        args = lab.parser().parse_args(OPTIONS + HOSTED)
        self.e.wg_guard.side_effect = Failure('isolation')
        with patch.dict('os.environ', lab.PREP['HOSTED']), self.assertRaisesRegex(Failure, 'isolation'):
            lab.run(args)
        self.e.emulator.assert_not_called()
        self.e.saf.assert_not_called()

    def test_import_switch_negative_controls_and_stop(self):
        lab.run(self.args)
        e = self.e
        e.guard.assert_called_once_with(disposable_local=True)
        e.candidate.assert_called_once_with(self.args)
        e.install.assert_called_once_with(self.args.apk, 19007, replace=False)
        e.configure.assert_called_once_with('lockdown')
        e.guest.assert_any_call('normal', 19007)
        e.guest.assert_any_call('lockdown', 19007)
        e.transmit.assert_called_once_with('peer', require_dns=True)
        e.outage.assert_not_called()
        e.select.assert_called_once_with('VelumLab')
        e.active.assert_called_once_with(lab.WG['NAME'])
        e.shell.assert_called_once_with('am force-stop --user 0 app.velum')
        self.assertEqual(e.witness.call_args_list, [call('outage'), call('lockdown-udp')])
        self.assertEqual([name for name, _, _ in e.mock_calls if name in {
            'traffic', 'saf', 'transmit', 'select', 'witness', 'shell', 'direct'}],
            ['traffic', 'saf', 'transmit', 'select', 'traffic', 'witness', 'traffic',
             'shell', 'witness', 'direct'])

    def test_outage_same_vpn_required(self):
        self.args.outage = True
        self.e.connection.side_effect = [(('55', 'tun1'), (1, 2)), self.connection, (('56', 'tun1'), (24, 34))]
        with self.assertRaisesRegex(Failure, 'during outage'):
            lab.run(self.args)
        self.e.outage.assert_called_once_with('peer', require_first_http4=False)
        self.e.select.assert_not_called()

    def test_changed_boot_or_package_aborts_before_saf(self):
        self.e.guest.side_effect = [(b'boot', 10011), (b'boot', 10012)]
        with self.assertRaisesRegex(Failure, 'UID changed'):
            lab.run(self.args)
        self.e.saf.assert_not_called()

    def test_stalled_tun_rejects_successful_wg_probe(self):
        self.e.connection.side_effect = [(('55', 'tun1'), (21, 5)), self.connection]
        with self.assertRaisesRegex(Failure, 'bidirectional'):
            lab.run(self.args)
        self.e.select.assert_not_called()

    def test_silent_client_cannot_hide_peer_delivery(self):
        self.e.counters.side_effect = [self.sample, dict(self.sample, udp6=2)]
        with self.assertRaisesRegex(Failure, 'peer saw traffic'):
            lab.run(self.args)
        self.e.shell.assert_not_called()

    def test_late_delivery_during_stop_fails(self):
        self.e.counters.side_effect = [self.sample, self.sample, dict(self.sample, http4=2)]
        with self.assertRaisesRegex(Failure, 'peer saw traffic'):
            lab.run(self.args)
        self.e.direct.assert_called_once()

    def test_outage_and_return(self):
        self.args.outage = True
        lab.run(self.args)
        self.e.outage.assert_called_once_with('peer', require_first_http4=False)
        self.e.select.assert_called_once_with('VelumLab')
        self.e.direct.assert_called_once()

    def test_unexpected_error_does_not_expose_profile_material_on_stderr(self):
        self.e.outage.side_effect = RuntimeError('private-test-marker')
        output = StringIO()
        with redirect_stderr(output), self.assertRaises(SystemExit) as failure:
            lab.main(['--disposable-local', *OPTIONS, '--preview', '8', '--outage', '--require-first-http4'])
        self.assertEqual(failure.exception.code, 1)
        self.assertIn('FAIL RuntimeError', output.getvalue())
        self.assertNotIn('private-test-marker', output.getvalue())

    def test_strict_outage_propagates_first_request_failure_after_recovery(self):
        args = lab.parser().parse_args(['--disposable-local', *OPTIONS, '--preview', '8',
                                        '--outage', '--require-first-http4'])
        self.e.outage.side_effect = Failure('first HTTP4 lost')
        with self.assertRaisesRegex(Failure, 'first HTTP4 lost'):
            lab.run(args)
        self.e.outage.assert_called_once_with('peer', require_first_http4=True)
        self.e.select.assert_not_called()
        self.e.direct.assert_not_called()

    def test_strict_without_outage_aborts_before_guest_access(self):
        self.args.require_first_http4 = True
        with self.assertRaisesRegex(Failure, 'requires --outage'):
            lab.run(self.args)
        self.e.guard.assert_not_called()
        self.e.install.assert_not_called()

    def test_negative_probes_require_working_socks_on_both_sides(self):
        session = self.e.traffic.return_value
        self.e.traffic.side_effect = [session, session, (b'123', ('43', 'tun0'))]
        with self.assertRaisesRegex(Failure, 'SOCKS session'):
            lab.run(self.args)
        self.e.shell.assert_not_called()

    def test_timeout_does_not_count_as_lockdown_denial(self):
        self.e.direct.return_value = b'nc: timeout\n\nNC=1'
        with self.assertRaisesRegex(lab.LOCK['lab']['Failure'], 'explicit Lockdown denial'):
            lab.run(self.args)

    def test_partial_push_removes_both_fixtures_and_stops_peer(self):
        stage = self.stage
        module = stage.__wrapped__.__globals__
        e = self.e
        process = e.popen.return_value
        process.poll.return_value = None
        process.returncode = 0
        e.adb.side_effect = [None, Failure('partial push')]
        with (patch.dict(module, shell=e.shell), patch.dict(module['LAB'], adb=e.adb),
              patch('subprocess.Popen', e.popen), patch.object(Path, 'is_file', return_value=True),
              patch.object(Path, 'exists', return_value=False), self.assertRaisesRegex(Failure, 'partial push'),
              stage(Path('tmp'), Path('core'), Path('probe'), e.check)):
            self.fail('unexpected successful staging')
        self.assertEqual([c.args[0] for c in e.shell.call_args_list if c.args[0].startswith('rm ')],
                         [f'rm -f {path} && test ! -e {path}' for path in (lab.WG['PROBE'], lab.WG['DOWNLOAD'])])
        self.assertEqual(e.check.call_count, 3)
        process.terminate.assert_called_once()
        process.wait.assert_called_once_with(timeout=8)


if __name__ == '__main__':
    unittest.main()
