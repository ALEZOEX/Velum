"""Offline checks for overlapping TUN DNS exchanges in the Linux lab."""
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, Mock, patch

path = Path(__file__).resolve().parents[1] / 'test-linux-network.py'
spec = importlib.util.spec_from_file_location('lab', path)
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class DNSOverlapTest(unittest.TestCase):
    def test_flag_reaches_isolated_process_with_extra_time(self):
        with patch.object(lab, 'XRAY', path), patch.object(lab.subprocess, 'run') as run:
            lab.main([])
            default = run.call_args
            lab.main(['--dns-overlap'])
            command = run.call_args.args[0]
            self.assertNotIn('--dns-overlap', default.args[0])
            self.assertGreaterEqual(run.call_args.kwargs['timeout'] - default.kwargs['timeout'],
                                    2 * lab.API_TIMEOUT + 10)
            with patch.object(lab, 'isolated') as isolated:
                lab.main(command[command.index('--isolated'):])
                self.assertTrue(isolated.call_args.kwargs['dns_overlap'])

    def exercise(self, *, changed_port=False, wrong_id=False, expire_a=True, lost=False,
                 suffix='', log_at=10, reply_delay=0, record=None):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        folder = root / 'dns-overlap'
        folder.mkdir()
        release = folder / 'release'
        peer = Mock()
        a, b = MagicMock(), MagicMock()
        a.__enter__.return_value = a
        b.__enter__.return_value = b
        now = 0

        def advance(seconds):
            nonlocal now
            now += seconds

        def forward(query, target):
            self.assertEqual(target, ('192.0.2.53', 53))
            is_b = query[:2] == b'Vb'
            self.assertEqual(now, 5 if is_b else 0)
            sender = ('1.1.1.1', 40001 if changed_port and is_b else 40000)
            upstream = (b'02' if is_b else b'01') + query[2:]
            # Capture the peer's reply; only deliver it when its gate opens.
            with patch.object(lab, 'wait_for') as wait:
                lab.OverlapResolver((upstream, peer), sender, Mock(folder=folder))
                if is_b:
                    self.assertFalse(wait.call_args.args[0]())
                else:
                    peer.sendto.assert_not_called()

        def api(path, body=None):
            if path == 'connect':
                self.assertEqual(body['settings']['dns'], 'udp://1.1.1.1:5353')
                return {'state': 'running'}
            if path == 'disconnect':
                return {'state': 'disconnected'}
            self.assertEqual(path, 'logs')
            self.assertFalse(release.exists())
            name = 'a' if expire_a and now >= log_at else 'b'
            question = f'overlap-{name}.velum.test.{suffix} IN A'
            return {'entries': [{'message': f'dns: exchange failed for {question}: context deadline exceeded'}]}

        def reply(_):
            self.assertTrue(release.exists())
            self.assertGreaterEqual(now, 10)
            self.assertLess(now, 15)
            self.assertLessEqual(b.settimeout.call_args.args[0], 15 - now)
            advance(reply_delay)
            if lost:
                raise lab.socket.timeout
            data, _ = peer.sendto.call_args.args
            self.assertEqual(data[:2], b'02')
            if record is not None:
                offset = len(lab.overlap_query('b'))
                data = data[:offset] + record(data[offset:])
            return (b'Va' if wrong_id else b'Vb') + data[2:], ('192.0.2.53', 53)

        a.sendto.side_effect = b.sendto.side_effect = forward
        b.recvfrom.side_effect = reply
        with patch.object(lab.socket, 'socket', side_effect=[a, b]), patch.object(lab, 'time') as clock, \
                patch.object(lab, 'run', return_value='[]'), patch.object(lab, 'routing_snapshot', return_value=[]):
            clock.sleep.side_effect = advance
            clock.monotonic.side_effect = lambda: now
            with patch('sys.stdout'):
                lab.check_dns_overlap(api, root, [])

    def test_answer_after_first_deadline(self):
        self.exercise()

    def test_suffix_match_does_not_release_b(self):
        with self.assertRaises(TimeoutError):
            self.exercise(suffix='example.')

    def test_log_delay_does_not_extend_b_deadline(self):
        with self.assertRaisesRegex(AssertionError, 'B deadline'):
            self.exercise(log_at=12, reply_delay=4)

    def test_missing_resource_record_rejected(self):
        with self.assertRaisesRegex(AssertionError, 'A record'):
            self.exercise(record=lambda rr: rr[-4:])

    def test_uncompressed_owner_accepted(self):
        self.exercise(record=lambda rr: lab.overlap_query('b')[12:-4] + rr[2:])

    def test_rejects_reopened_upstream(self):
        with self.assertRaisesRegex(AssertionError, 'one upstream UDP socket'):
            self.exercise(changed_port=True)

    def test_rejects_wrong_response_id(self):
        with self.assertRaisesRegex(AssertionError, 'DNS ID for B'):
            self.exercise(wrong_id=True)

    def test_detects_lost_reply_after_timeout(self):
        with self.assertRaisesRegex(AssertionError, 'No UDP DNS answer for B'):
            self.exercise(lost=True)

    def test_unrelated_timeout_does_not_release_b(self):
        with self.assertRaises(TimeoutError):
            self.exercise(expire_a=False)


if __name__ == '__main__':
    unittest.main()
