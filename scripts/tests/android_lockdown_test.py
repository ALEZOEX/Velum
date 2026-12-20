"""Offline recovery observer checks. No system settings or emulator access."""
import importlib.util
import sys
import unittest
from contextlib import redirect_stdout
from io import StringIO
from itertools import count
from pathlib import Path
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location(
    'guard', Path(__file__).resolve().parents[1] / 'test-android-lockdown.py')
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


class RecoveryTest(unittest.TestCase):
    def observe(self, processes, tunnels):
        with patch.object(guard, 'shell', side_effect=processes), \
                patch.dict(guard.lab, tunnels=Mock(side_effect=[range(n) for n in tunnels])), \
                patch.object(guard.time, 'monotonic', side_effect=[0, *range(len(tunnels))]), \
                patch.object(guard.time, 'sleep'), redirect_stdout(StringIO()):
            guard.wait_restart(b'123', seconds=1)

    def test_new_process_and_tunnel(self):
        self.observe([b'', b'456'], [0, 1])

    def test_stale_tunnel(self):
        with self.assertRaisesRegex(guard.lab['Failure'], 'No replacement'):
            self.observe([b'123', b'', b''], [1, 1, 1])

    def test_failed_or_late_recovery(self):
        for final in [0, 1]:
            with self.assertRaisesRegex(guard.lab['Failure'], 'Process seen'):
                self.observe([b'', b'456', b'456'], [0, 0, final])

    def test_no_second_tunnel(self):
        with self.assertRaisesRegex(guard.lab['Failure'], 'Multiple tunnels'):
            self.observe([b'456'], [2])

    def test_guest_observation_refuses_unreadable_interface_list(self):
        tunnels = guard.lab['tunnels']
        with patch.dict(tunnels.__globals__, shell=lambda _: b'request send failed: Permission denied'):
            with self.assertRaisesRegex(guard.lab['Failure'], 'Cannot read Android interfaces'):
                tunnels()

    def test_reboot_needs_process_interface_policy_and_http_in_both_families(self):
        net = dict(WIFI='2', MOBILE='3', VPN='4', under='[2]')
        links = Mock(side_effect=[{}, net])
        http = Mock()
        with patch.object(guard, 'shell', return_value=b'234') as shell, \
                patch.object(guard, 'ready') as ready, patch.object(guard.time, 'sleep'), \
                patch.dict(guard.lab, tunnels=lambda: [b'tun0'], uplinks=links, http=http), \
                patch.dict(guard.lab['expect_tunnels'].__globals__, tunnels=lambda: [b'tun0']), \
                redirect_stdout(StringIO()):
            guard.after_reboot()
        shell.assert_called_once_with('pidof app.velum || true')
        ready.assert_called_once_with()
        self.assertEqual(links.call_count, 2)
        self.assertEqual([x.args[0] for x in http.call_args_list], [guard.lab['IPV4'], guard.lab['IPV6']])


class UserStopTest(unittest.TestCase):
    def exercise(self, scenario='stop-app', processes=(), tunnels=(), user=b'0',
                 probe=b'nc: connect: Permission denied\nNC=1', restart_during_probe=False):
        pids, links = iter(processes), iter(tunnels)
        self.events = []
        self.log = StringIO()

        def fake_shell(command, **kwargs):
            if command == 'am get-current-user':
                return user
            if command == 'pidof app.velum':
                return b'456' if 'open' in self.events else b'123'
            if command.startswith('pidof app.velum ||'):
                if restart_during_probe and 'probe' in self.events:
                    return b'456'
                return next(pids, b'')
            if command == f'am {scenario} --user 0 app.velum':
                self.events.append('stop')
            elif command.startswith('toybox nc -w 3 10.0.2.2 19080 '):
                self.assertEqual(kwargs, {'data': b'\x05\x01\x00'})
                self.events.append('probe')
                return probe
            elif command.startswith('am start -n app.velum/.MainActivity '):
                self.events.append('open')
            else:
                self.fail('Unexpected shell command')
            return b''

        def interfaces():
            return range(1 if 'open' in self.events else next(links, 0))

        with patch('subprocess.Popen', side_effect=AssertionError('Offline tests only')), \
                patch.object(sys, 'argv', ['lockdown', scenario]), \
                patch.object(guard, 'shell', side_effect=fake_shell), \
                patch.object(guard, 'ready', side_effect=lambda: self.events.append('ready')), \
                patch.dict(guard.lab, tunnels=interfaces, http=self.events.append,
                           expect_tunnels=lambda n: self.assertEqual(n, 1)), \
                patch.object(guard.time, 'monotonic', side_effect=count()), \
                patch.object(guard.time, 'sleep'), redirect_stdout(self.log):
            guard.main()

    def test_explicit_stop_then_gui(self):
        http = [guard.lab['IPV4'], guard.lab['IPV6']]
        for scenario in ('stop-app', 'force-stop'):
            with self.subTest(scenario=scenario):
                self.exercise(scenario, processes=[b'123', b''], tunnels=[1, 1, 0])
                self.assertEqual(self.events, ['ready', *http, 'stop', 'ready', 'probe',
                                               'open', *http, 'ready'])

    def test_early_or_late_return_never_counts_as_manual_reopen(self):
        for processes, tunnels in [([b'456'], []), ([b''] * 20 + [b'456'], []), ([], [0, 1])]:
            with self.assertRaisesRegex(guard.lab['Failure'], 'Initiator unknown'):
                self.exercise(processes=processes, tunnels=tunnels)
            self.assertIn('OBSERVED stop-app before GUI', self.log.getvalue())
            self.assertNotIn('open', self.events)

    def test_incomplete_stop(self):
        for processes, tunnels in [([b'123'] * 20, []), ([], [1] * 20)]:
            with self.assertRaisesRegex(guard.lab['Failure'], 'still present'):
                self.exercise(processes=processes, tunnels=tunnels)
            self.assertNotIn('probe', self.events)

    def test_return_during_tcp_probe(self):
        with self.assertRaisesRegex(guard.lab['Failure'], 'Initiator unknown'):
            self.exercise('force-stop', restart_during_probe=True)
        self.assertIn('probe', self.events)
        self.assertNotIn('open', self.events)
        self.assertNotIn('PASS', self.log.getvalue())

    def test_no_false_lockdown_pass(self):
        for probe in (b'timeout\nNC=1', b'Permission denied', b'Permission denied\nNC=0',
                      b'Permission denied\nNC=126', b'\x05\x00\nNC=0', b'\x05\x00Permission denied\nNC=1'):
            with self.assertRaisesRegex(guard.lab['Failure'], 'Missing explicit'):
                self.exercise(probe=probe)
            self.assertNotIn('open', self.events)

    def test_no_stop_for_other_user(self):
        with self.assertRaisesRegex(guard.lab['Failure'], 'Expected Android user 0'):
            self.exercise('force-stop', user=b'10')
        self.assertNotIn('stop', self.events)


class RevokeTest(unittest.TestCase):
    def test_tunnel_loss_alone_does_not_count_as_revocation(self):
        baseline = [b'null', b'0', b'ACTIVATE_VPN: ignore; time=+2s']
        for tunnel, rows, expected in (
            ([], baseline, True), ([b'tun0'], baseline, False),
            ([], [b'app.velum', *baseline[1:]], False),
            ([], [b'null', b'1', baseline[-1]], False),
            ([], [*baseline[:2], b'ACTIVATE_VPN: allow;'], False),
            ([], [*baseline[:2], b'unknown'], False),
        ):
            with self.subTest(tunnel=tunnel, rows=rows), \
                    patch.object(guard, 'shell', side_effect=rows), \
                    patch.dict(guard.lab, tunnels=lambda: tunnel):
                self.assertEqual(guard.forgotten(), expected)

    def test_ambiguous_control_or_another_package_cannot_be_tapped(self):
        gear = '<node package="com.android.settings" resource-id="com.android.settings:id/settings_button"/>'
        title = '<node package="com.android.settings" text="Velum"/>'
        ui = guard.lab['wait_ui']
        for extra in (gear, '<node package="other" resource-id="other:id/settings_button"/>'):
            data = ('<hierarchy>' + title + gear + extra + '</hierarchy>').encode()
            with patch.dict(ui.__globals__, shell=lambda _: data):
                if extra == gear:
                    with self.assertRaisesRegex(guard.lab['Failure'], 'Ambiguous UI target'):
                        ui('Velum', resource=':id/settings_button', system=True,
                           package='com.android.settings', unique=True)
                else:
                    node = ui('Velum', resource=':id/settings_button', system=True,
                              package='com.android.settings', unique=True)
                    self.assertEqual(node.get('package'), 'com.android.settings')

    def test_unexpected_settings_confirmation_is_not_accepted(self):
        tap = Mock()
        with patch.object(guard, 'ready'), \
                patch.object(guard, 'shell', side_effect=[b'0', b'ACTIVATE_VPN: allow;', b'']), \
                patch.dict(guard.lab, tap=tap, wait_ui=Mock(side_effect=[
                    {}, {}, {'text': 'DISMISS'}])):
            with self.assertRaisesRegex(guard.lab['Failure'], 'Unexpected confirmation button'):
                guard.revoke()
            self.assertEqual(tap.call_count, 2)


if __name__ == '__main__':
    unittest.main()
