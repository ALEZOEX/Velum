"""Offline recovery observer checks. No system settings or emulator access."""
import importlib.util
import unittest
from contextlib import redirect_stdout
from io import StringIO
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


if __name__ == '__main__':
    unittest.main()
