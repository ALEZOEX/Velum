"""Offline checks for the QEMU wrapper. Never execute the guest or nft."""
from contextlib import redirect_stderr, redirect_stdout
import errno
from functools import partial
import hashlib
import io
import json
from pathlib import Path
import runpy
import struct
from subprocess import CompletedProcess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


scripts = Path(__file__).resolve().parents[1]
wrapper = runpy.run_path(str(scripts / 'test-linux-systemd-vm.py'))
recovery = runpy.run_path(str(scripts / 'testdata/linux-systemd-recovery.py'))
guard_guest = runpy.run_path(str(scripts / 'testdata/linux-guard-recovery.py'))
resolved = runpy.run_path(str(scripts / 'testdata/linux-resolved-recovery.py'))


class RecoveryVMTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.log = self.root / 'serial'
        self.packages = self.root / 'nft-debs'
        self.read = wrapper['read_result']
        self.stage = partial(wrapper['stage_debs'], pins=wrapper['NFT_DEBS'])

    def test_pinned_upgrade_checks_both_generations_of_owner_support(self):
        check = recovery['check_previous_owner']
        removed, active = Mock(), Mock()
        owner = b'velum-owner.socket velum-owner.service VELUM_OWNER_UID='
        user = SimpleNamespace(pw_uid=1000, pw_gid=1001)
        env = 'Environment=VELUM_OWNER_UID=1000\n'
        with patch.dict(check.__globals__, check_owner_removed=removed, check_owner_socket=active):
            check(b'previous installer', {}, user, '')
            removed.assert_called_once_with()
            active.assert_not_called()
            check(owner, {'gui_gid': 1001}, user, env)
            active.assert_called_once_with()
            for source, gid, unit in [
                (b'old', 1001, env), (b'velum-owner.socket', 1001, env),
                (owner, 1000, env), (owner, 1001, env.replace('1000', '10002')),
            ]:
                with self.subTest(source=source, gid=gid, unit=unit), self.assertRaises(AssertionError):
                    check(source, {'gui_gid': gid}, user, unit)
            removed.assert_called_once_with()
            active.assert_called_once_with()

    def test_udp_series_requires_gui_package(self):
        with (patch('sys.argv', ['wrapper', '--core', 'core', '--daemon', 'daemon', '--image', 'disk', '--log', str(self.log),
                                 '--udp-series']), patch('os.geteuid', return_value=1000),
              patch('subprocess.run') as execute, redirect_stderr(io.StringIO()) as errors,
              self.assertRaises(SystemExit)):
            wrapper['main']()
        self.assertIn('--udp-series requires --gui-package', errors.getvalue())
        execute.assert_not_called()

    def test_udp_series_requires_both_routes_and_complete_measurements(self):
        units = {'velum.service': dict(mainPid=42, members={'42': 123, '43': 124}, usageUs=100, fd=30),
                 'velum-owner.service': dict(mainPid=44, members={'44': 125}, usageUs=50, fd=5)}
        sample = dict(pid=42, startTicks=123, cpuTicks=100, fd=20, units=units, socketInode=55, totalFd=35)
        end = {'velum.service': dict(units['velum.service'], usageUs=120100, fd=31),
               'velum-owner.service': dict(units['velum-owner.service'], usageUs=550)}
        row = dict(before=sample, after=dict(sample, cpuTicks=112, fd=21, units=end, totalFd=36),
                   totalCpuMs=120.5, totalFdDelta=1, cpuMs=120,
                   sent=80, lost=0, p50Us=20, p95Us=34, maxUs=400, durationMs=1600)
        series = {}
        for mode, direct in [('direct', 'probe'), ('only', 'control')]:
            for role in ('probe', 'control'):
                sources = ('198.18.0.1', 'fd00:18::1') if role == direct else ('198.19.0.2', 'fd00:19::2')
                for version, source in zip('46', sources):
                    series[f'{mode}-{role}-udp{version}'] = dict(row, source=source)
        proof = dict(success=True, mode='gui-package', xray=True, pkexec='mocked',
                     passed=wrapper['GUI_SCENARIOS'], processRouting=wrapper['PROCESS_ROUTING'])

        def read():
            result = proof.copy()
            rows = ''.join('VELUM_UDP_ROW:' + json.dumps(pair) + '\n'
                           for pair in result.pop('udpSeries', {}).items())
            self.log.write_text(rows + 'VELUM_SYSTEMD_RESULT:' + json.dumps(result) + '\nGUEST_EXIT:0\n')
            return self.read(self.log, 'gui-package', True, udp_series=True)

        with self.assertRaises(SystemExit):
            read()
        proof['udpSeries'] = series
        self.assertEqual(read(), proof)
        for change in (dict(lost=1), dict(source='fd00:18::1'), dict(p95Us=1), dict(after=dict(sample, pid=44)),
                       dict(cpuMs=-1), dict(before={}), dict(totalCpuMs=120), dict(totalFdDelta=0),
                       dict(before=dict(sample, socketInode=56)), dict(before=dict(sample, totalFd=34)),
                       dict(before=dict(sample, units={'velum.service': units['velum.service']})),
                       dict(before=dict(sample, units=dict(units, **{'velum-owner.service':
                            dict(units['velum-owner.service'], usageUs=551)})), totalCpuMs=119.999),
                       dict(before=dict(sample, units=dict(units, **{'velum.service':
                            dict(units['velum.service'], members={'42': 123, '43': 126})})))):
            proof['udpSeries'] = dict(series, **{'only-probe-udp6': dict(series['only-probe-udp6'], **change)})
            with self.subTest(change=change), self.assertRaises(SystemExit):
                read()

    def test_service_sample_counts_only_velum_units_including_children(self):
        sample = recovery['service_sample']
        binary = self.root / 'velumd'
        binary.touch()
        for unit, members in [('velum.service', '42 43'), ('velum-owner.service', '44'), ('other.service', '45')]:
            group = self.root / 'sys/fs/cgroup/system.slice' / unit
            group.mkdir(parents=True)
            (group / 'cgroup.procs').write_text(members)
            (group / 'cpu.stat').write_text('usage_usec 700\nuser_usec 600\n')
            for pid in members.split():
                proc = self.root / 'proc' / pid
                (proc / 'fd').mkdir(parents=True)
                (proc / 'fd/0').touch()
                (proc / 'exe').symlink_to(binary)
                (proc / 'stat').write_text(f'{pid} (test) S ' + '1 ' * 18 + pid)
        with patch.dict(sample.__globals__, Path=lambda path: self.root / path.lstrip('/'), BASE=self.root,
                        OWNER_SOCKET=binary, run=Mock(side_effect=['42', '44'])):
            result = sample()
        self.assertEqual(result['totalFd'], 3)
        self.assertEqual(result['units']['velum.service']['members'], {'42': 42, '43': 43})
        self.assertEqual(result['units']['velum-owner.service']['usageUs'], 700)

    def test_udp_client_reuses_one_socket_and_rejects_replayed_echo(self):
        sock = Mock()
        factory = Mock()
        factory.return_value.__enter__ = Mock(return_value=sock)
        factory.return_value.__exit__ = Mock(return_value=False)
        packet = bytes.fromhex('ab' * 12)
        replies = [packet + seq.to_bytes(4, 'big') for seq in range(3)]

        def run_client(data):
            sock.recv.side_effect = data
            with (patch('sys.argv', ['client', '1000', 'fd00:19::2', packet.hex(), '3']),
                  patch('os.geteuid', return_value=1000), patch('os.path.samefile', return_value=True),
                  patch('socket.socket', factory), patch('time.sleep'), redirect_stdout(io.StringIO()) as output):
                exec(recovery['UDP_CLIENT'], {})
            return json.loads(output.getvalue())

        self.assertEqual(len(run_client(replies)['samples']), 3)
        factory.assert_called_once()
        sock.connect.assert_called_once_with(('fd00:19::2', 8080))
        self.assertEqual(sock.sendall.call_args_list, [call(data) for data in replies])
        self.assertEqual(len(run_client([replies[0], TimeoutError(), replies[2]])['samples']), 2)
        with self.assertRaises(AssertionError):
            run_client([replies[0], replies[0]])

    def test_udp_cleanup_rejects_live_children_and_open_datagram_sockets(self):
        track, released = recovery['track_children'], recovery['released']
        velum = dict(mainPid=42, members={'42': 123, '43': 124})
        active = dict(units={'velum.service': velum})
        stopped = dict(units={'velum.service': dict(mainPid=42, members={'42': 123})})
        network, child = self.root / 'proc/net', self.root / 'proc/43'
        network.mkdir(parents=True)
        for name, inode in [('udp', '22'), ('udp6', '31')]:
            (network / name).write_text('header\n' + 'field ' * 9 + inode + ' 0 0\n')
        (child / 'fd').mkdir(parents=True)
        for inode in ('22', '31', '99'):
            (child / 'fd' / inode).symlink_to(f'socket:[{inode}]')
        (child / 'stat').write_text('43 (name) with spaces) S ' + '0 ' * 18 + '124 0')
        children, sockets = set(), set()
        with patch.dict(track.__globals__, Path=lambda path, *parts: self.root.joinpath(path.lstrip('/'), *parts)):
            track(active, children, sockets)
            self.assertEqual(children, {('43', 124)})
            self.assertEqual(sockets, {'22', '31'})
            self.assertFalse(released(stopped, children, set()))
            (child / 'stat').write_text('43 (new) S ' + '0 ' * 18 + '127 0')
            self.assertFalse(released(stopped, children, sockets))
            (network / 'udp6').write_text('header\n')
            self.assertFalse(released(stopped, children, sockets))
            (network / 'udp').write_text('header\n')
            self.assertFalse(released(active, children, sockets))
            self.assertTrue(released(stopped, children, sockets))

    def test_udp_series_matches_every_packet_at_peer(self):
        prefix = 'ab' * 12
        lines = [f'udp {prefix}{seq:08x} fd00:19::2' for seq in range(80)]
        sample = dict(pid=42, startTicks=88, cpuTicks=20, fd=12, units={}, totalFd=12, socketInode=55)
        client = CompletedProcess([], 0, stdout=json.dumps(dict(samples=list(range(80)), durationMs=1600)))
        measure = recovery['udp_series']

        def collect(observed):
            self.log.write_text('\n'.join(observed))
            with (patch.dict(measure.__globals__, service_sample=lambda: sample, check_owner_socket=Mock()),
                  patch('secrets.token_hex', return_value=prefix), patch('subprocess.run', return_value=client)):
                return measure(SimpleNamespace(pw_name='tester', pw_uid=1000), 'probe', 'fd00:19::2',
                               'fd00:19::2', self.log, [], 'only-probe-udp6')

        self.assertEqual(collect(lines)['p95Us'], 75)
        for invalid in (lines[:-1], lines[::-1], lines + lines[:1], [lines[0].replace('19::', '18::'), *lines[1:]]):
            with self.assertRaises(AssertionError):
                collect(invalid)

    def test_upgrade_requires_pinned_distinct_archives_before_build(self):
        image, old, new = (self.root / name for name in ('image', 'old', 'new'))
        for path in (image, old, new):
            path.write_bytes(path.name.encode())
        digest = hashlib.sha256(b'old').hexdigest()
        base = ['wrapper', '--image', str(image), '--gui-package', str(new), '--log', str(self.log)]
        source = ['--upgrade-from', str(old)]
        pin = ['--upgrade-from-sha256', digest]
        for extra in (source, pin, source + pin[:1] + ['bad'], source + pin[:1] + ['0' * 64],
                      source + pin + ['--log', str(old)], source + pin + ['--gui-package', str(old)]):
            with (self.subTest(extra=extra), patch('sys.argv', base + extra), patch('os.geteuid', return_value=1000),
                  patch('subprocess.run') as execute, redirect_stderr(io.StringIO()), self.assertRaises(SystemExit)):
                wrapper['main']()
            execute.assert_not_called()
            self.assertEqual(old.read_bytes(), b'old')

        def inspect_seed(args, **kwargs):
            if args[0] == 'genisoimage':
                seed = Path(args[-1]) / 'bundle'
                self.assertEqual((seed / 'legacy.tar.gz').read_bytes(), b'old')
                self.assertEqual((seed / 'velum-linux-x64.tar.gz').read_bytes(), b'new')
                raise StopIteration
            self.assertEqual(args[0], 'dart')

        with (patch('sys.argv', base + source + pin), patch('os.geteuid', return_value=1000),
              patch('subprocess.run', side_effect=inspect_seed), self.assertRaises(StopIteration)):
            wrapper['main']()

    def test_upgrade_requires_legacy_and_new_receipts_and_correct_archive(self):
        digest = 'a' * 64
        clean = wrapper['GUI_SCENARIOS']
        full = [clean[0], 'legacy-install', 'bundle-upgrade', 'installed-uninstall', *clean[1:]]
        proof = dict(success=True, mode='gui-package', xray=True, pkexec='mocked',
                     processRouting=wrapper['PROCESS_ROUTING'])
        for steps, sha in [(clean, digest), (full, 'b' * 64), (full, digest), (full[:-1], digest)]:
            proof.update(passed=steps, upgradeFromSha256=sha)
            self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps(proof) + '\nGUEST_EXIT:0\n')
            if steps == full and sha == digest:
                self.assertEqual(self.read(self.log, 'gui-package', True, upgrade_sha256=digest), proof)
            else:
                with self.assertRaises(SystemExit):
                    self.read(self.log, 'gui-package', True, upgrade_sha256=digest)
            with self.assertRaises(SystemExit):
                self.read(self.log, 'gui-package', True)

    def test_process_routing_requires_every_receipt_and_source(self):
        receipts = wrapper['PROCESS_ROUTING']
        self.assertEqual(len(set(receipts)), 40)
        self.assertIn('direct-probe-tcp-198.18.0.1', receipts)
        self.assertIn('only-control-udp-198.18.0.1', receipts)
        self.assertIn('only-probe-udp-198.19.0.2', receipts)
        self.assertIn('direct-probe-tcp-fd00:18::1', receipts)
        self.assertIn('only-control-udp-fd00:18::1', receipts)
        self.assertIn('only-probe-udp-fd00:19::2', receipts)
        proof = dict(success=True, mode='tun-recovery', xray=False)

        def marker(**extra):
            return 'VELUM_SYSTEMD_RESULT:' + json.dumps({**proof, **extra}) + '\n'

        ok = 'GUEST_EXIT:0\n'
        complete = marker(processRouting=receipts)
        self.log.write_text(complete + ok)
        self.assertEqual(self.read(self.log, 'tun-recovery', False), dict(proof, processRouting=receipts))
        wrong = ['direct-probe-tcp-198.19.0.2', *receipts[1:]]
        ipv4 = [item for item in receipts if ':' not in item]
        wrong6 = [item.replace('only-probe-udp-fd00:19::2', 'only-probe-udp-fd00:18::1') for item in receipts]
        for log in (marker(processRouting=ipv4) + ok, marker(processRouting=wrong6) + ok,
                    marker() + ok, marker(processRouting=wrong) + ok, ok + complete,
                    marker(processRouting=receipts[:-1]) + ok, marker(processRouting=receipts * 2) + ok):
            self.log.write_text(log)
            with self.assertRaises(SystemExit):
                self.read(self.log, 'tun-recovery', False)

    def test_process_policies_keep_the_control_distinct(self):
        probe = Path('/home/velumtest/velum-probe')
        request = partial(recovery['process_request'], 'ss://fixture', probe)
        for mode, value, action, fallback in [('direct', str(probe), 'direct', 'proxy'),
                                               ('name', probe.name, 'direct', 'proxy'),
                                               ('only', str(probe), 'proxy', 'direct')]:
            body = request(mode)
            self.assertIs(body['requireLinuxTunUdpLease'], True)
            self.assertEqual(body['requireLinuxTunUdpLeaseVersion'], 2)
            self.assertIs(body.get('requireProcessRouteGuard', False), mode == 'only')
            self.assertEqual(body['settings']['rules'], [
                dict(type='process', value=value, action=action),
                dict(type='protocol', value='tcp', action=fallback),
                dict(type='protocol', value='udp', action=fallback)])
        self.assertEqual(request('excluded')['exclusions'], ['198.19.0.2/32', 'fd00:19::2/128'])
        self.assertEqual(request('proxy')['settings']['rules'], [
            dict(type='protocol', value=p, action='proxy') for p in ('tcp', 'udp')])
        for script in ('OWNER_ECHO', 'OWNER_CLIENT'):
            compile(recovery[script], script, 'exec')

    def test_only_pinned_bytes_enter_seed(self):
        data = b'fixture'
        (self.root / 'nftables.deb').write_bytes(data)
        (self.root / 'unrelated.deb').write_bytes(b'unrelated')
        with patch.dict(wrapper['NFT_DEBS'], {'nftables': hashlib.sha256(data).hexdigest()}, clear=True):
            self.stage(self.root, self.packages)
        self.assertEqual(list(self.packages.iterdir()), [self.packages / 'nftables.deb'])
        self.assertEqual((self.packages / 'nftables.deb').read_bytes(), data)

    def test_rejects_missing_changed_or_linked_packages(self):
        known = self.root / 'source'
        known.write_bytes(b'fixture')
        package = self.root / 'nftables.deb'
        pin = {'nftables': hashlib.sha256(known.read_bytes()).hexdigest()}
        with patch.dict(wrapper['NFT_DEBS'], pin, clear=True):
            for case in ('missing', 'changed', 'linked'):
                with self.subTest(case=case):
                    if case == 'changed':
                        package.write_bytes(b'other')
                    if case == 'linked':
                        package.unlink()
                        package.symlink_to(known)
                    with self.assertRaises(ValueError):
                        self.stage(self.root, self.root / case)

    def test_requires_full_evidence_and_unambiguous_guest_exit(self):
        proof = dict(success=True, mode='guard-package', xray=True, passed=wrapper['GUARD_SCENARIOS'])
        def marker(**updates):
            return 'VELUM_SYSTEMD_RESULT:' + json.dumps({**proof, **updates}) + '\r\n'
        ok = 'GUEST_EXIT:0\r\n'
        self.log.write_text(marker() + ok)
        self.assertEqual(self.read(self.log, 'guard-package', True), proof)
        old = proof['passed'].copy()
        old.remove('systemd-guard-verify-read-only-across-sessions')
        no_reply = proof['passed'].copy()
        no_reply.remove('managed-wireguard-unapproved-reply-blocked')
        for bad in (marker(passed=old) + ok, marker(passed=no_reply) + ok,
                    marker(passed=proof['passed'][:-1]) + ok, marker(mode='gui-package') + ok,
                    marker(success=False) + ok, marker(xray=False) + ok, marker() * 2 + ok,
                    marker() + ok + 'GUEST_EXIT:1\n', marker(), ok):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                self.log.write_text(bad)
                self.read(self.log, 'guard-package', True)

    def test_wireguard_transport_counters_require_both_paths_and_preserve_endpoint_order(self):
        counts = guard_guest['transport_counts']
        def rule(chain, address, count):
            return {'rule': {'chain': chain, 'expr': [
                {'match': {'right': address}}, {'match': {'right': 51820}},
                {'counter': {'packets': count}}]}}

        old, approved = guard_guest['ENDPOINTS']
        rules = [rule('before_guard', old, 4), rule('before_guard', approved, 1),
                 rule('after_guard', old, 0), rule('after_guard', approved, 1)]
        self.assertEqual(counts(rules), ([4, 1], [0, 1]))
        for wrong in [[], rules[:-1], [*rules[:2], rules[3], rules[2]],
                      rules[:-1] + [rule('after_guard', approved, False)]]:
            with self.subTest(wrong=wrong), self.assertRaises(AssertionError):
                counts(wrong)

    def test_guard_verification_requires_exact_service_evidence(self):
        verify = guard_guest['verify_guard']
        vm = Mock(RUNTIME=self.root, TUN=self.root / 'velum0')
        with patch.dict(verify.__globals__, GUARD_RUNTIME=self.root):
            api = Mock(return_value={'state': 'absent', 'filter': 'unconfirmed'})
            verify(vm, api, 'absent')
            api.assert_called_once_with('guard/verify')
            (self.root / 'net-test.json').write_bytes(b'guard')
            for state in ('pinned', 'stale', 'selected'):
                connected = state == 'selected'
                if connected:
                    vm.TUN.touch()
                    (self.root / 'net-test').mkdir()
                    (self.root / 'net-test/journal.json').write_bytes(b'tun')
                api.return_value = {'state': state, 'filter': 'match'}
                verify(vm, api, state, connected=connected)
                for bad in ({'filter': 'unavailable'}, {'filter': 'mismatch'}, {'state': 'unconfirmed'},
                            {'address': 'extra'}):
                    with self.subTest(state=state, bad=bad), self.assertRaises(AssertionError):
                        verify(vm, Mock(return_value={**api.return_value, **bad}), state, connected=connected)

    def test_guard_verification_rejects_side_effects(self):
        verify = guard_guest['verify_guard']
        journal = self.root / 'net-test.json'
        journal.write_bytes(b'guard')
        with patch.dict(verify.__globals__, GUARD_RUNTIME=self.root):
            for change in ('run', 'snapshot', 'invocation', 'journal'):
                vm = Mock(RUNTIME=self.root, TUN=self.root / 'velum0')
                def api(path):
                    if change == 'journal':
                        journal.write_bytes(b'changed')
                    else:
                        getattr(vm, change).return_value = 'changed'
                    return {'state': 'stale', 'filter': 'match'}
                with self.subTest(change=change), self.assertRaisesRegex(AssertionError, 'changed guest state'):
                    verify(vm, api, 'stale')

    def test_resolved_requires_its_own_pins_and_all_scenarios(self):
        source = self.root / 'systemd-resolved.deb'
        source.write_bytes(b'changed')
        with self.assertRaises(ValueError):
            wrapper['stage_debs'](self.root, self.packages, wrapper['RESOLVED_DEBS'])
        proof = dict(success=True, mode='resolved-package', xray=True, passed=wrapper['RESOLVED_SCENARIOS'],
                     wgDrops=1, directDNS=0, restoredDNS=4, isolatedGuestTime=False,
                     boundSocketRefusals=8, boundTCPTraceDrops=0, boundRouteCheck='FAIL', boundRouteENETUNREACH=4)
        def verify(data):
            self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps(data) + '\nGUEST_EXIT:0\n')
            return self.read(self.log, 'resolved-package', True)
        for data in [proof, dict(proof, boundRouteCheck='PASS', boundRouteENETUNREACH=8),
                     dict(proof, boundSocketRefusals=6, boundTCPTraceDrops=2)]:
            self.assertEqual(verify(data), data)
        for key in proof:
            with self.subTest(missing=key), self.assertRaises(SystemExit):
                verify({k: v for k, v in proof.items() if k != key})
        for update in [dict(passed=proof['passed'][:-1]), dict(passed=wrapper['GUARD_SCENARIOS']),
                       dict(wgDrops=0), dict(wgDrops=True), dict(directDNS=1), dict(restoredDNS=3),
                       dict(isolatedGuestTime=True), dict(boundSocketRefusals=7), dict(boundSocketRefusals=9),
                       dict(boundTCPTraceDrops=1), dict(boundSocketRefusals=3, boundTCPTraceDrops=5),
                       dict(boundRouteCheck='PASS'), dict(boundRouteENETUNREACH=8),
                       dict(boundRouteENETUNREACH=-1), dict(boundRouteENETUNREACH=True)]:
            with self.subTest(update=update), self.assertRaises(SystemExit):
                verify({**proof, **update})

    def run_diagnostic(self, flag, proof, *, dhcp=False, failover=False):
        image = self.root / 'disk.qcow2'
        bundle = self.root / 'bundle.tar.gz'
        for path in (image, bundle, self.root / 'nftables.deb', self.root / 'systemd-resolved.deb'):
            path.write_bytes(b'local-fixture')
        digest = hashlib.sha256(bundle.read_bytes()).hexdigest()
        args = ['wrapper', '--image', str(image), '--guard-package', str(bundle), '--log', str(self.log),
                '--nft-debs', str(self.root), '--resolved-debs', str(self.root), flag,
                str(self.root) if flag == '--network-manager-debs' else '--isolate-guest-time']
        managed = flag == '--network-manager-debs'
        if dhcp:
            args.append('--network-manager-dhcp')
        if failover:
            args.append('--network-manager-failover')
        (self.root / 'network-manager.deb').write_bytes(b'local-fixture')

        def fake_process(command, **options):
            if command[0] == 'genisoimage':
                seed = Path(command[-1])
                for name in ('probe-unguarded-split', 'probe-unguarded-matrix', 'dns-containment-matrix',
                             'split-recovery'):
                    self.assertEqual((seed / name).is_file(), flag == '--' + name)
                self.assertEqual((seed / 'isolate-guest-time').is_file(), not managed)
                self.assertEqual((seed / 'nm-debs/network-manager.deb').is_file(), managed)
                self.assertEqual((seed / 'nm-dhcp').is_file(), dhcp)
                self.assertEqual((seed / 'nm-failover').is_file(), failover)
                for name in ('resolved-qa.py', 'guard-qa.py', 'nft-debs/nftables.deb', 'resolved-debs/systemd-resolved.deb'):
                    self.assertTrue((seed / name).is_file(), name)
            elif command[0] == 'qemu-system-x86_64':
                self.assertEqual(command[command.index('-nic') + 1], 'none')
                options['stdout'].write('VELUM_SYSTEMD_RESULT:' + json.dumps(proof) + '\nGUEST_EXIT:0\n')
            else:
                self.assertEqual(command[0], 'qemu-img')

        with (patch('os.geteuid', return_value=1000), patch('sys.argv', args),
              patch.dict(wrapper['NFT_DEBS'], {'nftables': digest}, clear=True),
              patch.dict(wrapper['NM_DEBS'], {'network-manager': digest}, clear=True),
              patch.dict(wrapper['RESOLVED_DEBS'], {'systemd-resolved': digest}, clear=True),
              patch('subprocess.run', side_effect=fake_process) as fake, redirect_stdout(io.StringIO())):
            wrapper['main']()
            self.assertEqual(fake.call_count, 3)
        with self.assertRaises(SystemExit):
            self.read(self.log, 'resolved-package', True, True)
        if not managed:
            with self.assertRaises(SystemExit):
                self.read(self.log, proof['mode'], True)

    def test_network_manager_requires_both_controls_and_no_egress(self):
        proof = dict(success=True, mode='network-manager', xray=True, passed=wrapper['NM_SCENARIOS'],
                     directDNS=0, restoredDNS=2, blockedDNS=2, primaryTunnelDNS=2,
                     replacementTunnelDNS=2, primaryBlockedDNS=2, primaryRestoredDNS=2)
        self.run_diagnostic('--network-manager-debs', proof)
        for change in (dict(passed=proof['passed'][:-1]), dict(mode='resolved-package'),
                       dict(directDNS=1), dict(directDNS=False), dict(blockedDNS=1),
                       dict(restoredDNS=1), dict(blockedDNS=None), dict(primaryTunnelDNS=1),
                       dict(replacementTunnelDNS=True), dict(primaryBlockedDNS=1), dict(primaryRestoredDNS=1)):
            with self.subTest(change=change), self.assertRaises(SystemExit):
                self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps({**proof, **change}) + '\nGUEST_EXIT:0\n')
                self.read(self.log, 'network-manager', True)

    def test_dhcp_requires_two_distinct_leases_and_locked_dns_controls(self):
        proof = dict(success=True, mode='network-manager-dhcp', xray=True, passed=wrapper['DHCP_SCENARIOS'],
                     directDNS=0, dhcpLeases=wrapper['DHCP_LEASES'], **dict.fromkeys(wrapper['NM_COUNTERS'], 2))
        self.run_diagnostic('--network-manager-debs', proof, dhcp=True)
        first, second = proof['dhcpLeases']
        for change in (dict(mode='network-manager'), dict(passed=wrapper['NM_SCENARIOS']),
                       dict(directDNS=1), dict(restoredDNS=1), dict(primaryBlockedDNS=0),
                       dict(dhcpLeases=None), dict(dhcpLeases=[first, first]),
                       dict(dhcpLeases=[first, dict(second, dns=first['dns'])])):
            with self.subTest(change=change), self.assertRaises(SystemExit):
                self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps({**proof, **change}) + '\nGUEST_EXIT:0\n')
                self.read(self.log, proof['mode'], True)
        args = ['wrapper', '--image', 'image', '--core', 'core', '--daemon', 'daemon', '--log', 'log',
                '--network-manager-dhcp']
        with (patch('sys.argv', args), patch('os.geteuid', return_value=1000),
              redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error):
            wrapper['main']()
        self.assertEqual(error.exception.code, 2)

    def test_failover_requires_dhcp_and_separate_complete_evidence(self):
        leases = wrapper['DHCP_LEASES']
        mode = 'network-manager-failover'
        proof = dict(success=True, mode=mode, xray=True, passed=wrapper['FAILOVER_SCENARIOS'],
                     dhcpLeases=[*leases, leases[0]], directDNS=0, directData=0, backupWG=0,
                     **wrapper['FAILOVER_MINIMUM'])
        self.run_diagnostic('--network-manager-debs', proof, dhcp=True, failover=True)
        invalid = [dict(mode='network-manager-dhcp'), dict(passed=proof['passed'][:-1]),
                   dict(dhcpLeases=leases), dict(dhcpLeases=[*leases, leases[1]])]
        for key, minimum in wrapper['FAILOVER_MINIMUM'].items():
            invalid.extend(({key: minimum - 1}, {key: True}))
        for key in ('directDNS', 'directData', 'backupWG'):
            invalid.extend(({key: 1}, {key: False}, {key: None}))
        for change in invalid:
            with self.subTest(change=change), self.assertRaises(SystemExit):
                self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps({**proof, **change}) + '\nGUEST_EXIT:0\n')
                self.read(self.log, mode, True)
        args = ['wrapper', '--image', 'image', '--guard-package', 'bundle', '--log', 'log',
                '--nft-debs', 'nft', '--resolved-debs', 'resolved', '--network-manager-debs', 'nm',
                '--network-manager-failover']
        with (patch('sys.argv', args), patch('os.geteuid', return_value=1000),
              redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error):
            wrapper['main']()
        self.assertEqual(error.exception.code, 2)

    def test_network_manager_requires_resolved_and_excludes_other_diagnostics(self):
        base = ['wrapper', '--image', 'image', '--guard-package', 'bundle', '--log', 'log',
                '--nft-debs', 'nft', '--network-manager-debs', 'nm']
        for flag in (None, '--isolate-guest-time', '--split-recovery', '--probe-unguarded-split',
                     '--probe-unguarded-matrix', '--dns-containment-matrix'):
            extra = ['--resolved-debs', 'resolved', flag] if flag else []
            with (self.subTest(flag=flag), patch('sys.argv', base + extra), patch('os.geteuid', return_value=1000),
                  redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error):
                wrapper['main']()
            self.assertEqual(error.exception.code, 2)

    def test_separate_unguarded_probe_only_stages_the_selected_inputs(self):
        proof = dict(success=True, mode='unguarded-split', xray=True, passed=wrapper['SPLIT_PROBE_SCENARIOS'],
                     isolatedGuestTime=True)
        self.run_diagnostic('--probe-unguarded-split', proof)

    def test_split_matrix_requires_isolation_all_cases_and_zero_egress(self):
        proof = dict(success=True, mode='unguarded-matrix', xray=True, directDNS=0,
                     passed=wrapper['SPLIT_MATRIX_SCENARIOS'], isolatedGuestTime=True)
        self.run_diagnostic('--probe-unguarded-matrix', proof)
        for update in (dict(passed=proof['passed'][:-1]), dict(mode='unguarded-split'), dict(directDNS=1),
                       dict(directDNS=False), dict(isolatedGuestTime=False)):
            with self.subTest(update=update), self.assertRaises(SystemExit):
                self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps({**proof, **update}) + '\nGUEST_EXIT:0\n')
                self.read(self.log, 'unguarded-matrix', True, True)
        for message in ('Physical DNS egress', 'No verified WireGuard answer'):
            error = dict(success=False, error=message + ' without guard: guest details')
            self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps(error) + '\nGUEST_EXIT:1\n')
            with self.assertRaisesRegex(SystemExit, message) as caught:
                self.read(self.log, 'unguarded-matrix', True, True)
            self.assertNotIn('guest details', str(caught.exception))

    def test_dns_containment_requires_separate_proof(self):
        mode = 'dns-containment-matrix'
        proof = dict(success=True, mode=mode, xray=True, directDNS=0, sessionBoundSockets=8,
                     passed=wrapper['SPLIT_MATRIX_SCENARIOS'], isolatedGuestTime=True)
        self.run_diagnostic('--' + mode, proof)
        missing = proof.copy()
        del missing['sessionBoundSockets']
        self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps(missing) + '\nGUEST_EXIT:0\n')
        with self.assertRaises(SystemExit):
            self.read(self.log, mode, True, True)
        for update in (dict(sessionBoundSockets=7), dict(sessionBoundSockets=8.0), dict(mode='unguarded-matrix'), dict(passed=proof['passed'][:-1]),
                       dict(directDNS=1), dict(directDNS=False), dict(isolatedGuestTime=False)):
            with self.subTest(update=update), self.assertRaises(SystemExit):
                self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps({**proof, **update}) + '\nGUEST_EXIT:0\n')
                self.read(self.log, mode, True, True)

    def test_split_recovery_requires_all_stages_and_original_resolver_evidence(self):
        proof = dict(success=True, mode='split-recovery', xray=True, passed=wrapper['SPLIT_RECOVERY_SCENARIOS'],
                     wgDrops=1, directDNS=0, restoredDNS=4, isolatedGuestTime=True,
                     boundSocketRefusals=8, boundTCPTraceDrops=0, boundRouteCheck='FAIL', boundRouteENETUNREACH=4)
        self.run_diagnostic('--split-recovery', proof)
        for update in (dict(passed=wrapper['RESOLVED_SCENARIOS']), dict(passed=wrapper['SPLIT_PROBE_SCENARIOS']),
                       dict(passed=proof['passed'][:-1]), dict(mode='resolved-package'),
                       dict(directDNS=1), dict(restoredDNS=3),
                       dict(wgDrops=0), dict(boundSocketRefusals=7), dict(boundRouteCheck='PASS')):
            with self.subTest(update=update), self.assertRaises(SystemExit):
                self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps({**proof, **update}) + '\nGUEST_EXIT:0\n')
                self.read(self.log, 'split-recovery', True, True)

    def test_split_recovery_requires_resolved_and_excludes_unguarded_probe(self):
        base = ['wrapper', '--image', 'image', '--guard-package', 'bundle', '--log', 'log',
                '--nft-debs', 'nft', '--split-recovery']
        for extra in ([], ['--resolved-debs', 'resolved', '--probe-unguarded-split']):
            with (self.subTest(extra=extra), patch('sys.argv', base + extra), patch('os.geteuid', return_value=1000),
                  redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error):
                wrapper['main']()
            self.assertEqual(error.exception.code, 2)

    def test_explicit_diagnostic_failure_does_not_copy_guest_details(self):
        error = dict(success=False, error='Physical DNS egress without guard for ~corp.velum.example.org (A, AAAA)')
        self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps(error) + '\nGUEST_EXIT:1\n')
        with self.assertRaisesRegex(SystemExit, 'Physical DNS egress without guard for the split domain'):
            self.read(self.log, 'unguarded-split', True)


class ResolvedWireTest(unittest.TestCase):
    LOCKED = dict(state='locked', interface='f2uplink', endpoint='198.18.0.2', protocol='udp', port=51820,
                  tunPresent=True, uplinkPresent=True)

    def test_failover_requires_same_tun_and_one_connection_for_all_phases(self):
        scenario = resolved['network_failover']
        first, second = wrapper['DHCP_LEASES']
        lab = Mock(UPLINK='f2uplink', REPLACEMENT='f2backup', ENDPOINTS=guard_guest['ENDPOINTS'],
                   RENEWED_BACKUP_DNS=second['dns'])
        vm = Mock()
        vm.run.return_value = '[]'
        vm.RUNTIME.glob.return_value = []

        def guard_reply(cmd, *args):
            if cmd == 'enable':
                return dict(state='locked')
            if cmd == 'allow-tun':
                return dict(tunPresent=True)
            if call('disable') in guard.call_args_list:
                return dict(state='disabled')
            return dict(self.LOCKED, tunPresent=call('disconnect', {}) not in api.call_args_list)

        guard = Mock(side_effect=guard_reply)
        api = Mock(side_effect=lambda cmd, *args: dict(state='running' if cmd == 'status' else 'disconnected'))
        counters = dict(wire=0, attempt=0, tunnel=0, directData=4, primaryWG=0, backupWG=0)

        def lookup(vm, split, expected, *, blocked=None):
            channel = blocked or ('tunnel' if expected == resolved['WG'] else 'wire')
            counters[channel] += 2
            if expected == resolved['WG']:
                counters['primaryWG'] += 2

        switch = Mock(side_effect=lambda vm, lab, backup: second if backup else first)
        with (patch.dict(scenario.__globals__, check_tun=Mock(), check_nm=Mock(), failover_monitors=Mock(),
                         counts=lambda vm: counters.copy(), lookup=lookup, foreign_routes=lambda vm: [],
                         outage_data=lambda vm: dict(outageIPv4=1, outageIPv6=1), switch_carrier=switch),
              patch('socket.if_nametoindex', return_value=7) as index, redirect_stdout(io.StringIO())):
            proof = scenario(vm, lab, 'profile', api, guard, Mock(), [], dict(dhcpLeases=[first]))
            self.assertTrue(wrapper['failover_evidence'](proof))
            self.assertEqual(switch.call_args_list, [call(vm, lab, backup=True), call(vm, lab, backup=False)])
            lab.connect.assert_called_once_with(api, 'profile', resolved['GLOBAL'])
            self.assertEqual([c.args[0] for c in api.call_args_list], ['status'] * 3 + ['disconnect'])
            self.assertEqual([c.args[0] for c in guard.call_args_list if c.args[0] != 'status'],
                             ['enable', 'allow-tun', 'disable'])
            self.assertEqual(lab.proof.call_count, 8)
            guard.reset_mock()
            api.reset_mock()
            index.side_effect = [7, 7, 7, 8]
            with self.assertRaises(AssertionError):
                scenario(vm, lab, 'profile', api, guard, Mock(), [], dict(dhcpLeases=[first]))

    def test_carrier_changes_wait_for_both_real_routes_without_nm_activation(self):
        switch = resolved['switch_carrier']
        lab = SimpleNamespace(**guard_guest)
        vm = Mock()
        active = json.dumps([dict(ifname=lab.UPLINK, flags=['LOWER_UP'])])
        down = json.dumps([dict(ifname=lab.UPLINK, flags=[])])
        route = json.dumps([dict(dev=lab.REPLACEMENT)])
        vm.run.side_effect = ['', '', '', active, down, route, '[]', down, route, route, '100 (connected)']
        def wait(check):
            self.assertFalse(check())
            self.assertFalse(check())
            self.assertTrue(check())
        vm.wait.side_effect = wait
        with patch.dict(switch.__globals__, check_nm=Mock(), check_dhcp=Mock(return_value='lease')):
            self.assertEqual(switch(vm, lab, backup=True), 'lease')
        self.assertEqual(vm.run.call_args_list[:2], [
            call('ip', '-n', lab.PEER, 'link', 'set', 'peer0', 'down'),
            call('ip', '-n', lab.PEER, 'link', 'set', 'peer1', 'up')])
        self.assertEqual([c.args for c in vm.run.call_args_list if c.args[0] == 'nmcli'],
                         [('nmcli', '-g', 'GENERAL.STATE', 'device', 'show', lab.REPLACEMENT)])

    def test_failover_rejects_leaks_or_counter_resets_across_transition(self):
        check = resolved['check_egress']
        baseline = dict(wire=4, directData=5, backupWG=1)
        with patch.dict(check.__globals__, counts=lambda vm: current):
            current = dict(baseline, primaryWG=8)
            self.assertEqual(check(None, baseline, 'backup'), dict(directDNS=0, directData=0, backupWG=0))
            for key, value in baseline.items():
                for change in (1, -1):
                    current = {**baseline, key: value + change}
                    with self.subTest(key=key, change=change), self.assertRaisesRegex(RuntimeError, 'backup'):
                        check(None, baseline, 'backup')

    def test_outage_requires_both_tun_attempts_and_no_reply(self):
        probe = resolved['outage_data']
        with (patch('socket.socket') as create, patch.dict(probe.__globals__, counts=lambda vm: next(samples))):
            sock = create.return_value.__enter__.return_value
            for v4, v6, reply in ((1, 1, False), (0, 1, False), (1, 0, False), (1, 1, True)):
                samples = iter([dict(outageIPv4=0), dict(outageIPv4=v4), dict(outageIPv6=0), dict(outageIPv6=v6)])
                sock.recv.side_effect = [TimeoutError(), b'leak' if reply else TimeoutError()]
                if v4 and v6 and not reply:
                    self.assertEqual(probe(None), dict(outageIPv4=1, outageIPv6=1))
                else:
                    with self.assertRaises((AssertionError, RuntimeError)):
                        probe(None)

    def test_peer_ack_requires_a_matching_offer_and_request(self):
        offers = set()
        reply = partial(guard_guest['dhcp_reply'], gateway='198.19.0.2', dns='198.19.0.3', offers=offers)
        header = bytearray(240)
        header[:3] = b'\x01\x01\x06'
        header[4:8] = b'test'
        header[28:34] = bytes(range(6))
        header[236:] = guard_guest['DHCP_COOKIE']
        header = bytes(header)
        discover = header + b'\x35\x01\x01\xff'
        request = header + b'\x35\x01\x03\x36\x04\xc6\x13\x00\x02\x32\x04\xc6\x13\x00\x01\xff'
        self.assertIsNone(reply(request))
        offer, kind, mac, address = reply(discover)
        self.assertEqual((kind, mac, address), (2, '00:01:02:03:04:05', '198.19.0.1'))
        self.assertEqual(offer[16:20], b'\xc6\x13\x00\x01')
        for index in (0, 4, 28, 236, 248, 254, 255):
            bad = bytearray(request)
            bad[index] ^= 1
            with self.subTest(index=index):
                self.assertIsNone(reply(bytes(bad)))
        ack, kind, *_ = reply(request)
        self.assertEqual(kind, 5)
        self.assertEqual(ack[4:8], b'test')
        self.assertEqual(ack[240:243], b'\x35\x01\x05')
        self.assertIn(b'\x03\x04\xc6\x13\x00\x02\x06\x04\xc6\x13\x00\x03', ack)

    def test_dhcp_requires_matching_peer_nm_kernel_and_resolved(self):
        link, gateway, dns = 'f2backup', '198.19.0.2', '198.19.0.3'
        device = dict(address='00:01:02:03:04:05', addr_info=[dict(family='inet', local='198.19.0.1', prefixlen=24)])
        options = f'DHCP4.OPTION[1]:dhcp_server_identifier = {gateway}\nDHCP4.OPTION[2]:domain_name_servers = {dns}'
        receipt = f"{device['address']} 198.19.0.1/24 {gateway} {dns}"
        good = [json.dumps([device]), json.dumps([dict(dev=link, gateway=gateway)]), options, f'Link 7 ({link}): {dns}']
        vm, lab = Mock(), Mock()
        with patch('socket.if_nametoindex', return_value=7):
            def verify(rows, peer):
                vm.run.side_effect = rows
                lab.DHCP_RECEIPTS.read_text.return_value = peer
                return resolved['check_dhcp'](vm, lab, link, gateway, dns)
            self.assertEqual(verify(good, receipt), wrapper['DHCP_LEASES'][1])
            with self.assertRaises(AssertionError):
                verify(good, '')
            for index in range(len(good)):
                rows = good.copy()
                rows[index] = rows[index].replace('198.19.', '198.18.')
                with self.subTest(index=index), self.assertRaises(AssertionError):
                    verify(rows, receipt)

    def test_network_manager_profile_down_alone_does_not_prove_carrier_loss(self):
        lab = SimpleNamespace(UPLINK='f2uplink', PEER='velum-lab')
        vm = Mock()
        active = json.dumps([dict(ifname=lab.UPLINK, flags=['UP', 'LOWER_UP'])])
        unplugged = json.dumps([dict(ifname=lab.UPLINK, flags=['UP', 'NO-CARRIER'])])
        vm.run.side_effect = ['', '', active, unplugged]
        def wait(check):
            self.assertFalse(check())
            self.assertTrue(check())
        vm.wait.side_effect = wait
        resolved['unplug_primary'](vm, lab)
        self.assertEqual(vm.run.call_args_list[:2], [
            call('nmcli', '--wait', '20', 'connection', 'down', lab.UPLINK),
            call('ip', '-n', lab.PEER, 'link', 'set', 'peer0', 'down')])
        vm.wait.assert_called_once()

    def test_network_manager_requires_replacement_dns_and_both_default_routes(self):
        link, dns = guard_guest['REPLACEMENT'], guard_guest['BACKUP_DNS']
        old = resolved['GLOBAL']
        vm = Mock()
        vm.wait.side_effect = lambda ready: self.assertTrue(ready())
        current = f'Link 8 ({link}): {dns}'
        route = json.dumps([dict(dev=link)])
        good = ['', link, current, current, route, route]
        with patch('socket.if_nametoindex', return_value=8):
            vm.run.side_effect = good
            resolved['activate_nm'](vm, link, dns, old)
            for index, wrong in ((1, 'other'), (2, current.replace(dns, old)), (3, current + ' ' + old),
                                 (4, '[{"dev":"other"}]'), (5, '[{"dev":"other"}]')):
                calls = good.copy()
                calls[index] = wrong
                vm.run.side_effect = calls
                with self.subTest(index=index), self.assertRaises(AssertionError):
                    resolved['activate_nm'](vm, link, dns, old)

    def test_live_dns_change_requires_old_then_new_and_no_stale_server(self):
        renew = resolved['renew_nm']
        for link, old, new in ((guard_guest['UPLINK'], *guard_guest['ENDPOINTS']),
                               (guard_guest['REPLACEMENT'], guard_guest['BACKUP_DNS'],
                                guard_guest['RENEWED_BACKUP_DNS'])):
            vm = Mock()
            vm.wait.side_effect = lambda ready: self.assertTrue(ready())
            route = json.dumps([dict(dev=link)])
            previous = f'Link 7 ({link}): {old}'
            current = f'Link 7 ({link}): {new}'
            good = [previous, '', link, current, current, route, route]
            with patch('socket.if_nametoindex', return_value=7):
                vm.run.side_effect = good
                renew(vm, link, old, new)
                self.assertEqual(vm.run.call_args_list[1],
                                 call('nmcli', '--wait', '20', 'device', 'modify', link, 'ipv4.dns', new))
                for i, bad in ((0, current), (3, previous), (4, current + ' ' + old)):
                    calls = good.copy()
                    calls[i] = bad
                    vm.run.side_effect = calls
                    with self.subTest(link=link, index=i), self.assertRaises(AssertionError):
                        renew(vm, link, old, new)

    def test_foreign_routes_require_both_rules_and_exact_routes(self):
        vm = Mock()
        probe = resolved['foreign_routes']
        rule = json.dumps([dict(priority=9000, table=2022)])
        routes = [json.dumps([dict(dst=prefix, metric=42, protocol=250, type='blackhole')])
                  for prefix in ('198.51.100.0/24', 'fd00:51::/64')]
        vm.run.side_effect = ['', rule, routes[0], '', rule, routes[1]]
        baseline = probe(vm, install=True)
        good = [rule, routes[0], rule, routes[1]]
        vm.run.side_effect = good
        self.assertEqual(probe(vm), baseline)
        for i, bad in ((0, '[]'), (1, routes[0].replace('250', '251')),
                       (2, rule.replace('9000', '9001')), (3, routes[1].replace('42', '43'))):
            calls = good.copy()
            calls[i] = bad
            vm.run.side_effect = calls
            with self.subTest(index=i), self.assertRaises((ValueError, AssertionError)):
                probe(vm)
        vm.run.side_effect = good[:-1] + [routes[1].replace('blackhole', 'unreachable')]
        self.assertNotEqual(probe(vm), baseline)

    def test_split_domain_needs_locked_guard_and_current_tun_before_publish(self):
        trial = resolved['guarded_split']
        vm = Mock()
        with patch('socket.if_nametoindex', return_value=8):
            for change in (dict(state='disabled'), dict(interface='other'), dict(endpoint='198.18.0.3'),
                           dict(protocol='tcp'), dict(port=53), dict(tunPresent=False), dict(uplinkPresent=False)):
                guard = Mock(return_value={**self.LOCKED, **change})
                with self.subTest(change=change), self.assertRaises(AssertionError):
                    trial(vm, 'f2uplink', guard, 8, publish=True)
            for index in (None, 0, 7):
                with self.subTest(index=index), self.assertRaises(AssertionError):
                    trial(vm, 'f2uplink', Mock(return_value=self.LOCKED), index, publish=True)
        vm.run.assert_not_called()

    def test_split_recovery_requires_no_tun_and_a_live_guard_before_unlock(self):
        check = resolved['check_split_guard']
        disconnected = dict(self.LOCKED, tunPresent=False)
        check(Mock(return_value=disconnected), 'f2uplink', None)
        for state in (self.LOCKED, dict(disconnected, state='disabled'), dict(disconnected, uplinkPresent=False)):
            with self.subTest(state=state), self.assertRaises(AssertionError):
                check(Mock(return_value=state), 'f2uplink', None)

    def test_guest_returns_uplink_to_baseline_even_if_guard_accepts_a_nested_zone(self):
        trial = resolved['check_nested_zone']
        vm, guard = Mock(), Mock()
        zone = resolved['CORP']
        with patch.dict(trial.__globals__, check_links=Mock(), check_split_guard=Mock()):
            with self.assertRaisesRegex(AssertionError, 'partial DNS coverage'):
                trial(vm, 'lab0', guard, 8)
            self.assertEqual(vm.run.call_args_list, [
                call('resolvectl', 'domain', 'lab0', '~' + zone, '~lab.' + zone),
                call('resolvectl', 'domain', 'lab0', '~' + zone)])
            guard.side_effect = RuntimeError('more specific domain')
            trial(vm, 'lab0', guard, 8)

    def test_guarded_split_uses_packaged_cli_and_checks_both_links_before_strict_lookups(self):
        trial = resolved['guarded_split']
        vm, guard, lookup = Mock(), Mock(), Mock()
        index = {'velum0': 8, 'f2uplink': 4}
        domains = '~. ~corp.velum.example.org'
        values = {'f2uplink': {'dns': 'fd00:18::2', 'domain': '~corp.velum.example.org', 'default-route': 'no'},
                  'velum0': {'dns': ' '.join(resolved['TUN_DNS']), 'domain': '~.', 'default-route': 'yes'}}

        def packaged_guard(*args):
            if args == ('status',):
                return self.LOCKED
            if args == ('disable',):
                raise RuntimeError('disconnect velum0 before disabling the network lock')
            if args == ('route-domain', '--domain', 'wrong.example.org', '--confirm-vpn-dns'):
                raise RuntimeError('missing route-only domain on the selected uplink')
            self.assertEqual(args, ('route-domain', '--domain', resolved['CORP'], '--confirm-vpn-dns'))
            values['velum0']['domain'] = domains
            return dict(self.LOCKED, domainPresent=True)

        guard.side_effect = packaged_guard

        def run(*args):
            if args[0] == 'systemctl':
                return 'active'
            if len(args) == 3:
                _, command, link = args
                return f'Link {index[link]} ({link}): {values[link][command]}'

        vm.run.side_effect = run
        with (patch('socket.if_nametoindex', side_effect=index.__getitem__),
              patch.dict(trial.__globals__, lookup=lookup)):
            trial(vm, 'f2uplink', guard, 8, publish=True)
            trial(vm, 'f2uplink', guard, 8, publish=False)
            writes = [c for c in vm.run.call_args_list if c.args[:2] == ('resolvectl', 'domain') and len(c.args) > 3]
            self.assertEqual(writes, [])
            self.assertEqual(guard.call_args_list.count(call('route-domain', '--domain', resolved['CORP'],
                                                             '--confirm-vpn-dns')), 2)
            self.assertIn(call('disable'), guard.call_args_list)
            self.assertEqual(lookup.call_args_list, [call(vm, True, resolved['WG']), call(vm, False, resolved['WG'])] * 2)
            with self.assertRaises(AssertionError):
                resolved['check_links'](vm, 'f2uplink', True)
            lookup.reset_mock()
            for link, change in [('f2uplink', dict(domain='~.')), ('f2uplink', dict(dns='::1')),
                                 ('velum0', dict(domain='~.')), ('velum0', dict(domain=domains + ' ~other'))]:
                with (self.subTest(link=link, change=change), patch.dict(values[link], change),
                      self.assertRaises(AssertionError)):
                    trial(vm, 'f2uplink', guard, 8, publish=False)
            lookup.assert_not_called()

    def test_explicit_kernel_denial_requires_the_resolver_uid_and_bound_interface(self):
        route = resolved['resolver_route']
        host = resolved['SPLIT']
        kernel = 'RTNETLINK answers: Network is unreachable\n'
        with patch('subprocess.run', return_value=CompletedProcess([], 2, '', kernel)) as run:
            self.assertIsNone(route(host, 992, 'udp', 53, 'f2uplink'))
            self.assertEqual(run.call_args.args[0],
                             ['ip', '-j', '-6', 'route', 'get', host, 'uid', '992',
                              'ipproto', 'udp', 'dport', '53', 'oif', 'f2uplink'])
            for status, error in [(1, kernel), (2, 'Cannot find device'), (2, 'Permission denied'), (2, '')]:
                run.return_value = CompletedProcess([], status, '', error)
                with self.assertRaises(RuntimeError):
                    route(host, 992, 'udp', 53, 'f2uplink')
            for uid in (0, 992):
                reply = json.dumps([dict(dst=host, dev='velum0', uid=uid)])
                run.return_value = CompletedProcess([], 0, reply, '')
                if uid:
                    self.assertEqual(route(host, 992, 'tcp', 853), 'velum0')
                else:
                    with self.assertRaises(AssertionError):
                        route(host, 992, 'tcp', 853)

    def test_both_families_require_a_complete_route_matrix_and_physical_controls(self):
        routes = resolved['resolver_routes']
        link = 'f2uplink'
        expected = {(host, proto, port) for host in (resolved['GLOBAL'], resolved['SPLIT'])
                    for proto in ('tcp', 'udp') for port in (53, 853)}
        seen = set()

        def route(host, uid, proto, port, bound=None):
            self.assertEqual(uid, 992)
            if not bound:
                return 'velum0' if case != 'wrong-unbound' else link
            self.assertEqual(bound, link)
            if port == 8081:
                return None if case == 'dead-link' else link
            seen.add((host, proto, port))
            if case == 'legacy' or (case == 'partial' and host == resolved['GLOBAL']):
                return link
            return None

        with patch.dict(routes.__globals__, resolver_route=route), redirect_stdout(io.StringIO()):
            case = 'denied'
            self.assertTrue(routes(link, 992, connected=True))
            self.assertEqual(seen, expected)
            with self.assertRaises(AssertionError):
                routes(link, 992, connected=False)
            case = 'legacy'
            self.assertFalse(routes(link, 992, connected=True))
            self.assertFalse(routes(link, 992, connected=False))
            case = 'partial'
            with redirect_stdout(io.StringIO()) as trace:
                denials = routes(link, 992, connected=True)
            self.assertEqual(len(denials), 4)
            self.assertIn('ENETUNREACH FAIL 4/8', trace.getvalue())
            for case in ('dead-link', 'wrong-unbound'):
                with self.subTest(case=case), self.assertRaises(AssertionError):
                    routes(link, 992, connected=True)

    def test_only_the_protected_probe_can_credit_a_stable_kernel_denial(self):
        probe = resolved['protected_split']
        v6 = {entry for entry in resolved['PROBES'] if entry[0] == resolved['SPLIT']}
        blocked = {entry: 'ENETUNREACH' if entry in v6 else 'EPERM' for entry in resolved['PROBES']}
        for paths, evidence in [([v6, v6], 'rpdb'), ([set(), set()], 'attempt'), ([v6, set()], None)]:
            selected = []
            with patch.dict(probe.__globals__, resolver_routes=lambda *args, **kwargs: paths.pop(0),
                            lookup=lambda *args, **kwargs: selected.append(kwargs['blocked']),
                            probe_sockets=lambda *args: blocked, check_resolver_rules=lambda *args: None,
                            check_links=lambda *args: None):
                if evidence:
                    result = probe(None, 'f2uplink', 992)
                    self.assertEqual(result['boundRouteCheck'], 'FAIL')
                    self.assertEqual(result['boundSocketRefusals'], 8)
                    self.assertEqual(selected, [evidence])
                else:
                    with self.assertRaises(AssertionError):
                        probe(None, 'f2uplink', 992)

    def test_requires_two_ordered_rules_per_family_and_resolver_port(self):
        check = resolved['check_resolver_rules']
        good = '\n'.join(f'27841: from all fwmark 0x432/0x0 uidrange 992-992 dport {port} {action} proto 251'
                         for port in (53, 853) for action in ('lookup 27841', 'unreachable'))
        vm = SimpleNamespace(run=lambda *args: other if '-6' in args else good)
        with redirect_stdout(io.StringIO()):
            other = good.replace('unreachable', '7').replace('lookup', 'table')
            check(vm, 992)
            for other in ('', good + '\n' + good, '\n'.join(reversed(good.splitlines())),
                          good.replace('992-992', '991-991'), good.replace('27841:', '27840:'),
                          good.replace('lookup 27841', 'lookup 254'), good.replace('853', '54'),
                          good.replace('unreachable', 'prohibit'), good.replace('0x0', '0x1'),
                          good.replace('from all', 'not from all'), good.replace('dport', 'ipproto udp dport')):
                with self.subTest(other=other), self.assertRaises(AssertionError):
                    check(vm, 992)

    def test_bound_socket_refusal_must_happen_after_successful_setup(self):
        probe = resolved['bound_socket']
        with patch('socket.socket') as create:
            sock = create.return_value.__enter__.return_value
            sock.getsockopt.return_value = b'f2uplink\0'
            sock.setsockopt.side_effect = PermissionError(errno.EPERM, 'setup')
            with self.assertRaises(PermissionError):
                probe('f2uplink', 0)
            sock.setsockopt.side_effect = None
            sock.sendto.side_effect = PermissionError(errno.EPERM, 'guard')
            self.assertEqual(probe('f2uplink', 0), errno.EPERM)
            sock.connect.side_effect = OSError(errno.ENETUNREACH, 'policy')
            self.assertEqual(probe('f2uplink', 2), errno.ENETUNREACH)
            sock.connect.side_effect = TimeoutError()
            self.assertEqual(probe('f2uplink', 2), errno.ETIMEDOUT)

    def test_socket_probe_runs_without_privileges_or_supplementary_groups(self):
        with (patch('pwd.getpwnam', return_value=SimpleNamespace(pw_uid=992, pw_gid=993)),
              patch('subprocess.run', return_value=CompletedProcess([], 0, '1\n', '')) as run):
            self.assertEqual(resolved['probe_result']('f2uplink', 992, 0), errno.EPERM)
            options = run.call_args.kwargs
            self.assertEqual((options['user'], options['group'], options['extra_groups']), (992, 993, ()))

    @staticmethod
    def trace_packet(items, kind=0x0a11):
        payload = b''.join(struct.pack('=HH', len(value) + 4, key) + value + bytes(-len(value) % 4)
                           for key, value in items)
        return struct.pack('=IH', len(payload) + 20, kind) + bytes(14) + payload

    def test_tcp_trace_requires_this_guard_network_packet_and_drop(self):
        matcher = resolved['matches_probe_drop']
        ip = bytes.fromhex('450000280000400040060000c6120001c6120002')
        syn = struct.pack('!HH', 30102, 53) + bytes(8) + b'\x50\x02' + bytes(6)
        fields = {1: b'velum_guard\0', 2: b'output\0', 4: struct.pack('!I', 1), 6: b'abcd', 8: ip, 9: syn,
                  12: struct.pack('!I', 14), 16: bytes(4)}

        packet = self.trace_packet

        def check(data, pending=None):
            return matcher(data, 14, '198.18.0.2', 'tcp', 30102, 53, set() if pending is None else pending)

        data = packet(fields.items())
        self.assertTrue(check(data))
        rule = {k: v for k, v in fields.items() if k != 16}
        rule[4] = struct.pack('!I', 3)
        policy = {k: v for k, v in fields.items() if k not in (8, 9, 12)}
        pending = set()
        self.assertFalse(check(packet(policy.items()), pending))
        self.assertFalse(check(packet(rule.items()), pending))
        self.assertFalse(check(packet({**policy, 6: b'xyz1'}.items()), pending))
        self.assertFalse(check(packet({**policy, 1: b'other\0'}.items()), pending))
        self.assertTrue(check(packet(policy.items()), pending))
        self.assertFalse(check(packet(policy.items()), pending))
        self.assertFalse(check(packet(rule.items()), pending))
        self.assertFalse(check(packet({**policy, 16: struct.pack('!I', 1)}.items()), pending))
        self.assertFalse(check(packet(policy.items()), pending))
        self.assertFalse(check(packet(rule.items()), pending))
        self.assertFalse(check(packet({**rule, 9: bytes(20)}.items()), pending))
        self.assertFalse(check(packet(policy.items()), pending))
        for size in range(len(data)):
            self.assertFalse(check(data[:size]))
        for key in fields:
            self.assertFalse(check(packet([(k, v) for k, v in fields.items() if k != key])))
        self.assertFalse(check(packet(fields.items(), 0x0a10)))
        self.assertFalse(check(packet([*fields.items(), (1, b'velum_guard\0')])))
        for key, bad in [(1, b'other\0'), (2, b'other\0'), (4, struct.pack('!I', 3)),
                         (8, ip[:-1] + b'\3'), (8, ip[:9] + b'\x11' + ip[10:]), (9, b'xx' + syn[2:]),
                         (9, syn[:2] + b'xx' + syn[4:]), (9, syn[:13] + b'\x12' + syn[14:]),
                         (12, bytes(4)), (16, struct.pack('!I', 1))]:
            with self.subTest(field=key):
                self.assertFalse(check(packet({**fields, key: bad}.items())))

    def test_udp_probe_requires_its_own_drop_from_the_selected_chain(self):
        observe = resolved['observe_probe']
        table = 'velum_dns_' + 'a2' * 16
        ipv4 = bytes.fromhex('4500002b0000400040110000c6120001c6120002')
        ipv6 = bytes.fromhex('6000000000171140') + bytes(16) + bytes.fromhex('fd000018' + '00' * 11 + '02')
        for index, ip, sport, dport in [(0, ipv4, 30100, 53), (5, ipv6, 30105, 853)]:
            udp = struct.pack('!HHHH', sport, dport, 23, 0)
            fields = {1: b'velum_guard\0', 2: b'output\0', 4: struct.pack('!I', 1), 6: b'abcd',
                      8: ip, 9: udp, 12: struct.pack('!I', 14), 16: bytes(4)}
            rule = {k: v for k, v in fields.items() if k != 16}
            rule[4] = struct.pack('!I', 3)
            policy = {k: v for k, v in fields.items() if k not in (8, 9, 12)}
            session = {**rule, 1: table.encode() + b'\0', 2: b'out\0', 5: struct.pack('=HH', 8, 1) + bytes(4)}

            def drops(*messages, name=None):
                with (patch('socket.socket') as create, patch('socket.if_nametoindex', return_value=14),
                      patch.dict(observe.__globals__, probe_result=lambda *args: errno.EPERM)):
                    events = create.return_value.__enter__.return_value
                    events.recvmsg.side_effect = [(self.trace_packet(m.items()), [], 0, (0, 0))
                                                  for m in messages] + [BlockingIOError()]
                    return observe('f2uplink', 992, index, name)[1]

            self.assertEqual(drops(fields), 1)
            self.assertEqual(drops(rule, policy, policy), 1)
            self.assertEqual(drops(rule, {**policy, 6: b'xxxx'}), 0)
            self.assertEqual(drops(session, name=table), 1)
            self.assertEqual(drops(fields, name=table), 0)
            self.assertEqual(drops(session), 0)
            protocol = 9 if index == 0 else 6
            for key, bad in [(1, b'other\0'), (2, b'out\0'), (8, ip[:-1] + b'\3'),
                             (8, ip[:protocol] + b'\6' + ip[protocol + 1:]),
                             (9, b'xx' + udp[2:]), (9, udp[:2] + b'xx' + udp[4:]),
                             (9, udp[:4] + bytes(4)), (9, udp[:-1]), (12, bytes(4)), (16, bytes(3) + b'\1')]:
                with self.subTest(index=index, key=key, bad=bad):
                    self.assertEqual(drops({**fields, key: bad}), 0)

    def test_session_trace_requires_exact_rule_drop_and_syn_in_one_message(self):
        matcher = resolved['matches_probe_drop']
        table = 'velum_dns_' + 'a2' * 16
        verdict = struct.pack('=HH', 8, 1) + bytes(4)
        ipv4 = bytes.fromhex('450000280000400040060000c6120001c6120002')
        ipv6 = bytes.fromhex('6000000000140640') + bytes(16) + bytes.fromhex('fd000018' + '00' * 11 + '02')
        for host, ip, sport, dport in [('198.18.0.2', ipv4, 30102, 53), ('fd00:18::2', ipv6, 30107, 853)]:
            syn = struct.pack('!HH', sport, dport) + bytes(8) + b'\x50\x02' + bytes(6)
            fields = {1: table.encode() + b'\0', 2: b'out\0', 4: struct.pack('!I', 3), 5: verdict,
                      6: b'abcd', 8: ip, 9: syn, 12: struct.pack('!I', 14)}

            def check(attrs, name=table):
                return matcher(self.trace_packet(attrs.items()), 14, host, 'tcp', sport, dport, {b'abcd'}, name)

            self.assertTrue(check(fields))
            self.assertFalse(check(fields, None))
            self.assertFalse(check(fields, 'velum_dns_' + 'b3' * 16))
            self.assertFalse(check({**fields, 1: b'velum_dns_x\0'}, 'velum_dns_x'))
            for key in fields:
                self.assertFalse(check({k: v for k, v in fields.items() if k != key}))
            for key, bad in [(1, b'velum_guard\0'), (2, b'output\0'), (4, struct.pack('!I', 1)),
                             (5, bytes(4)), (5, verdict[:-1] + b'\1'), (5, verdict * 2),
                             (5, struct.pack('=HH', 8, 2) + bytes(4)), (5, verdict[:-1]),
                             (8, ip[:-1] + b'\3'), (9, b'xx' + syn[2:]), (9, syn[:2] + b'xx' + syn[4:]),
                             (9, syn[:13] + b'\x12' + syn[14:]), (12, bytes(4)), (16, bytes(4))]:
                with self.subTest(host=host, field=key, bad=bad):
                    self.assertFalse(check({**fields, key: bad}))
            policy = {k: v for k, v in fields.items() if k not in (5, 8, 9, 12)}
            self.assertFalse(check({**policy, 4: struct.pack('!I', 1), 16: bytes(4)}))

    def test_each_of_eight_refusals_needs_matching_counters(self):
        probe = resolved['probe_sockets']
        probes = resolved['PROBES']

        def verify(error, attempts, wire=0, cases=probes, tcp=None, table=None, udp_drops=None):
            def observed(link, uid, i, session_table):
                self.assertEqual(session_table, table)
                if cases[i][1] == 'tcp':
                    return (error, int(error == errno.EPERM)) if tcp is None else (tcp[0], tcp[2])
                return error, int(error == errno.EPERM) if udp_drops is None else udp_drops

            def count(i):
                return tcp[1] if tcp and cases[i][1] == 'tcp' else attempts

            counters = iter(dict(wire=wire if after else 0, **{'bound_' + str(i): count(i) if after else 0})
                            for i in range(len(cases)) for after in (False, True))
            with patch.dict(probe.__globals__, observe_probe=observed, counts=lambda vm: next(counters),
                            PROBES=cases), redirect_stdout(io.StringIO()):
                vm = Mock()
                result = probe(vm, 'f2uplink', 992, table)
                rules = [c.args for c in vm.run.call_args_list if c.args[:3] == ('nft', 'add', 'rule')]
                self.assertEqual(len(rules), len(cases))
                for rule in rules:
                    self.assertEqual(rule[-4:], ('meta', 'nftrace', 'set', '1'))
                return result

        for error, attempts in [(errno.EPERM, 1), (errno.ENETUNREACH, 0)]:
            self.assertEqual(set(verify(error, attempts)), set(probes))
        self.assertEqual(list(verify(errno.EPERM, 1, tcp=(errno.ETIMEDOUT, 2, 2)).values()).count('TRACE_DROP'), 4)
        table = 'velum_dns_' + 'a2' * 16
        self.assertEqual(set(verify(errno.EPERM, 1, tcp=(errno.ETIMEDOUT, 2, 2), table=table)), set(probes))
        with self.assertRaises(AssertionError):
            verify(errno.EPERM, 1, tcp=(errno.ETIMEDOUT, 2, 1), table=table)
        with self.assertRaises(RuntimeError):
            verify(errno.EPERM, 1, wire=1, table=table)
        for error, attempts, drops in [(errno.EPERM, 1, 0), (errno.EPERM, 1, 2), (errno.ENETUNREACH, 0, 1)]:
            with self.subTest(error=error, drops=drops), self.assertRaises(AssertionError):
                verify(error, attempts, udp_drops=drops)
        for tcp in [(errno.ETIMEDOUT, 2, 1), (errno.ETIMEDOUT, 0, 0), (errno.ETIMEDOUT, 1, 0),
                    (errno.EPERM, 1, 0), (0, 2, 2), (errno.ECONNREFUSED, 2, 2)]:
            with self.subTest(tcp=tcp), self.assertRaises(AssertionError):
                verify(errno.EPERM, 1, tcp=tcp)
        for error, attempts in [(0, 0), (errno.EPERM, 0), (errno.EPERM, 2), (errno.ENETUNREACH, 1),
                                (errno.ETIMEDOUT, 1), (errno.EACCES, 1), (errno.ECONNREFUSED, 1)]:
            with self.subTest(error=error, attempts=attempts), self.assertRaises(AssertionError):
                verify(error, attempts)
        with self.assertRaises(AssertionError):
            verify(errno.EPERM, 1, cases=probes[:-1])
        with self.assertRaises(RuntimeError):
            verify(errno.EPERM, 1, wire=1)

    def test_rpdb_denial_needs_a_stub_query_no_receipt_and_no_physical_dns(self):
        before = dict(stub_root=3, attempt=0, wire=0)
        check = partial(resolved['check_query'], 28, resolved['WG'])
        check('rpdb', None, set(), before, dict(before, stub_root=4))
        for proof, seen, changes in [('rpdb', set(), {}), ('rpdb', {resolved['WG']}, dict(stub_root=4)),
                                     ('rpdb', set(), dict(stub_root=4, wire=1)), ('attempt', set(), dict(stub_root=4)),
                                     (None, set(), dict(stub_root=4))]:
            with self.assertRaises(AssertionError):
                check(proof, None, seen, before, {**before, **changes})

    def test_trace_logs_no_arbitrary_query_name_or_optional_payload(self):
        packet = (b'\x12\x34\x01\0\0\1' + bytes(6) + b'\x09sensitive\x06secret\0'
                  + b'\0\1\0\1' + b'private-payload')
        with redirect_stdout(io.StringIO()) as trace:
            resolved['trace_query'](packet, resolved['SPLIT'])
        self.assertIn('other-' + resolved['fingerprint'](b'sensitive.secret') + ' type 1', trace.getvalue())
        for value in ('sensitive', 'secret', 'private-payload'):
            self.assertNotIn(value, trace.getvalue())

    def test_split_matrix_rejects_an_extra_interface_before_dns_changes(self):
        vm = Mock()
        interfaces = [(1, 'lo'), (2, 'f2uplink'), (3, 'eth0')]
        with (patch('socket.if_nameindex', return_value=interfaces), redirect_stdout(io.StringIO()),
              self.assertRaises(AssertionError)):
            resolved['split_matrix'](vm, SimpleNamespace(UPLINK='f2uplink'), None, None, None, False)
        vm.run.assert_not_called()

    def test_split_matrix_checks_both_record_types_and_whole_cycle(self):
        matrix = resolved['split_matrix']
        vm, lab = Mock(), Mock(UPLINK='f2uplink')
        vm.run.return_value = 'inactive'

        def lookup(vm, split, expected, *, kinds=(1, 28)):
            nonlocal wire
            if expected != resolved['WG']:
                wire += 2
                return
            queries.append((split, kinds))
            if len(queries) == 4:
                if fault == 'leak':
                    wire += 1
                if fault in ('missing', 'leak'):
                    raise AssertionError()

        def disconnect(*args):
            nonlocal wire
            if fault == 'disconnect':
                wire += 1
            return dict(state='disconnected')

        for fault in ('missing', 'leak', 'disconnect', None):
            wire, queries = 0, []
            vm.reset_mock()
            with (self.subTest(fault=fault), redirect_stdout(io.StringIO()),
                  patch('socket.if_nameindex', return_value=[(1, 'lo'), (2, lab.UPLINK)]),
                  patch.dict(matrix.__globals__, check_links=Mock(), lookup=lookup, counts=lambda vm: dict(wire=wire))):
                if fault:
                    reason = 'No verified WireGuard answer' if fault == 'missing' else 'Physical DNS egress'
                    label = 'cycle' if fault == 'disconnect' else 'split/AAAA'
                    with self.assertRaisesRegex(RuntimeError, reason + '.*ipv4-route-only/' + label):
                        matrix(vm, lab, None, disconnect, None, True)
                else:
                    proof = matrix(vm, lab, None, disconnect, None, True)
                    self.assertEqual(proof['passed'], wrapper['SPLIT_MATRIX_SCENARIOS'])
                    self.assertEqual(proof['directDNS'], 0)
                self.assertEqual(queries, [(split, (kind,)) for split in (False, True) for kind in (1, 28)] * 4)
                self.assertEqual([c.args[-1] for c in vm.run.call_args_list if c.args[0] == 'resolvectl'],
                                 [value for host in ('198.18.0.3', 'fd00:18::2')
                                  for prefix in ('~', '') for value in (host, prefix + resolved['CORP'])])

    def test_containment_table_lifetime(self):
        check = resolved['containment_tables']
        name = 'velum_dns_' + 'a2' * 16
        vm = Mock()
        for names, connected, ok in [([], False, True), ([name], True, True), ([name], False, False),
                                     ([], True, False), ([name[:-1]], True, False), ([name, 'velum_guard'], True, False)]:
            tables = [dict(table=dict(family='inet', name=n)) for n in ['other_vpn', *names]]
            vm.run.side_effect = [json.dumps(dict(nftables=tables)), 'foreign']
            if ok:
                self.assertEqual(check(vm, connected), ('foreign', name if connected else None))
            else:
                with self.assertRaises(AssertionError):
                    check(vm, connected)

    def test_containment_matrix_replays_each_question_and_rejects_leaks(self):
        matrix = resolved['split_matrix']
        vm, lab = Mock(), Mock(UPLINK='f2uplink')

        def connect(*args):
            nonlocal active
            active = True

        def disconnect(*args):
            nonlocal active
            active = False
            if fault == 'disconnect':
                counters['wire'] += 1
            if fault == 'late':
                records.append(resolved['WG'] + ' ' + queries[-1].hex())
            return dict(state='disconnected')

        def run(*args):
            nonlocal server
            if args[:2] == ('resolvectl', 'dns'):
                server = args[-1]

        def receive(size):
            request = sock.send.call_args.args[0]
            query = request[12:]
            queries.append(query)
            split = b'corp' in query
            counters['stub_root'] += 1
            if active and split and fault != 'private-answer':
                if fault == 'private-receipt':
                    records.append(resolved['WG'] + ' ' + query.hex())
                raise TimeoutError()
            if active and fault == 'missing':
                raise TimeoutError()
            host = resolved['WG'] if active else server if split else resolved['GLOBAL']
            counters['tunnel' if active else 'wire'] += 1
            return resolved['dns_reply'](request, host, records.append)

        lab.connect.side_effect = connect
        vm.run.side_effect = run
        receipts = SimpleNamespace(read_text=lambda: '\n'.join(records))
        table = 'velum_dns_' + 'a2' * 16

        def probe(*args):
            self.assertTrue(active)
            self.assertEqual(len(queries), 4)
            return dict.fromkeys(resolved['PROBES'][:7 if fault == 'partial' else 8], 'EPERM')

        def inventory(vm, connected):
            return ('changed' if connected and fault == 'foreign' else 'original', table if connected else None)

        for fault in ('partial', 'disconnect', 'late', 'private-answer', 'private-receipt', 'missing', 'routes', 'foreign', None):
            active, server = False, None
            counters = dict(stub_root=0, wire=0, tunnel=0)
            queries, records = [], []
            routes = Mock(side_effect=['original', 'changed']) if fault == 'routes' else Mock()
            tables, sockets = Mock(side_effect=inventory), Mock(side_effect=probe)
            with (self.subTest(fault=fault), redirect_stdout(io.StringIO()), patch('socket.socket') as create,
                  patch('socket.if_nameindex', return_value=[(1, 'lo'), (2, lab.UPLINK)]),
                  patch.dict(matrix.__globals__, check_links=Mock(), containment_tables=tables, foreign_routes=routes,
                             verified_uid=lambda: 992, probe_sockets=sockets,
                             RECEIPTS=receipts, counts=lambda vm: counters.copy())):
                sock = create.return_value.__enter__.return_value
                sock.recv.side_effect = receive
                execute = partial(matrix, vm, lab, None, disconnect, None, False, containment=True)
                if fault:
                    with self.assertRaises(RuntimeError if fault in ('disconnect', 'missing') else AssertionError):
                        execute()
                    continue
                proof = execute()
                self.assertEqual(proof['mode'], 'dns-containment-matrix')
                sockets.assert_called_once_with(vm, lab.UPLINK, 992, table)
                self.assertEqual(proof['sessionBoundSockets'], 8)
                self.assertEqual(proof['passed'], wrapper['SPLIT_MATRIX_SCENARIOS'])
                self.assertEqual(proof['directDNS'], 0)
                self.assertEqual(counters, dict(stub_root=48, wire=32, tunnel=8))
                self.assertEqual(len({query[1:33] for query in queries}), 48)
                self.assertEqual(queries, [resolved['question'](q[1:33], split, kind)
                                           for q, (split, kind) in zip(queries, [(False, 1), (False, 28),
                                                                                (True, 1), (True, 28)] * 12)])
                self.assertEqual(tables.call_args_list, [call(vm, False)] +
                                 [call(vm, True), call(vm, True), call(vm, False)] * 4)

    def test_unguarded_probe_reports_both_physical_record_types(self):
        probe = resolved['probe_unguarded_split']
        with (patch.dict(probe.__globals__, counts=lambda vm: {'wire': next(values)},
                         resolver_routes=lambda *args, **kwargs: set(),
                         lookup=lambda *args, **kwargs: self.fail('unexpected DNS path')),
              redirect_stdout(io.StringIO()) as trace):
            for counters, labels in [([4, 5, 5, 6], 'A, AAAA'), ([4, 4, 4, 5], 'AAAA'), ([4, 5, 5, 5], 'A')]:
                values = iter(counters)
                with self.assertRaisesRegex(RuntimeError, rf'Physical DNS egress without guard.*\({labels}\)'):
                    probe(None, 'f2uplink', 992)
        self.assertIn('UDP/53 unbound velum0 bound f2uplink', trace.getvalue())

    def test_unguarded_split_diagnoses_both_stub_failures_even_when_bound_route_denied(self):
        probe = resolved['probe_unguarded_split']
        receipts = SimpleNamespace(read_text=lambda: '')
        calls = []

        def route(host, uid, proto, port, bound=None):
            calls.append((host, uid, proto, port, bound))
            if not bound:
                return 'velum0'
            return bound if port == 8081 else None

        def receive(size):
            request = sock.send.call_args.args[0]
            if request[-4:] == struct.pack('!HH', 1, 1):
                return request[:2] + bytes.fromhex('8182') + request[4:]
            raise TimeoutError()

        with (patch.dict(probe.__globals__, resolver_route=route, RECEIPTS=receipts,
                         counts=lambda vm: dict(wire=4, tunnel=0)),
              patch('socket.socket') as create, redirect_stdout(io.StringIO()) as trace):
            sock = create.return_value.__enter__.return_value
            sock.recv.side_effect = receive
            with self.assertRaisesRegex(RuntimeError, r'No verified WireGuard answer.*\(A, AAAA\)'):
                probe(None, 'f2uplink', 992)
        for port, bound in [(53, None), (53, 'f2uplink'), (8081, 'f2uplink')]:
            self.assertIn((resolved['SPLIT'], 992, 'udp', port, bound), calls)
        self.assertIn('UDP/53 unbound velum0 bound ENETUNREACH bound UDP/8081 f2uplink', trace.getvalue())
        self.assertIn('DNS split 1 SERVFAIL', trace.getvalue())
        self.assertIn('DNS split 28 timeout', trace.getvalue())
        self.assertEqual(sock.send.call_count, 2)
        sock.setsockopt.assert_not_called()
        sock.connect.assert_called_with(('127.0.0.53', 53))

    def test_unguarded_split_accepts_only_two_verified_answers(self):
        probe = resolved['probe_unguarded_split']

        def lookup(vm, split, expected, *, kinds):
            self.assertTrue(split)
            self.assertEqual(expected, resolved['WG'])
            checked.extend(kinds)
            if kinds == (missing,):
                raise AssertionError()

        with (patch.dict(probe.__globals__, counts=lambda vm: dict(wire=4), lookup=lookup,
                         resolver_routes=lambda *args, **kwargs: {(resolved['SPLIT'], 'udp', 53)}),
              redirect_stdout(io.StringIO())):
            for missing, label in [(1, 'A'), (28, 'AAAA'), (None, None)]:
                checked = []
                if missing:
                    with self.assertRaisesRegex(RuntimeError, rf'No verified WireGuard answer.*\({label}\)'):
                        probe(None, 'f2uplink', 992)
                else:
                    probe(None, 'f2uplink', 992)
                self.assertEqual(checked, [1, 28])

    def test_timeout_needs_evidence_and_no_direct_egress(self):
        before = dict(wire=5, attempt=5, tunnel=0)
        check = partial(resolved['check_query'], 28, None, 'tunnel', None)
        check(set(), before, dict(before, tunnel=1))
        for seen, changes in [(set(), {}), (set(), dict(tunnel=1, wire=6)),
                              ({resolved['WG']}, dict(tunnel=1)), (set(), dict(attempt=6))]:
            with self.assertRaises(AssertionError):
                check(seen, before, {**before, **changes})

    def test_tunnel_reply_cannot_mask_a_parallel_physical_query(self):
        wg, split = resolved['WG'], resolved['SPLIT']
        before = dict(wire=5, attempt=5, tunnel=0)
        check = partial(resolved['check_query'], 1, wg, 'attempt', resolved['ANSWERS'][wg][1])
        check({wg}, before, dict(before, tunnel=1))
        for seen, changes in [({wg}, {}), ({wg, split}, dict(tunnel=1)), ({wg}, dict(tunnel=1, wire=6))]:
            with self.assertRaises(AssertionError):
                check(seen, before, {**before, **changes})

    def test_strict_split_lookup_requires_two_answers_even_when_guard_blocks_the_uplink(self):
        lookup, wg = resolved['lookup'], resolved['WG']

        def replay(aaaa, blocked=None):
            before = dict(wire=4, attempt=4, tunnel=0)
            after_a = dict(before, attempt=5, tunnel=1)
            after_aaaa = dict(after_a, attempt=6, tunnel=1 if aaaa == 'timeout' else 2)
            if aaaa == 'egress':
                after_aaaa['wire'] += 1
            snapshots = iter([before, after_a, after_a, after_aaaa])
            records = []
            receipts = SimpleNamespace(read_text=lambda: '\n'.join(records))

            def receive(size):
                request = sock.send.call_args.args[0]
                if request[-4:] == struct.pack('!HH', 28, 1):
                    if aaaa == 'timeout':
                        raise TimeoutError()
                    if aaaa == 'stale':
                        # The peer recorded only the earlier A question.
                        return resolved['dns_reply'](request, wg, lambda record: None)
                return resolved['dns_reply'](request, wg, records.append)

            with (patch.dict(lookup.__globals__, RECEIPTS=receipts, counts=lambda vm: next(snapshots)),
                  patch('socket.socket') as create, redirect_stdout(io.StringIO())):
                sock = create.return_value.__enter__.return_value
                sock.recv.side_effect = receive
                lookup(None, True, wg, blocked=blocked)
                self.assertEqual([call.args[0][-4:] for call in sock.send.call_args_list],
                                 [struct.pack('!HH', kind, 1) for kind in (1, 28)])

        replay('answer')
        replay('timeout', blocked='attempt')
        for outcome in ('timeout', 'stale', 'egress'):
            with self.subTest(aaaa=outcome), self.assertRaises(AssertionError):
                replay(outcome)

    def test_edns_questions_have_distinct_answers_and_receipts(self):
        for kind in (1, 28):
            for split in (False, True):
                query = resolved['question'](b'ab' * 16, split, kind)
                request = b'\x12\x34\x01\0\0\1' + bytes(6) + query
                edns = request[:11] + b'\x01' + query + b'\0\0\x29\x04\xd0' + bytes(6)
                answers = set()
                for host in resolved['ANSWERS']:
                    saved = []
                    packet = resolved['dns_reply'](edns, host, saved.append)
                    self.assertEqual(packet[10:12], b'\0\1')
                    self.assertTrue(packet.endswith(b'\0\0\x29\x04\xd0' + bytes(6)))
                    self.assertEqual(saved, [host + ' ' + query.hex()])
                    answers.add(resolved['parse_response'](request, packet))
                self.assertIn(guard_guest['BACKUP_DNS'], resolved['ANSWERS'])
                self.assertIn(guard_guest['ENDPOINTS'][1], resolved['ANSWERS'])
                self.assertIn(guard_guest['RENEWED_BACKUP_DNS'], resolved['ANSWERS'])
                self.assertEqual(len(answers), 6)

    def test_no_reply_for_other_names_or_short_queries(self):
        for packet in [b'', bytes(8), b'\x12\x34\x01\0\0\1' + bytes(6) + b'\x20' + b'ab' * 16 + b'\x05other\0\0\1\0\1']:
            self.assertIsNone(resolved['dns_reply'](packet, resolved['WG'], self.fail))

    def test_bad_edns_never_produces_a_receipt_or_reply(self):
        question = resolved['question'](b'ab' * 16, False, 1)
        query = b'\x12\x34\x01\0\0\1' + bytes(5) + b'\x01' + question
        opt = b'\0\0\x29\x04\xd0' + bytes(6)
        for extra in (b'', opt[:-1], opt + b'extra', opt[:6] + b'\x01' + opt[7:]):
            self.assertIsNone(resolved['dns_reply'](query + extra, resolved['WG'], self.fail))

    def test_rejects_mismatched_truncated_or_malformed_answer(self):
        request = b'\x12\x34\x01\0\0\1' + bytes(6) + resolved['question'](b'ab' * 16, True, 28)
        reply = resolved['dns_reply'](request, resolved['WG'], lambda receipt: None)
        for packet in (reply[:-1], b'\x00' + reply[1:], reply[:2] + b'\x83' + reply[3:],
                       reply.replace(b'corp', b'fake'), reply[:len(request)] + b'\xc0\x10' + reply[len(request) + 2:]):
            with self.assertRaises(AssertionError):
                resolved['parse_response'](request, packet)

if __name__ == '__main__':
    unittest.main()
