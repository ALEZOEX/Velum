"""Offline checks for overlapping UDP owners in the Linux XHTTP lab."""
import importlib.util
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

path = Path(__file__).resolve().parents[1] / 'test-linux-network.py'
spec = importlib.util.spec_from_file_location('lab', path)
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class UDPShareTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        for mock in (patch.object(lab, 'require_isolation'), patch.object(lab.socket, 'socket'),
                     patch.object(lab.subprocess, 'Popen'), patch.object(lab.subprocess, 'run'),
                     patch.object(lab.select, 'select', return_value=([1], [], []))):
            mock.start()
            self.addCleanup(mock.stop)

    def test_flag_is_opt_in(self):
        with patch.object(lab, 'XRAY', path), patch.object(lab, 'isolated') as isolated:
            lab.main([])
            default = lab.subprocess.run.call_args
            self.assertNotIn('--udp-share', default.args[0])
            lab.main(['--udp-share'])
            opt = lab.subprocess.run.call_args
            self.assertGreater(opt.kwargs['timeout'], default.kwargs['timeout'])
            command = opt.args[0]
            lab.main(command[command.index('--isolated'):])
            self.assertTrue(isolated.call_args.kwargs['udp_share'])
            with patch('sys.stderr'), self.assertRaises(SystemExit):
                lab.main(['--udp-share', '--sni-only'])

    def test_isolation_precedes_sockets_and_children(self):
        lab.require_isolation.side_effect = RuntimeError('not isolated')
        with self.assertRaisesRegex(RuntimeError, 'not isolated'):
            lab.check_udp_share(self.folder, 'launcher', '198.19.0.2', '198.18.0.1', selected=False)
        lab.socket.socket.assert_not_called()
        lab.subprocess.Popen.assert_not_called()
        lab.subprocess.run.assert_not_called()

    def exercise(self, *, selected=False, v6=False, leak=False, lost=False, stale=False, bad_recovery=False):
        target, direct = ('fd00:19::2', 'fd00:18::1') if v6 else ('198.19.0.2', '198.18.0.1')
        source = '2001:db8::1' if v6 else '192.0.2.1'
        lab.socket.socket.return_value.__enter__.return_value.getsockname.return_value = (source, 12345)
        held = lab.subprocess.Popen.return_value.__enter__.return_value
        held.poll.return_value = None
        held.returncode = 0
        events = []

        def receipt(packet, peer):
            lab.RouteEcho((packet.encode(), Mock()), (peer, 54321), Mock(receipts=self.folder / 'udp.log'))

        def ready():
            events.append('A')
            before = lab.subprocess.Popen.call_args.args[0][-2]
            receipt(before, direct)
            return before + direct

        def overlap(command, **kwargs):
            self.assertEqual(events, ['A'])
            events.append('B')
            first = lab.subprocess.Popen.call_args.args[0]
            self.assertEqual((first[0], command[0]), (sys.executable, 'launcher') if selected
                             else ('launcher', sys.executable))
            self.assertEqual(first[5:8], command[5:8])
            self.assertEqual((first[5], first[7]), (source, target))
            self.assertEqual(len(set(first[-2:] + command[-1:])), 3)
            peer = direct if leak else target
            if leak or not selected:
                receipt(command[-1], peer)
            reply = 'no reply' if lost or (selected and not leak) else command[-1] + peer
            return Mock(stdout=first[-2] + peer if stale else reply)

        def resume(value, *, timeout):
            self.assertEqual((value, events), ('resume\n', ['A', 'B']))
            events.append('recovered')
            after = lab.subprocess.Popen.call_args.args[0][-1]
            receipt(after, direct)
            held.poll.return_value = 0
            return after + (target if bad_recovery else direct), None

        held.stdout.readline.side_effect = ready
        held.communicate.side_effect = resume
        lab.subprocess.run.side_effect = overlap
        with patch('sys.stdout'):
            errors = lab.check_udp_share(self.folder, 'launcher', target, direct, selected=selected)
        self.assertEqual(events, ['A', 'B', 'recovered'])
        return errors

    def test_matrix_and_probe(self):
        ports = set()
        for selected in (False, True):
            for v6 in (False, True):
                self.assertEqual(self.exercise(selected=selected, v6=v6), [])
                first = lab.subprocess.Popen.call_args.args[0]
                source, port, target, before, after = first[5:]
                ports.add(port)
                # Run A's actual child code with a fake socket and a pipe barrier.
                with patch.object(lab.socket, 'socket') as opened, patch.object(sys, 'argv', first[4:]), \
                        patch('sys.stdin', io.StringIO('resume\n')), patch('sys.stdout', io.StringIO()):
                    sock = opened.return_value.__enter__.return_value
                    sock.getsockname.return_value = (source, int(port))
                    sock.sendto.side_effect = lambda packet, _: len(packet)
                    sock.recvfrom.side_effect = [(n.encode() + b'peer', (target, 8080)) for n in (before, after)]
                    exec(first[4], {})
                    opened.assert_called_once_with(lab.socket.AF_INET6 if v6 else lab.socket.AF_INET,
                                                   lab.socket.SOCK_DGRAM)
                    sock.setsockopt.assert_called_once_with(lab.socket.SOL_SOCKET, lab.socket.SO_REUSEADDR, 1)
                    sock.bind.assert_called_once_with((source, int(port)))
                    self.assertEqual([c.args for c in sock.sendto.call_args_list],
                                     [(n.encode(), (target, 8080)) for n in (before, after)])
        self.assertEqual(len(ports), 4)

    def test_direct_delivery_fails_even_without_reply(self):
        for selected in (False, True):
            for lost in (False, True):
                errors = self.exercise(selected=selected, leak=True, lost=lost)
                self.assertIn("peer recorded ['198.18.0.1']", errors[0])

    def test_proxy_receipt_survives_lost_echo(self):
        self.assertEqual(self.exercise(lost=True), [])

    def test_barrier_failure_stops_a_before_launching_b(self):
        held = lab.subprocess.Popen.return_value.__enter__.return_value
        held.poll.return_value = None
        held.stdout.readline.return_value = 'stale'
        with self.assertRaisesRegex(AssertionError, 'A did not start direct'):
            lab.check_udp_share(self.folder, 'launcher', '198.19.0.2', '198.18.0.1', selected=False)
        held.terminate.assert_called_once()
        held.wait.assert_called_once()
        lab.subprocess.run.assert_not_called()

    def test_stale_reply_and_failed_recovery(self):
        self.assertTrue(self.exercise(stale=True))
        with self.assertRaisesRegex(AssertionError, 'A did not recover'):
            self.exercise(bad_recovery=True)


if __name__ == '__main__':
    unittest.main()
