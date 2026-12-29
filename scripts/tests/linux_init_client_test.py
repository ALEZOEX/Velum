"""Exercise the bundle entry point with disposable homes only."""
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest


@unittest.skipUnless(sys.platform == 'linux' and os.getuid() != 0, 'requires ordinary Linux user')
class ClientInit(unittest.TestCase):
    def setUp(self):
        tree = tempfile.TemporaryDirectory(dir='/tmp')
        self.addCleanup(tree.cleanup)
        self.root = Path(tree.name)
        self.home = self.root / 'home'
        self.home.mkdir()
        self.folder = self.home / '.config' / 'velum'
        self.token = self.folder / 'token'

    def invoke(self, success=False):
        script = Path(__file__).resolve().parents[1] / 'init-client.py'
        result = subprocess.run([sys.executable, '-I', script], cwd=self.root,
                                env={'HOME': str(self.home)}, capture_output=True, timeout=5)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertNotIn(b'Z' * 32, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def test_create_and_upgrade(self):
        output = self.invoke(True)
        self.assertRegex(self.token.read_bytes(), rb'^[0-9a-f]{64}\n$')
        self.assertNotIn(self.token.read_bytes().strip(), output)
        self.token.write_bytes(b'Z' * 32)
        inode = self.token.stat().st_ino
        self.folder.chmod(0o755)
        self.token.chmod(0o644)
        self.invoke(True)
        self.assertEqual(self.token.stat().st_ino, inode)
        self.assertEqual(self.token.read_bytes(), b'Z' * 32)
        self.assertEqual(stat.S_IMODE(self.folder.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(self.token.stat().st_mode), 0o600)

    def test_directory_links(self):
        target = self.root / 'outside'
        target.mkdir()
        target.chmod(0o755)
        self.home.rmdir()
        for path in (self.home, self.home / '.config', self.folder):
            path.symlink_to(target)
            self.invoke()
            self.assertEqual(list(target.iterdir()), [])
            self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o755)
            path.unlink()
            path.mkdir()

    def test_token_links_and_fifo(self):
        self.folder.mkdir(parents=True)
        target = self.root / 'outside'
        target.write_bytes(b'Z' * 32)
        target.chmod(0o644)
        self.token.symlink_to(target)
        self.invoke()
        self.token.unlink()
        os.link(target, self.token)
        self.invoke()
        self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o644)
        self.assertEqual(target.read_bytes(), b'Z' * 32)
        self.token.unlink()
        os.mkfifo(self.token)
        self.invoke()
        self.assertTrue(self.token.is_fifo())

    def test_invalid_data_and_writable_parent(self):
        self.folder.mkdir(parents=True)
        self.token.write_bytes(b'Z' * 64)
        self.token.chmod(0o666)
        self.invoke()
        self.assertEqual(self.token.read_bytes(), b'Z' * 64)
        self.assertEqual(stat.S_IMODE(self.token.stat().st_mode), 0o666)
        self.token.chmod(0o600)
        self.token.write_bytes(b'Z' * 258)
        self.invoke()
        self.assertEqual(self.token.read_bytes(), b'Z' * 258)
        self.token.unlink()
        self.folder.parent.chmod(0o777)
        self.invoke()
        self.assertFalse(self.token.exists())


if __name__ == '__main__':
    unittest.main()
