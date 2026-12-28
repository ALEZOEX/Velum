"""Offline Windows probe regressions. No processes, files or sockets are opened."""
from contextlib import nullcontext
from pathlib import Path
import sys
import unittest
from unittest.mock import MagicMock, Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_runtime as runtime


class WintunShutdownTest(unittest.TestCase):
    def test_crash_after_final_liveness_check_is_not_clean_shutdown(self):
        for probe in (runtime.wintun_http, runtime.wintun_datagrams):
            with self.subTest(probe=probe.__name__):
                self.check_crash(probe)

    def check_crash(self, probe):
        child = Mock(pid=101, returncode=None)

        def poll():
            # The last in-probe poll succeeds. The cleanup poll observes a crash.
            if child.poll.call_count > 1:
                child.returncode = 1
            return child.returncode

        child.poll.side_effect = poll
        checks = []
        with patch.object(runtime, 'ctypes'), patch.object(runtime, 'subprocess') as commands, \
                patch.object(runtime, 'fixture', return_value=nullcontext((41001, b'nonce'))), \
                patch.object(runtime, 'powershell', return_value=[runtime.LOCAL]), \
                patch.object(runtime, 'wait_for_adapter', return_value=17), \
                patch.object(runtime, 'snapshot', return_value={'dns': ['17|2|']}), \
                patch.object(runtime, 'check_active', return_value=17), \
                patch.object(runtime, 'socket') as sockets, patch.object(runtime, 'http'), \
                patch.object(runtime, 'request_probe'), patch.object(runtime, 'datagram_exchange'):
            commands.Popen.return_value = child
            sockets.socket.return_value.__enter__.return_value.getsockname.return_value = ('127.0.0.1', 41002)
            with self.assertRaises(RuntimeError):
                probe('core', MagicMock(), {}, checks)
        self.assertEqual(child.returncode, 1)
        child.send_signal.assert_not_called()
        self.assertFalse(any('clean' in item for item in checks), checks)


if __name__ == '__main__':
    unittest.main()
