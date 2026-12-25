"""Offline recovery observer checks. No system settings or emulator access."""
import importlib.util
import sys
import unittest
from contextlib import contextmanager, redirect_stdout
from io import StringIO
from itertools import count
from pathlib import Path
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location(
    'guard', Path(__file__).resolve().parents[1] / 'test-android-lockdown.py')
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


@contextmanager
def guest(run, user=b'0'):
    def fake_shell(command, **kwargs):
        fixed = {'getprop ro.build.version.sdk': b'34', 'id -u': b'2000', 'am get-current-user': user}
        if command in fixed:
            return fixed[command]
        return run(command, **kwargs)

    with patch('subprocess.Popen', side_effect=AssertionError('Offline tests only')), \
            patch.dict(guard.lab, isolation=Mock(), emulator=Mock()), \
            patch.object(guard, 'shell', side_effect=fake_shell) as shell:
        yield shell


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
        events = []

        def fake_shell(command):
            events.append(command)
            return {'pidof app.velum || true': b'234',
                    'settings get secure always_on_vpn_app': b'app.velum',
                    'settings get secure always_on_vpn_lockdown': b'1'}[command]

        with guest(fake_shell), patch.object(guard.time, 'sleep'), \
                patch.dict(guard.lab, tunnels=lambda: [b'tun0'], uplinks=links, http=events.append), \
                patch.dict(guard.lab['expect_tunnels'].__globals__, tunnels=lambda: [b'tun0']), \
                redirect_stdout(StringIO()):
            guard.after_reboot()
        self.assertEqual(links.call_count, 2)
        settings = ['settings get secure always_on_vpn_app', 'settings get secure always_on_vpn_lockdown']
        self.assertEqual(events, ['pidof app.velum || true', *settings, guard.lab['IPV4'],
                                  guard.lab['IPV6'], *settings])

    def test_crash_rejects_unrelated_or_unconfirmed_denials(self):
        for result in (b'sh: toybox: Permission denied', b'nc: connect: Permission denied\nNC=0',
                       b'nc: connect: Connection refused\nNC=1', b'nc: connect: Permission denied'):
            with self.subTest(result=result), patch('subprocess.Popen', side_effect=AssertionError), \
                    patch.object(guard, 'shell', side_effect=[b'123', b'', b'', result]), \
                    patch.dict(guard.lab, tunnels=lambda: []), patch.object(guard, 'ready'), \
                    patch.object(guard, 'wait_restart'), patch.object(guard, 'both'), \
                    redirect_stdout(StringIO()) as log:
                with self.assertRaisesRegex(guard.lab['Failure'], 'Missing explicit'):
                    guard.crash()
                self.assertNotIn('PASS', log.getvalue())

    def test_crash_does_not_confirm_denial_if_tun_returns_during_probe(self):
        denied = b'nc: connect: Permission denied\n\nNC=1'
        with guest(Mock(side_effect=[b'123', b'', b'', denied])), \
                patch.dict(guard.lab, tunnels=Mock(side_effect=[[], [b'tun0']])), \
                patch.object(guard, 'ready'), patch.object(guard, 'wait_restart'), \
                patch.object(guard, 'both'), redirect_stdout(StringIO()) as log:
            guard.crash()
        self.assertIn('UNVERIFIED direct TCP denial', log.getvalue())
        self.assertNotIn('PASS direct TCP', log.getvalue())


class UserStopTest(unittest.TestCase):
    def exercise(self, scenario='stop-app', processes=(), tunnels=(), user=b'0',
                 probe=b'nc: connect: Permission denied\nNC=1', restart_during_probe=False,
                 policy_change=None):
        pids, links = iter(processes), iter(tunnels)
        self.events = []
        self.log = StringIO()

        def fake_shell(command, **kwargs):
            if command.startswith('settings get secure '):
                owner, flag = b'app.velum', b'1'
                if policy_change and policy_change[0] in self.events:
                    _, owner, flag = policy_change
                if command == 'settings get secure always_on_vpn_app':
                    return owner
                if command == 'settings get secure always_on_vpn_lockdown':
                    self.events.append('ready')
                    return flag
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

        with guest(fake_shell, user), patch.object(sys, 'argv', ['lockdown', scenario]), \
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
                self.assertEqual(self.events, ['ready', *http, 'ready', 'stop', 'ready', 'probe',
                                               'ready', 'open', *http, 'ready'])

    def test_force_stop_checks_policy_after_http_and_on_both_sides_of_probe(self):
        for event, forbidden in ((guard.lab['IPV6'], 'stop'), ('stop', 'probe'), ('probe', 'open')):
            for owner, flag in ((b'other', b'1'), (b'app.velum', b'0')):
                with self.subTest(event=event, owner=owner, flag=flag):
                    with self.assertRaisesRegex(guard.lab['Failure'], 'Always-on and Lockdown'):
                        self.exercise('force-stop', policy_change=(event, owner, flag))
                    self.assertNotIn(forbidden, self.events)
                    self.assertNotIn('PASS', self.log.getvalue())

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
                      b'Permission denied\nNC=126', b'\x05\x00\nNC=0', b'\x05\x00Permission denied\nNC=1',
                      b'nc: connect: Connection refused\nNC=1', b'sh: toybox: Permission denied\nNC=1',
                      b'nc: connect: Permission denied\nNC=1\nNC=1'):
            with self.subTest(probe=probe):
                with self.assertRaisesRegex(guard.lab['Failure'], 'Missing explicit'):
                    self.exercise(probe=probe)
                self.assertNotIn('open', self.events)

    def test_no_stop_for_other_user(self):
        with self.assertRaisesRegex(guard.lab['Failure'], 'Expected Android user 0'):
            self.exercise('force-stop', user=b'10')
        self.assertNotIn('stop', self.events)

    def test_no_guest_commands_after_failed_lab_check(self):
        for check in ('isolation', 'emulator'):
            with self.subTest(check=check), guest(Mock()) as shell:
                guard.lab[check].side_effect = guard.lab['Failure']('Wrong lab')
                with self.assertRaisesRegex(guard.lab['Failure'], 'Wrong lab'):
                    guard.user_stop('force-stop')
                shell.assert_not_called()


class RevokeTest(unittest.TestCase):
    def exercise(self, probe=b'\x05\x00\nNC=0', final=(b'null', b'0', b'allow')):
        self.events = []
        targets = iter(['gear', 'forget', 'FORGET', 'CANCEL', 'connect', 'OK'])

        def fake_shell(command, **kwargs):
            if 'OK' in self.events:
                owner, flag, grant = final
            elif 'FORGET' in self.events:
                owner, flag, grant = b'null', b'0', b'ignore'
            else:
                owner, flag, grant = b'app.velum', b'1', b'allow'
            if command == 'settings get secure always_on_vpn_app':
                return owner
            if command == 'settings get secure always_on_vpn_lockdown':
                return flag
            if command == 'cmd appops get app.velum ACTIVATE_VPN':
                return b'ACTIVATE_VPN: ' + grant + b';'
            if command.startswith('toybox nc -w 3 10.0.2.2 19080 '):
                self.assertEqual(kwargs, {'data': b'\x05\x01\x00'})
                self.events.append('direct')
                return probe
            if command == 'am force-stop --user 0 app.velum':
                self.events.append('stop')
            elif command not in ('am start -W -a android.settings.VPN_SETTINGS',
                                 'am start -W -n app.velum/.MainActivity'):
                self.fail('Unexpected command during revocation')
            return b''

        with guest(fake_shell), patch.dict(
                guard.lab, wait_ui=lambda *args, **kwargs: {'text': next(targets)},
                tap=lambda node: self.events.append(node['text']), tunnels=lambda: [],
                active=self.events.append, http=self.events.append, expect_tunnels=Mock()), \
                redirect_stdout(StringIO()):
            guard.revoke()

    def test_direct_control_precedes_cold_start_and_manual_grant(self):
        self.exercise()
        self.assertEqual(self.events, ['gear', 'forget', 'FORGET', 'direct', 'stop', 'CANCEL',
                                       'connect', 'OK', 'VelumLab', guard.lab['IPV4'], guard.lab['IPV6']])

    def test_lost_peer_or_continued_denial_aborts_before_force_stop(self):
        for result in (b'\nNC=0', b'timeout\nNC=1', b'nc: connect: Permission denied\n\nNC=1',
                       b'\x05\xff\nNC=0', b'\x05\x00\nNC=1'):
            with self.subTest(probe=result):
                with self.assertRaisesRegex(guard.lab['Failure'], 'Missing direct SOCKS'):
                    self.exercise(probe=result)
                self.assertNotIn('stop', self.events)

    def test_manual_grant_must_leave_both_os_switches_off(self):
        for final in ((b'app.velum', b'0', b'allow'), (b'null', b'1', b'allow'), (b'null', b'0', b'ignore')):
            with self.subTest(final=final):
                with self.assertRaisesRegex(guard.lab['Failure'], 'Unexpected OS policy'):
                    self.exercise(final=final)
                self.assertNotIn(guard.lab['IPV4'], self.events)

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
                    guest(Mock(side_effect=rows)), \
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
                guest(Mock(side_effect=[b'ACTIVATE_VPN: allow;', b''])), \
                patch.dict(guard.lab, tap=tap, wait_ui=Mock(side_effect=[
                    {}, {}, {'text': 'DISMISS'}])):
            with self.assertRaisesRegex(guard.lab['Failure'], 'Unexpected confirmation button'):
                guard.revoke()
            self.assertEqual(tap.call_count, 2)


if __name__ == '__main__':
    unittest.main()
