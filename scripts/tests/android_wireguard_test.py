"""Offline checks for the Android packet oracle. No ADB or VPN calls."""
import importlib.util
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location(
    'probe', Path(__file__).resolve().parents[1] / 'test-android-wireguard.py')
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)
Failure = probe.LAB['Failure']
NONCE = 'a' * 32
SILENCE = (b'HTTP4 NO-REPLY closed stage=receive\nHTTP6 NO-REPLY unreachable stage=connect\n'
           b'UDP4 NO-REPLY timeout\nUDP6 NO-REPLY denied\n\nRC=0')


class DownloadsTest(unittest.TestCase):
    def test_scrolled_server_selection_matches_both_rows_in_both_directions(self):
        anchor = {'bounds': '[40,682][680,902]', 'enabled': 'true'}
        for selected, other in [(probe.NAME, 'VelumLab'), ('VelumLab', probe.NAME)]:
            ui, tap, active = Mock(side_effect=['tab', anchor, 'row']), Mock(), Mock()
            with patch.dict(probe.LAB, wait_ui=ui, tap=tap, active=active), patch.object(probe, 'shell') as shell:
                probe.select_profile(selected)
            shell.assert_called_once_with('input swipe 360 792 360 396 400')
            self.assertEqual(ui.call_args.args, (selected, other))
            self.assertTrue(ui.call_args.kwargs['unique'])
            self.assertEqual([call.args[0] for call in tap.call_args_list], ['tab', 'row'])
            active.assert_called_once_with(selected)

    def test_missing_import_never_taps_a_neighbour(self):
        anchor = {'bounds': '[80,600][640,800]', 'enabled': 'true'}
        ui, tap = Mock(side_effect=['tab', anchor, Failure('missing')]), Mock()
        with patch.dict(probe.LAB, wait_ui=ui, tap=tap, active=self.fail), \
                patch.object(probe, 'shell'), self.assertRaisesRegex(Failure, 'missing'):
            probe.select_profile(probe.NAME)
        tap.assert_called_once_with('tab')

    def test_timeout_does_not_log_untrusted_ui_text(self):
        wait = probe.LAB['wait_ui']
        xml = b'<hierarchy><node package="app.velum" text="private"/><node package="app.velum" text="Ready"/></hierarchy>'
        with patch.dict(wait.__globals__, shell=lambda *args: xml), \
                patch('time.monotonic', side_effect=[0, 1, 31]), patch('time.sleep'), \
                self.assertRaises(Failure) as failure:
            wait('Ready', 'Connected')
        self.assertIn('inScope=True expected=[True, False]', str(failure.exception))
        self.assertNotIn('private', str(failure.exception))

    def test_alternative_root_requires_the_expected_system_picker(self):
        wait = probe.LAB['wait_ui']
        xml = b'''<hierarchy>
            <node package="app.velum" text="Downloads"/>
            <node package="other.picker" text="Downloads"/>
            <node package="com.android.documentsui" text="Recent"/>
        </hierarchy>'''
        with patch.dict(wait.__globals__, shell=lambda *args: xml):
            root = wait('Downloads', alternative_targets=('Recent',), package='com.android.documentsui',
                        system=True, unique=True)
            self.assertEqual(root.get('text'), 'Recent')
            with self.assertRaises(Failure):
                wait('Downloads', 'another requirement', alternative_targets=('Recent',))

    def test_selects_only_the_file_title_in_downloads(self):
        item = {'resource-id': 'android:id/title'}
        for root in ('Recent', 'Downloads'):
            drawer = [{'text': 'Show roots'}, {'text': 'Downloads'}] if root == 'Recent' else []
            ui = Mock(side_effect=[{'text': root}, *drawer, item])
            tap = Mock()
            with self.subTest(root=root), patch.dict(probe.LAB, wait_ui=ui, tap=tap):
                probe.select_download()
                self.assertEqual([call.args[0] for call in tap.call_args_list], [*drawer, item])
                self.assertEqual(ui.call_args.args, ('Velum-Test.conf', 'Downloads', 'Files in Downloads'))
                self.assertTrue(all(call.kwargs['system'] and call.kwargs['package'] == 'com.android.documentsui'
                                    for call in ui.call_args_list))
                self.assertTrue(ui.call_args.kwargs['unique'])

    def test_refuses_a_preview_control(self):
        ui = Mock(side_effect=[{'text': 'Downloads'}, {'resource-id': 'android:id/preview_icon'}])
        with patch.dict(probe.LAB, wait_ui=ui, tap=self.fail), self.assertRaises(Failure):
            probe.select_download()


class RebootTest(unittest.TestCase):
    initial = b'12345678-1234-1234-1234-123456789abc'
    changed = b'87654321-1234-1234-1234-123456789abc'

    def test_requires_local_lab_before_adb(self):
        with patch.dict('os.environ', {'ANDROID_SERIAL': 'other'}, clear=True), \
                patch('sys.argv', ['wg', '--core', '.', '--ndk', '.', '--reboot']), \
                patch('subprocess.Popen', side_effect=AssertionError('unexpected command')), \
                self.assertRaisesRegex(Failure, 'private HOME'):
            probe.main()

    def test_refuses_foreign_avd_or_extra_device(self):
        adb = Mock(return_value=b'List of devices attached\nemulator-5560\tdevice\nother\tdevice\n')
        avd = Mock(side_effect=Failure('foreign'))
        with patch.dict(probe.PREP, local_environment=Mock(), local_avd=avd), \
                patch.dict(probe.PEER, isolation=Mock()), patch.dict(probe.LAB, adb=adb), \
                patch.object(Path, 'exists', return_value=False), patch.object(probe, 'guard', self.fail):
            with self.assertRaisesRegex(Failure, 'foreign'):
                probe.reboot(None, {})
            adb.assert_not_called()
            avd.side_effect = None
            with self.assertRaisesRegex(Failure, 'one online'):
                probe.reboot(None, {})
            adb.assert_called_once_with('devices')

    def simulate(self, *, old=initial, new=changed, complete=b'1', fault=None):
        self.events = []
        before = dict(http4=5, http6=5, udp4=5, udp6=5, dnsA=5, dnsAAAA=5, peerPid=33, rejected=0)
        counts = dict(before, peerPid=34) if fault == 'peer' else before.copy()
        ids = Mock(side_effect=[old, Failure('offline'), old, new])

        def shell(command, **kwargs):
            if command == 'cat /proc/sys/kernel/random/boot_id':
                return ids()
            if command == 'getprop sys.boot_completed':
                return complete
            self.events.append(command)

        def wait(predicate, seconds, message):
            if not any(predicate() for _ in range(3)):
                raise Failure(message)

        def witness(mode='', *, nonce=None):
            self.events.append(mode or 'traffic')
            if not mode:
                for key in ('http4', 'http6', 'udp4', 'udp6', 'dnsA', 'dnsAAAA'):
                    if key != fault:
                        counts[key] += 1
                counts.update(http4Ids=[nonce], http6Ids=[nonce])

        def check():
            if self.events and fault == 'policy':
                raise Failure('policy changed')
            self.events.append('guard')

        with patch('subprocess.Popen', side_effect=AssertionError('offline only')), \
                patch.object(probe, 'local_guard', check), patch.object(probe, 'guard'), \
                patch.object(probe, 'shell', shell), patch.object(probe, 'witness', witness), \
                patch.object(probe, 'counters', side_effect=lambda folder: counts.copy()), \
                patch.dict(probe.LAB, adb=self.events.append, expect_tunnels=Mock(), uplinks=Mock(return_value={})), \
                patch.dict(probe.LOCK, wait_until=wait, ready_networks=lambda: fault != 'network',
                           wait_restart=lambda pid: self.events.append(('restart', pid))), \
                redirect_stdout(StringIO()):
            probe.reboot(None, before)

    def test_waits_for_new_boot_and_data_before_gui(self):
        self.simulate()
        self.assertEqual(self.events, ['guard', 'reboot', 'guard', ('restart', None), 'traffic',
                                       'system-dns', 'guard', 'input keyevent KEYCODE_WAKEUP',
                                       'wm dismiss-keyguard', 'input keyevent KEYCODE_HOME'])

    def test_invalid_or_incomplete_boot_cannot_reach_probe(self):
        for args in (dict(old=b'invalid'), dict(new=b'invalid'), dict(new=self.initial), dict(complete=b'0'),
                     dict(fault='policy'), dict(fault='network')):
            with self.subTest(args=args):
                with self.assertRaises(Failure):
                    self.simulate(**args)
                self.assertEqual(self.events.count('reboot'), 0 if 'old' in args else 1)
                self.assertNotIn('traffic', self.events)

    def test_post_reboot_requires_fresh_traffic_on_original_peer(self):
        for key in ('peer', 'http4', 'http6', 'udp4', 'udp6', 'dnsA', 'dnsAAAA'):
            with self.subTest(fault=key):
                with self.assertRaises(Failure):
                    self.simulate(fault=key)
                self.assertEqual(self.events[-1], 'system-dns')


class PeerEvidence(unittest.TestCase):
    def setUp(self):
        self.before = dict(http4=5, http6=5, udp4=5, udp6=5, dnsA=5, dnsAAAA=5, peerPid=33, rejected=0)
        self.after = dict(http4=6, http6=6, udp4=6, udp6=6, dnsA=6, dnsAAAA=6, peerPid=33, rejected=0,
                          http4Ids=[NONCE], http6Ids=[NONCE])

    def test_all_protocols_require_new_packets(self):
        probe.check_counters(self.before, self.after, require_dns=True, nonce=NONCE)
        for key in ('http4', 'http6', 'udp4', 'udp6', 'dnsA', 'dnsAAAA'):
            stale = {**self.after, key: 5}
            with self.subTest(key=key), self.assertRaises(Failure):
                probe.check_counters(self.before, stale, require_dns=True, nonce=NONCE)

    def test_only_cached_dns_can_skip_increments(self):
        cached = dict(self.after, dnsAAAA=5, dnsA=5)
        probe.check_counters(self.before, cached, require_dns=False, nonce=NONCE)
        for key, value in (('dnsA', 4), ('peerPid', 34), ('udp6', 5), ('rejected', 1), ('http4', True)):
            with self.subTest(key=key), self.assertRaises(Failure):
                probe.check_counters(self.before, {**cached, key: value}, require_dns=False, nonce=NONCE)

    def test_empty_connections_are_monotonic_and_never_traffic_proof(self):
        before = dict(self.before, empty4=2, empty6=1)
        after = dict(self.after, empty4=3, empty6=1)
        probe.check_counters(before, after, require_dns=True, nonce=NONCE)
        self.assertEqual(probe.changes(before, after)['empty4'], 1)
        for invalid in [self.after, dict(after, http4=5), dict(after, empty6=False),
                        dict(after, empty4=1), dict(after, empty6=-1)]:
            with self.assertRaises(Failure):
                probe.check_counters(before, invalid, require_dns=True, nonce=NONCE)

    def test_only_one_current_receipt_in_each_family_can_pass(self):
        old = 'b' * 32
        probe.check_counters(self.before, dict(self.after, http4=7, http4Ids=[NONCE, old]),
                             require_dns=True, nonce=NONCE)
        for bad in [dict(http4Ids=[old]), dict(http6Ids=[old]), dict(http4Ids=[]),
                    dict(http4=7, http4Ids=[NONCE, NONCE]), dict(http6Ids=[NONCE, old])]:
            with self.subTest(bad=bad), self.assertRaises(Failure):
                probe.check_counters(self.before, {**self.after, **bad}, require_dns=True, nonce=NONCE)

    def test_invalid_counter_and_rejection_are_separate_and_sanitized(self):
        with self.assertRaisesRegex(Failure, 'Invalid peer counter: rejected'):
            probe.changes(self.before, dict(self.after, rejected='private'))
        with self.assertRaisesRegex(Failure, 'Peer rejected traffic.*unknown') as error:
            probe.changes(self.before, dict(self.after, rejected=1, rejectedByReason={'private': 1}))
        self.assertNotIn('private', str(error.exception))

    def failed_transfer(self, end, *, reply=b'FAIL receive', after_links=None):
        output = StringIO()
        links = [dict(VPN='42', MOBILE='5', under='[5]'),
                 after_links or dict(VPN='42', WIFI='6', under='[6]')]
        data = f'PROBE {NONCE}\nHTTP4 '.encode() + reply + b'\n\nRC=1'
        with patch.object(probe, 'guard'), patch.object(probe.secrets, 'token_hex', return_value=NONCE), \
                patch.dict(probe.LAB, uplinks=Mock(side_effect=links), expect_tunnels=Mock()), \
                patch.object(probe, 'counters', side_effect=[self.before, end]), \
                patch.object(probe, 'shell', return_value=data) as shell, redirect_stdout(output), \
                self.assertRaisesRegex(Failure, 'Guest probe failed: HTTP4') as error:
            probe.transmit(None)
        shell.assert_called_once()
        self.assertIn('traffic ' + NONCE, shell.call_args.args[0])
        log = output.getvalue() + str(error.exception)
        for private in ('private', NONCE, '42', '[5]', '[6]', 'PASS'):
            self.assertNotIn(private, log)
        return log

    def test_failed_transfer_correlates_only_current_http4_amid_other_requests(self):
        old = 'b' * 32
        for ids, expected in [([], 'not-seen'), ([old], 'other-only'), ([NONCE, old], 'matched'),
                              ([old, NONCE], 'matched'), ([NONCE, NONCE], 'unknown')]:
            with self.subTest(ids=ids):
                log = self.failed_transfer(dict(self.after, http4=5 + len(ids), http4Ids=ids))
                self.assertIn('receipt=' + expected, log)
                self.assertIn('guest HTTP4 FAIL receive', log)
                self.assertIn('VPN=same uplink=changed-or-unbound before WIFI=False MOBILE=True VPN=True via=MOBILE', log)
                self.assertIn('after WIFI=True MOBILE=False VPN=True via=WIFI', log)

    def test_failed_transfer_preserves_error_and_redacts_missing_evidence(self):
        log = self.failed_transfer(OSError('private'), reply=b'FAIL private', after_links=Failure('private'))
        self.assertIn('receipt=unknown', log)
        self.assertIn('after unavailable', log)
        self.assertIn('guest HTTP4 unknown', log)
        log = self.failed_transfer(dict(self.after, rejected=1), after_links=dict(VPN='43', under='Null'))
        self.assertIn('receipt=matched rejected=yes VPN=changed-or-missing', log)
        self.assertIn('under=null', log)

    def test_new_mobile_network_is_distinct_even_if_transport_did_not_change(self):
        for number, binding in [('5', 'same'), ('7', 'changed-or-unbound')]:
            links = dict(VPN='42', MOBILE=number, under=f'[{number}]')
            log = self.failed_transfer(self.after, after_links=links)
            self.assertIn('VPN=same uplink=' + binding, log)
            self.assertEqual(log.count('via=MOBILE'), 2)

    def test_late_receipt_cannot_rewrite_failed_counter_snapshot(self):
        output = StringIO()
        stale = dict(self.after, http4Ids=['b' * 32])
        with patch.object(probe, 'guard'), patch.object(probe.secrets, 'token_hex', return_value=NONCE), \
                patch.dict(probe.LAB, uplinks=lambda: {}, expect_tunnels=Mock()), \
                patch.object(probe, 'counters', side_effect=[self.before, stale, self.after]) as read, \
                patch.object(probe, 'witness'), redirect_stdout(output), \
                self.assertRaisesRegex(Failure, 'No matching peer request for http4'):
            probe.transmit(None)
        self.assertEqual(read.call_count, 2)
        self.assertIn('receipt=other-only', output.getvalue())

    def test_unisolated_guest_exits_before_adb(self):
        with patch.dict(probe.PEER, isolation=lambda: probe.require(False, 'isolation')), \
                patch.dict(probe.LOCK, ready=self.fail), self.assertRaisesRegex(Failure, 'isolation'):
            probe.guard()

    def check(self, data, mode='', nonce=NONCE):
        if mode in ('', 'outage', 'early-http4'):
            data = f'PROBE {nonce}\n'.encode() + data
        with patch.object(probe.secrets, 'token_hex', return_value=NONCE), \
                patch.object(probe, 'shell', return_value=data), redirect_stdout(StringIO()):
            probe.witness(mode)

    def test_only_explicit_permission_errors_count_as_lockdown(self):
        for error in ('EACCES', 'EPERM'):
            self.check(f'LOCKDOWN-UDP PASS {error}\n\nRC=0'.encode(), 'lockdown-udp')
        for data in (b'LOCKDOWN-UDP PASS', b'LOCKDOWN-UDP FAIL', b'LOCKDOWN-UDP TIMEOUT'):
            with self.assertRaises(Failure):
                self.check(data + b'\n\nRC=0', 'lockdown-udp')

    def test_exit_status_and_all_guest_replies_required(self):
        good = ''.join(name + ' PASS\n' for name in probe.TRAFFIC).encode()
        self.check(good + b'\nRC=0')
        for bad in (good, good + b'\nRC=1', (good + b'\nRC=0').replace(b'UDP4 PASS\n', b''),
                    good.replace(b'DNS6-AAAA PASS', b'DNS6-AAAA FAIL') + b'\nRC=0'):
            with self.assertRaises(Failure):
                self.check(bad)

    def test_outage_requires_four_observations_and_a_clean_exit(self):
        self.check(SILENCE, 'outage')
        self.check(b'HTTP4 PASS\n\nRC=0', 'early-http4')
        self.check(b'HTTP4 NO-REPLY timeout stage=send\n\nRC=0', 'early-http4')
        with self.assertRaisesRegex(Failure, 'stale guest'):
            self.check(b'HTTP4 PASS\n\nRC=0', 'early-http4', nonce='b' * 32)
        for bad in (b'HTTP4 PASS\nHTTP4 PASS', b'HTTP4 NO-REPLY timeout stage=private',
                    b'HTTP4 NO-REPLY timeout', b'HTTP4 FAIL http-reply'):
            with self.assertRaises(Failure):
                self.check(bad + b'\n\nRC=0', 'early-http4')
        for bad in (SILENCE.replace(b'HTTP4 NO-REPLY closed stage=receive', b'HTTP4 PASS'),
                    SILENCE.replace(b'NO-REPLY unreachable stage=connect', b'FAIL http-reply'),
                    SILENCE.replace(b'NO-REPLY timeout', b'TIMEOUT'),
                    SILENCE.replace(b'NO-REPLY denied', b'FAIL socket'),
                    SILENCE.replace(b'UDP4', b'UDP6'), SILENCE.replace(b'RC=0', b'RC=3'),
                    SILENCE.split(b'UDP6')[0] + b'\nRC=0'):
            with self.assertRaises(Failure):
                self.check(bad, 'outage')


class AndroidNetworkIdentity(unittest.TestCase):
    def observe(self, rows):
        uplinks = probe.LAB['uplinks']
        data = '\n'.join('NetworkAgentInfo{network{%s} handle{0} ni{%s[] %s extra: private} '
                         'nc{[ Transports: VPN UnderlyingNetworks: %s]}}' % row for row in rows)
        output = StringIO()
        with patch.dict(uplinks.__globals__, shell=lambda _: data.encode()), redirect_stdout(output):
            result = uplinks()
        self.assertNotIn('private', output.getvalue())
        return result

    def test_empty_underlying_list_preserves_vpn_identity_but_has_no_uplink(self):
        links = self.observe([('42', 'VPN', 'CONNECTED', '[]')])
        self.assertEqual(links, {'VPN': '42', 'under': '[]'})
        self.assertIn('via=empty', probe.LAB['uplink_state'](links))
        with patch.dict(probe.LAB, uplinks=lambda: dict(links, MOBILE='3', WIFI='2')):
            self.assertFalse(probe.LOCK['ready_networks']())

    def test_only_a_live_and_unambiguous_network_is_accepted(self):
        self.assertEqual(self.observe([('42', 'VPN', 'DISCONNECTED', '[]')]), {})
        self.assertEqual(self.observe([('42', 'VPN', 'CONNECTED', '[1, 2]')]), {})
        self.assertEqual(self.observe([('42', 'VPN', 'CONNECTED', '[2]')])['under'], '[2]')
        with self.assertRaisesRegex(Failure, 'Ambiguous'):
            self.observe([('42', 'VPN', 'CONNECTED', '[]'), ('43', 'VPN', 'CONNECTED', '[2]')])


class Outage(unittest.TestCase):
    ready = dict(VPN='42', MOBILE='5', WIFI='6', under='[6]')
    offline = dict(VPN='42', under='Null')
    mobile = dict(VPN='42', MOBILE='8', under='[8]')
    restored = dict(VPN='42', MOBILE='8', WIFI='9', under='[9]')

    def exercise(self, *, offline=None, tunnels=None, leak=None, early=b'NO-REPLY timeout stage=receive',
                 late_loss=False, restore_error=False, guard_error=False, transition=True,
                 first=None, second=None, receipt=None, rejection=None, strict=False,
                 before_recheck=None, after_recheck=None):
        self.log = StringIO()
        self.events = []
        samples = [self.ready, self.ready, self.ready, self.offline, offline or self.offline]
        if transition:
            samples.extend([first or dict(self.mobile, under='[]'), second or dict(self.restored, under='[8]')])
        else:
            samples.extend([self.restored, second or self.restored])
        if samples[-1] != self.restored:
            samples.append(self.restored)
        samples.extend([before_recheck or self.restored, after_recheck or self.restored])
        counts = dict(http4=0, http6=0, udp4=0, udp6=0, dnsA=0, dnsAAAA=0,
                      empty4=0, empty6=0, peerPid=33, rejected=0)
        nonces = {}

        def received(key, nonce):
            counts[key] += 1
            counts[key + 'Ids'] = [*counts.get(key + 'Ids', []), nonce]

        def guarded():
            probe.require(not guard_error, 'isolation')
            self.events.append('guard')

        def fake_shell(command, **kwargs):
            if command.startswith('svc '):
                self.assertIn('guard', self.events)
                self.events.append(command)
                if restore_error and command == 'svc wifi enable':
                    raise Failure('Wi-Fi restore failed')
                return b''
            self.assertTrue(command.startswith(probe.PROBE + ' '))
            mode, *args = command.split(';')[0].split()[1:]
            self.events.append(mode)
            if mode == 'system-dns':
                self.assertEqual(args, [])
                return b'SYSTEM-DNS PASS\n\nRC=0'
            nonce, = args
            self.assertRegex(nonce, r'^[0-9a-f]{32}$')
            self.assertNotIn(nonce, nonces.values())
            nonces[mode] = nonce
            header = f'PROBE {nonce}\n'.encode()
            if mode == 'outage':
                if leak:
                    counts[leak] += 1
                return header + SILENCE
            if mode == 'early-http4':
                if receipt == 'old':
                    received('http4', nonces['outage'])
                elif early == b'PASS' or receipt == 'current':
                    received('http4', nonce)
                if rejection:
                    counts.update(rejected=1, rejectedByReason={rejection: 1})
                return header + b'HTTP4 ' + early + b'\n\nRC=0'
            self.assertEqual(mode, 'traffic')
            if 'early-http4' in nonces and receipt == 'late':
                received('http4', nonces['early-http4'])
            if not (late_loss and 'early-http4' in nonces):
                received('http4', nonce)
            received('http6', nonce)
            counts['udp4'] += 1
            counts['udp6'] += 1
            return header + ''.join(name + ' PASS\n' for name in probe.TRAFFIC).encode() + b'\nRC=0'

        def current_tunnels():
            return tunnels if tunnels is not None and 'outage' in self.events else [b'tun0']

        def wait(predicate, seconds, message):
            probe.require(any(predicate() for _ in range(3)), message)
            if receipt == 'by-wifi' and 'early-http4' in nonces:
                received('http4', nonces['early-http4'])

        with patch('subprocess.Popen', side_effect=AssertionError('Offline tests only')), \
                patch.object(probe, 'guard', side_effect=guarded), \
                patch.object(probe, 'shell', side_effect=fake_shell), \
                patch.object(probe, 'counters', side_effect=lambda _: counts.copy()), \
                patch.dict(probe.LOCK, wait_until=wait), \
                patch.dict(probe.LAB, uplinks=Mock(side_effect=samples), tunnels=current_tunnels,
                           expect_tunnels=lambda n: self.assertEqual(n, 1)), redirect_stdout(self.log):
            probe.outage(None, require_first_http4=strict)

    def test_strict_transition_requires_reply_independently_of_peer_receipt(self):
        for receipt, timing in [(None, 'not-seen'), ('current', 'initial'),
                                ('by-wifi', 'by-wifi'), ('late', 'during-recheck')]:
            with self.subTest(receipt=receipt), self.assertRaisesRegex(Failure, 'no reply during transition'):
                self.exercise(receipt=receipt, strict=True)
            self.assertEqual(self.events.count('early-http4'), 1)
            self.assertEqual(self.events.count('traffic'), 2)
            log = self.log.getvalue()
            self.assertIn('VPN on Wi-Fi with both uplinks +', log)
            self.assertIn(f'first HTTP4 receipt={timing} fresh HTTP4=PASS dual-stack=PASS', log)
            self.assertNotIn('PASS WireGuard outage', log)
        self.exercise(early=b'PASS', strict=True)
        self.assertIn('data restored on Wi-Fi, first HTTP4: PASS', self.log.getvalue())
        with self.assertRaisesRegex(Failure, 'no reply during transition'):
            self.exercise(first=self.mobile, second=self.restored, strict=True)
        self.assertIn('first result=NO-REPLY', self.log.getvalue())
        with self.assertRaisesRegex(Failure, 'No peer traffic for http4'):
            self.exercise(strict=True, late_loss=True)
        self.assertNotIn('fresh HTTP4=PASS', self.log.getvalue())

    def test_fresh_traffic_must_use_the_observed_recovery_network(self):
        replacement = dict(self.restored, WIFI='10', under='[10]')
        for when in ('before_recheck', 'after_recheck'):
            with self.subTest(when=when), self.assertRaisesRegex(Failure, 'Uplinks changed'):
                self.exercise(early=b'PASS', **{when: replacement})
            self.assertEqual(self.events.count('traffic'), 1 if when == 'before_recheck' else 2)
            self.assertNotIn('fresh HTTP4=PASS', self.log.getvalue())

    def test_strict_option_requires_outage_before_device_access(self):
        with patch.object(probe, 'guard', side_effect=AssertionError('unexpected device access')), \
                patch('sys.argv', ['wg', '--core', '.', '--ndk', '.', '--require-first-http4']), \
                patch('sys.stderr', new_callable=StringIO) as error, self.assertRaises(SystemExit):
            probe.main()
        self.assertIn('--require-first-http4 requires --outage', error.getvalue())

    def test_initial_loss_reported_before_fresh_traffic_on_wifi(self):
        self.exercise()
        self.assertIn('OBSERVED first HTTP4 NO-REPLY timeout stage=receive', self.log.getvalue())
        self.assertIn('data restored on Wi-Fi, first HTTP4: NO-REPLY', self.log.getvalue())
        self.assertEqual([e for e in self.events if e != 'guard'],
                         ['traffic', 'system-dns', 'svc data disable', 'svc wifi disable',
                          'outage', 'svc wifi enable', 'svc data enable', 'early-http4',
                          'traffic', 'system-dns'])

    def test_first_failure_on_an_announced_uplink_survives_later_success(self):
        with self.assertRaisesRegex(Failure, 'First HTTP4 failed'):
            self.exercise(first=self.mobile)
        self.assertIn('OBSERVED peer HTTP4 requests 0 matched: False', self.log.getvalue())
        self.assertIn('same VPN uplink at both samples: True', self.log.getvalue())
        self.assertEqual(self.events.count('traffic'), 2)
        self.assertEqual(self.events.count('early-http4'), 1)
        self.assertNotIn('PASS WireGuard outage', self.log.getvalue())

    def test_bound_transition_pass_and_changed_binding_are_distinguished(self):
        self.exercise(first=self.mobile, early=b'PASS')
        self.assertIn('OBSERVED peer HTTP4 requests 1 matched: True', self.log.getvalue())
        self.assertIn('same VPN uplink at both samples: True', self.log.getvalue())
        self.exercise(first=self.mobile, second=self.restored)
        self.assertIn('first HTTP4 NO-REPLY timeout', self.log.getvalue())
        self.assertIn('same VPN uplink at both samples: False', self.log.getvalue())
        self.assertEqual(self.events.count('early-http4'), 1)

    def test_transition_rejects_replaced_vpn_even_after_early_reply(self):
        with self.assertRaisesRegex(Failure, 'number or TUN'):
            self.exercise(first=self.mobile, second=dict(self.restored, VPN='77'), early=b'PASS')
        self.assertIn('OBSERVED first HTTP4 PASS', self.log.getvalue())
        self.assertNotIn('PASS WireGuard outage', self.log.getvalue())

    def test_empty_uplink_requires_original_vpn_and_fresh_packets(self):
        self.exercise(offline=dict(VPN='42', under='[]'))
        self.assertEqual(self.events.count('traffic'), 2)
        for offline in (dict(under='[]'), dict(VPN='43', under='[]')):
            with self.assertRaisesRegex(Failure, 'number or TUN'):
                self.exercise(offline=offline)

    def test_early_reply_does_not_count_as_recovered_traffic(self):
        with self.assertRaisesRegex(Failure, 'No peer traffic for http4'):
            self.exercise(early=b'PASS', late_loss=True)
        self.assertNotIn('PASS WireGuard outage', self.log.getvalue())

    def test_fast_recovery_still_measures_and_requires_first_http(self):
        self.exercise(transition=False, early=b'PASS')
        self.assertIn('UNVERIFIED intermediate uplink', self.log.getvalue())
        self.assertIn('data restored on Wi-Fi, first HTTP4: PASS', self.log.getvalue())
        self.assertEqual(self.events.count('early-http4'), 1)
        self.assertEqual(self.events.count('traffic'), 2)
        for second in (self.restored, self.mobile):
            with self.assertRaisesRegex(Failure, 'First HTTP4 failed'):
                self.exercise(transition=False, second=second)
            self.assertIn('First HTTP4: FAILED', self.log.getvalue())
            self.assertEqual(self.events.count('early-http4'), 1)
            self.assertNotIn('PASS WireGuard outage', self.log.getvalue())

    def test_delayed_requests_cannot_substitute_for_current_reply(self):
        with self.assertRaisesRegex(Failure, 'No matching peer request for first HTTP4'):
            self.exercise(early=b'PASS', receipt='old')
        self.assertIn('peer HTTP4 requests 1 matched: False', self.log.getvalue())
        with self.assertRaisesRegex(Failure, 'No matching peer request for http4'):
            self.exercise(receipt='late', late_loss=True)
        self.exercise(receipt='late')
        self.assertIn('reached the peer after the initial sample', self.log.getvalue())
        self.assertIn('data restored on Wi-Fi, first HTTP4: NO-REPLY', self.log.getvalue())

    def test_peer_receipt_without_a_reply_still_fails_on_stable_uplink(self):
        with self.assertRaisesRegex(Failure, 'First HTTP4 failed'):
            self.exercise(first=self.mobile, receipt='current')
        self.assertIn('peer HTTP4 requests 1 matched: True', self.log.getvalue())
        self.assertIn('NO-REPLY timeout stage=receive', self.log.getvalue())

    def test_rejection_survives_simultaneous_valid_delivery(self):
        for reason in ('http4/no-peer-fd/payload', 'http6/no-socket/closed', 'udp4/socket-gone/payload'):
            with self.subTest(reason=reason), self.assertRaisesRegex(Failure, reason):
                self.exercise(first=self.mobile, early=b'PASS', rejection=reason)
            self.assertIn('peer HTTP4 requests 1 matched: True rejected before/after: 0 1', self.log.getvalue())
            self.assertNotIn('PASS WireGuard outage', self.log.getvalue())

    def test_bad_reply_cannot_mask_rejected_socket(self):
        with self.assertRaisesRegex(Failure, 'invalid or stale response'):
            self.exercise(early=b'FAIL http-reply')
        self.assertIn('receipt=not-seen', self.log.getvalue())
        self.assertIn('under=empty', self.log.getvalue())
        with self.assertRaisesRegex(Failure, 'invalid or stale response.*http4/no-peer-fd/payload'):
            self.exercise(early=b'FAIL http-reply', rejection='http4/no-peer-fd/payload')
        self.assertEqual(self.events.count('early-http4'), 1)
        self.assertEqual(self.events.count('traffic'), 1)

    def test_offline_delivery_and_changed_networks_fail_and_restore(self):
        for args in ([dict(leak=k) for k in ('http4', 'http6', 'udp4', 'udp6', 'empty4', 'empty6', 'peerPid', 'rejected')]
                     + [dict(offline=self.mobile), dict(offline=dict(VPN='43')),
                        dict(tunnels=[]), dict(tunnels=[b'tun1']), dict(tunnels=[b'tun0', b'tun1'])]):
            with self.subTest(args=args), self.assertRaises(Failure):
                self.exercise(**args)
            self.assertEqual(self.events[-2:], ['svc wifi enable', 'svc data enable'])
            self.assertNotIn('PASS WireGuard outage', self.log.getvalue())

    def test_guard_and_independent_restore(self):
        with self.assertRaisesRegex(Failure, 'isolation'):
            self.exercise(guard_error=True)
        self.assertEqual(self.events, [])
        with self.assertRaisesRegex(Failure, 'Wi-Fi restore failed'):
            self.exercise(restore_error=True)
        self.assertEqual(self.events[-2:], ['svc wifi enable', 'svc data enable'])


if __name__ == '__main__':
    unittest.main()
