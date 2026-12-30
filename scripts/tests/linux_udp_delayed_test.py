"""Offline checks for delayed responses after exclusive Linux UDP port reuse."""
import importlib.util
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, Mock, patch

path = Path(__file__).resolve().parents[1] / 'test-linux-network.py'
spec = importlib.util.spec_from_file_location('lab', path)
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class UDPDelayedTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        for mock in (patch.object(lab, 'require_isolation'), patch.object(lab.socket, 'socket'),
                     patch.object(lab.subprocess, 'run')):
            mock.start()
            self.addCleanup(mock.stop)

    def test_flag_is_opt_in(self):
        with patch.object(lab, 'XRAY', path), patch.object(lab, 'isolated') as isolated:
            lab.main([])
            default = lab.subprocess.run.call_args
            self.assertNotIn('--udp-delayed', default.args[0])
            lab.main(['--udp-delayed'])
            opt = lab.subprocess.run.call_args
            self.assertGreater(opt.kwargs['timeout'], default.kwargs['timeout'])
            command = opt.args[0]
            lab.main(command[command.index('--isolated'):])
            self.assertTrue(isolated.call_args.kwargs['udp_delayed'])
            self.assertNotIn('udp_share', isolated.call_args.kwargs)
            lab.main(['--isolated', '--udp-delayed', '--udp-share'])
            self.assertTrue(isolated.call_args.kwargs['udp_share'])
            self.assertTrue(isolated.call_args.kwargs['udp_delayed'])
            with patch('sys.stderr'), self.assertRaises(SystemExit):
                lab.main(['--udp-delayed', '--sni-only'])

    def test_isolation_precedes_sockets_and_children(self):
        lab.require_isolation.side_effect = RuntimeError('not isolated')
        with self.assertRaisesRegex(RuntimeError, 'not isolated'):
            lab.check_udp_delayed(self.folder, 'launcher', '198.19.0.2', '198.18.0.1', selected=False)
        lab.socket.socket.assert_not_called()
        lab.subprocess.run.assert_not_called()

    def test_server_waits_and_requires_successful_send(self):
        packet = b'delayed:' + b'a' * 24
        barrier = self.folder / packet.hex()
        peer = ('198.18.0.1', 45321)
        server = Mock(receipts=self.folder / 'udp.log')
        reply = packet + peer[0].encode()
        for size in (0, len(reply)):
            sock = Mock()
            sock.sendto.return_value = size

            def release(check):
                sock.sendto.assert_called_once_with(b'ready:' + reply, peer)
                self.assertFalse(check())
                barrier.touch()
                self.assertTrue(check())

            with patch.object(lab, 'wait_for', side_effect=release):
                if size:
                    lab.RouteEcho((packet, sock), peer, server)
                else:
                    with self.assertRaisesRegex(RuntimeError, 'Short delayed'):
                        lab.RouteEcho((packet, sock), peer, server)
            sock.sendto.assert_called_with(reply, peer)
            self.assertEqual(barrier.with_suffix('.sent').exists(), bool(size))
            barrier.unlink()

    def exercise(self, selected=False, v6=False, fault=None):
        target, direct = ('fd00:19::2', 'fd00:18::1') if v6 else ('198.19.0.2', '198.18.0.1')
        source = '2001:db8::1' if v6 else '192.0.2.1'
        first, second = (target, direct) if selected else (direct, target)
        route, new = MagicMock(), MagicMock()
        route.getsockname.return_value = (source, 12345)
        lab.socket.socket.side_effect = [route, new]
        route.__enter__.return_value = route
        new.__enter__.return_value = new

        def launch(command, **kwargs):
            nonlocal barrier, port, stale
            self.assertEqual(command[0], 'launcher')
            local, value, address, nonce = command[5:]
            self.assertEqual((local, address), (source, target))
            port = int(value)
            stale = nonce.encode() + first.encode()
            barrier = self.folder / nonce.encode().hex()
            self.assertFalse(barrier.exists())
            new.bind.assert_not_called()
            with patch.object(lab.socket, 'socket') as opened, patch.object(sys, 'argv', command[4:]), \
                    patch('sys.stdout', io.TextIOWrapper(io.BytesIO())) as output:
                old = opened.return_value.__enter__.return_value
                old.recv.return_value = b'ready:' + stale
                exec(command[4], {})
                old.bind.assert_called_once_with((source, port))
                old.connect.assert_called_once_with((target, 8080))
                old.send.assert_called_once_with(nonce.encode())
                old.setsockopt.assert_not_called()
                return Mock(stdout=output.buffer.getvalue() if fault != 'initial' else stale)

        def acknowledge(check):
            new.bind.assert_called_once_with((source, port))
            new.connect.assert_called_once_with((target, 8080))
            new.setsockopt.assert_not_called()
            new.send.assert_not_called()
            new.recv.assert_not_called()
            self.assertTrue(barrier.is_file())
            self.assertFalse(check())
            barrier.with_suffix('.sent').touch()
            self.assertTrue(check())

        def receive(size):
            if new.recv.call_count == 2:
                packet = new.send.call_args.args[0]
                return packet + (first if fault == 'route' else second).encode()
            if new.recv.call_count == 1:
                new.send.assert_not_called()
            if fault == new.recv.call_count:
                return stale
            raise TimeoutError

        barrier = port = stale = None
        new.recv.side_effect = receive
        lab.subprocess.run.side_effect = launch
        with patch.object(lab, 'wait_for', side_effect=acknowledge) as wait, patch('sys.stdout'):
            lab.check_udp_delayed(self.folder, 'launcher', target, direct, selected=selected)
        wait.assert_called_once()
        self.assertEqual(new.recv.call_count, 3)
        return port

    def test_matrix(self):
        self.assertEqual(len({self.exercise(selected, v6) for selected in (False, True) for v6 in (False, True)}), 4)

    def test_stale_before_and_after_fresh_echo(self):
        for index in (1, 3):
            with self.assertRaisesRegex(AssertionError, 'unexpected datagram'):
                self.exercise(fault=index)

    def test_wrong_initial_and_fresh_echo(self):
        for fault in ('initial', 'route'):
            with self.assertRaisesRegex(AssertionError, 'wrong .* echo'):
                self.exercise(fault=fault)


if __name__ == '__main__':
    unittest.main()
