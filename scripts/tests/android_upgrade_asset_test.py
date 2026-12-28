"""Signed APK staging must not accept arbitrary paths, tags or binaries."""
import hashlib
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
fetch = runpy.run_path(str(ROOT / 'scripts/android-upgrade-asset.py'))['fetch']
SHA = hashlib.sha256(b'candidate').hexdigest()


class UpgradeAssetTests(unittest.TestCase):
    def setUp(self):
        self.out = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'out'
        self.command = self.enterContext(patch('subprocess.run', side_effect=self.respond))
        self.enterContext(patch('builtins.print'))

    @staticmethod
    def respond(command, *, stdout, **kwargs):
        stdout.write(b'candidate' if command[0] == 'gh' else b'old')

    def test_request_pins_repo_and_downloads_previous_without_credentials(self):
        fetch(self.out, f'9:123:{SHA}', 'unit')
        current, previous = self.command.call_args_list
        self.assertEqual(current.args[0][-1], 'repos/ALEZOEX/Velum/releases/assets/123')
        self.assertEqual(current.kwargs['env']['GH_TOKEN'], 'unit')
        self.assertNotIn('unit', current.args[0])
        self.assertNotIn('GH_TOKEN', previous.kwargs['env'])
        self.assertEqual(previous.args[0][-1], 'https://github.com/ALEZOEX/Velum/releases/download/'
                         'android-v0.1.0-alpha.6-preview.8/velum-android-x86_64-alpha.6-preview.8.apk')
        self.assertEqual((self.out / 'preview').read_text(), '9')
        self.assertEqual((self.out / 'candidate.apk').read_bytes(), b'candidate')
        with self.assertRaises(FileExistsError):
            fetch(self.out, f'9:123:{SHA}', 'unit')
        self.assertEqual(self.command.call_count, 2)

    def test_bad_values_do_not_start_downloads(self):
        for value in ('', f'9:../fake:{SHA}', f'999:1:{SHA}', f'7:1:{SHA}', f'9:0:{SHA}',
                      f'9:1:{SHA}\n', f'9:1:{SHA[:-1]}', f'9:1:{SHA.upper()}'):
            with self.subTest(value=value), self.assertRaises(ValueError):
                fetch(self.out, value, 'unit')
        self.command.assert_not_called()
        self.assertFalse(self.out.exists())

    def test_digest_mismatch_and_unavailable_draft_never_mark_ready(self):
        with self.assertRaisesRegex(ValueError, 'SHA-256'):
            fetch(self.out, '9:123:' + '0' * 64, 'unit')
        self.assertFalse((self.out / 'preview').exists())
        self.command.side_effect = subprocess.CalledProcessError(1, ['gh'])
        other = self.out / 'second'
        with self.assertRaises(subprocess.CalledProcessError):
            fetch(other, f'9:123:{SHA}', 'unit')
        self.assertFalse((other / 'preview').exists())
        self.assertEqual(self.command.call_count, 2)

    def test_archive_only_runs_official_signed_pair(self):
        source = (ROOT / 'scripts/test-android-archive-ci.sh').read_text()
        self.assertIn('test-android-signed-refresh.py --disposable --migration --official', source)
        self.assertNotIn('GH_TOKEN', source)


if __name__ == '__main__':
    unittest.main()
