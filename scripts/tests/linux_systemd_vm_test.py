"""Offline checks for the QEMU wrapper. Never execute the guest or nft."""
from contextlib import redirect_stdout
from functools import partial
import hashlib
import io
import json
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch


scripts = Path(__file__).resolve().parents[1]
wrapper = runpy.run_path(str(scripts / 'test-linux-systemd-vm.py'))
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
        for bad in (marker(passed=proof['passed'][:-1]) + ok, marker(mode='gui-package') + ok,
                    marker(success=False) + ok, marker(xray=False) + ok, marker() * 2 + ok,
                    marker() + ok + 'GUEST_EXIT:1\n', marker(), ok):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                self.log.write_text(bad)
                self.read(self.log, 'guard-package', True)

    def test_resolved_requires_its_own_pins_and_all_scenarios(self):
        source = self.root / 'systemd-resolved.deb'
        source.write_bytes(b'changed')
        with self.assertRaises(ValueError):
            wrapper['stage_debs'](self.root, self.packages, wrapper['RESOLVED_DEBS'])
        proof = dict(success=True, mode='resolved-package', xray=True, passed=wrapper['RESOLVED_SCENARIOS'],
                     wgDrops=1, directDNS=0, restoredDNS=4, isolatedGuestTime=False)
        for update in [{}, dict(passed=proof['passed'][:-1]), dict(passed=wrapper['GUARD_SCENARIOS']),
                       dict(wgDrops=0), dict(wgDrops=True), dict(directDNS=1), dict(restoredDNS=3),
                       dict(isolatedGuestTime=True)]:
            self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps({**proof, **update}) + '\nGUEST_EXIT:0\n')
            if not update:
                self.assertEqual(self.read(self.log, 'resolved-package', True), proof)
            else:
                with self.assertRaises(SystemExit):
                    self.read(self.log, 'resolved-package', True)

    def test_separate_unguarded_probe_only_stages_the_selected_inputs(self):
        image = self.root / 'disk.qcow2'
        bundle = self.root / 'bundle.tar.gz'
        for path in (image, bundle, self.root / 'nftables.deb', self.root / 'systemd-resolved.deb'):
            path.write_bytes(b'local-fixture')
        digest = hashlib.sha256(bundle.read_bytes()).hexdigest()
        args = ['wrapper', '--image', str(image), '--guard-package', str(bundle), '--log', str(self.log),
                '--nft-debs', str(self.root), '--resolved-debs', str(self.root), '--probe-unguarded-split',
                '--isolate-guest-time']
        proof = dict(success=True, mode='unguarded-split', xray=True, passed=wrapper['SPLIT_PROBE_SCENARIOS'],
                     isolatedGuestTime=True)

        def fake_process(command, **options):
            if command[0] == 'genisoimage':
                seed = Path(command[-1])
                self.assertTrue((seed / 'probe-unguarded-split').is_file())
                self.assertTrue((seed / 'isolate-guest-time').is_file())
                for name in ('resolved-qa.py', 'guard-qa.py', 'nft-debs/nftables.deb', 'resolved-debs/systemd-resolved.deb'):
                    self.assertTrue((seed / name).is_file(), name)
            elif command[0] == 'qemu-system-x86_64':
                self.assertEqual(command[command.index('-nic') + 1], 'none')
                options['stdout'].write('VELUM_SYSTEMD_RESULT:' + json.dumps(proof) + '\nGUEST_EXIT:0\n')
            else:
                self.assertEqual(command[0], 'qemu-img')

        with (patch('os.geteuid', return_value=1000), patch('sys.argv', args),
              patch.dict(wrapper['NFT_DEBS'], {'nftables': digest}, clear=True),
              patch.dict(wrapper['RESOLVED_DEBS'], {'systemd-resolved': digest}, clear=True),
              patch('subprocess.run', side_effect=fake_process) as fake, redirect_stdout(io.StringIO())):
            wrapper['main']()
            self.assertEqual(fake.call_count, 3)
        with self.assertRaises(SystemExit):
            self.read(self.log, 'resolved-package', True)
        with self.assertRaises(SystemExit):
            self.read(self.log, 'unguarded-split', True)

    def test_explicit_diagnostic_failure_does_not_copy_guest_details(self):
        error = dict(success=False, error='Physical DNS egress without guard for ~corp.velum.example.org (A, AAAA)')
        self.log.write_text('VELUM_SYSTEMD_RESULT:' + json.dumps(error) + '\nGUEST_EXIT:1\n')
        with self.assertRaisesRegex(SystemExit, 'Physical DNS egress without guard for the split domain'):
            self.read(self.log, 'unguarded-split', True)


class ResolvedWireTest(unittest.TestCase):
    def test_trace_logs_no_arbitrary_query_name_or_optional_payload(self):
        packet = (b'\x12\x34\x01\0\0\1' + bytes(6) + b'\x09sensitive\x06secret\0'
                  + b'\0\1\0\1' + b'private-payload')
        with redirect_stdout(io.StringIO()) as trace:
            resolved['trace_query'](packet, resolved['SPLIT'])
        self.assertIn('other-' + resolved['fingerprint'](b'sensitive.secret') + ' type 1', trace.getvalue())
        for value in ('sensitive', 'secret', 'private-payload'):
            self.assertNotIn(value, trace.getvalue())

    def test_unguarded_probe_reports_both_physical_record_types(self):
        probe = resolved['probe_unguarded_split']
        with patch.dict(probe.__globals__, counts=lambda vm: {'wire': next(values)},
                        lookup=lambda *args, **kwargs: self.fail('unexpected DNS path')):
            values = iter([4, 5, 5, 6])
            with self.assertRaisesRegex(RuntimeError, r'Physical DNS egress without guard.*\(A, AAAA\)'):
                probe(None)
            values = iter([4, 4])
            with self.assertRaisesRegex(AssertionError, 'unexpected DNS path'):
                probe(None)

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
                self.assertEqual(len(answers), 3)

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
