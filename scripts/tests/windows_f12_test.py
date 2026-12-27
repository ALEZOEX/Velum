"""Offline F12 checkpoints with synthetic packages and Win32 doubles."""
import contextlib
import hashlib
import importlib.util
import io
import json
from pathlib import Path, PureWindowsPath
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch
import zipfile


spec = importlib.util.spec_from_file_location('f12', Path(__file__).parents[1] / 'verify-windows-f12.py')
f12 = importlib.util.module_from_spec(spec)
spec.loader.exec_module(f12)


class PackageTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name) / 'Пакет 1'
        self.archive = self.folder.with_suffix('.zip')
        self.root = Path(temp.name) / 'Service'
        with zipfile.ZipFile(self.archive, 'w', compression=zipfile.ZIP_DEFLATED) as package:
            for name in sorted(f12.REQUIRED | {'data/flutter_assets/AssetManifest.bin'}):
                path = self.folder / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(name.encode())
                package.write(path, name)
        self.expected = hashlib.sha256(self.archive.read_bytes()).hexdigest()

    def verify(self):
        return f12.verify_package(self.archive, self.folder, self.expected)

    def test_hash_before_archive_parsing(self):
        self.archive.write_bytes(b'wrong artifact')
        with self.assertRaisesRegex(f12.Refused, 'archive-hash'):
            self.verify()

    def test_extra_missing_and_changed_payload(self):
        extra = self.folder / 'side-load.dll'
        extra.touch()
        with self.assertRaisesRegex(f12.Refused, 'unpacked-layout'):
            self.verify()
        extra.unlink()
        asset = self.folder / 'data/app.so'
        asset.write_bytes(b'x' * asset.stat().st_size)
        with self.assertRaisesRegex(f12.Refused, 'unpacked-hash'):
            self.verify()
        asset.unlink()
        with self.assertRaisesRegex(f12.Refused, 'unpacked-layout'):
            self.verify()

    def test_hardlink_rejected(self):
        (self.folder.parent / 'alias').hardlink_to(self.folder / 'velum.exe')
        with self.assertRaisesRegex(f12.Refused, 'single-file'):
            self.verify()

    def test_clean_and_retained_are_distinct(self):
        hashes = self.verify()
        self.assertEqual(f12.checkpoint('clean', self.root, hashes, False), 'absent')
        self.root.mkdir()
        (self.root / 'token').touch()
        with self.assertRaisesRegex(f12.Refused, 'unexpected-service-tree'):
            f12.checkpoint('clean', self.root, hashes, False)
        with patch.object(f12, 'token_access', return_value=True), patch.object(Path, 'open',
                side_effect=AssertionError('unexpected content read')):
            self.assertEqual(f12.checkpoint('retained', self.root, hashes, False), 'read-open')
            (self.root / 'bin').mkdir()
            with self.assertRaisesRegex(f12.Refused, 'unexpected-service-tree'):
                f12.checkpoint('retained', self.root, hashes, False)

    @patch.object(f12, 'verify_registration')
    @patch.object(f12, 'token_access', return_value=True)
    def test_installed_images_and_other_account(self, access, registration):
        hashes = self.verify()
        (self.root / 'bin').mkdir(parents=True)
        (self.root / 'token').touch()
        for name in f12.ENGINES:
            (self.root / 'bin' / name).write_bytes((self.folder / 'bin' / name).read_bytes())
        self.assertEqual(f12.checkpoint('installed', self.root, hashes, True), 'read-open')
        registration.assert_called_once_with(self.root)
        (self.root / 'bin/velumd.exe').write_bytes(b'stale')
        with self.assertRaisesRegex(f12.Refused, 'installed-hash'):
            f12.checkpoint('installed', self.root, hashes, True)
        with self.assertRaisesRegex(f12.Refused, 'foreign-token-readable'):
            f12.checkpoint('denied', self.root, hashes, True)
        access.return_value = False
        self.assertEqual(f12.checkpoint('denied', self.root, hashes, True), 'denied')
        with self.assertRaisesRegex(f12.Refused, 'token-read-denied'):
            f12.checkpoint('installed', self.root, hashes, True)
        with self.assertRaisesRegex(f12.Refused, 'unexpected-service'):
            f12.checkpoint('denied', self.root, hashes, False)


class WindowsTest(unittest.TestCase):
    def test_refuse_nonlocal_or_ambiguous_path_before_inspection(self):
        kernel = Mock()
        kernel.GetDriveTypeW.return_value = 4
        for path in (r'\\server\share\file', r'Z:\folder', r'D:\file:stream',
                     r'D:\folder\..\file', r'..\file'):
            with self.assertRaisesRegex(f12.Refused, 'expected-local'):
                f12.local_path(PureWindowsPath(path), kernel)
        kernel.GetDriveTypeW.assert_called_once_with('Z:\\')

    def test_untrusted_environment_and_elevated_shell_stop_before_package(self):
        version = SimpleNamespace(product_type=3, build=26100)
        api = Mock()

        def elevation(token, info, result, size, written):
            result._obj.value = 1
            return True

        api.GetTokenInformation.side_effect = elevation
        with patch.object(f12.sys, 'platform', 'win32'), \
                patch.object(f12.sys, 'getwindowsversion', create=True, return_value=version), \
                patch.object(f12.ct, 'WinDLL', create=True, return_value=api), \
                patch.object(f12, 'verify_package') as verify:
            with self.assertRaisesRegex(f12.Refused, 'windows-11-client'):
                f12.run('clean', '', '', '')
            version.product_type = 1
            with self.assertRaisesRegex(f12.Refused, 'unelevated-shell'):
                f12.run('clean', '', '', '')
            verify.assert_not_called()

    def test_foreign_token_open_only_accepts_access_denied(self):
        api = Mock()
        api.CreateFileW.return_value = -1
        with patch.object(f12.ct, 'WinDLL', create=True, return_value=api), \
                patch.object(f12.ct, 'get_last_error', create=True, return_value=5) as error:
            self.assertFalse(f12.token_access('fixture'))
            api.CreateFileW.assert_called_once_with('fixture', 1, 7, None, 3, 0x00200000, None)
            for error.return_value in (2, 3, 32):
                with self.assertRaisesRegex(f12.Refused, 'token-unavailable'):
                    f12.token_access('fixture')
            api.CreateFileW.return_value = 7
            self.assertTrue(f12.token_access('fixture'))
            api.CloseHandle.assert_called_once()
            api.ReadFile.assert_not_called()

    def test_scm_status_and_handle_cleanup(self):
        api = Mock()
        api.OpenSCManagerW.return_value = 1
        api.OpenServiceW.return_value = None
        with patch.object(f12.ct, 'get_last_error', create=True, return_value=1060) as error:
            self.assertFalse(f12.service_running(api))
            error.return_value = 5
            with self.assertRaisesRegex(f12.Refused, 'service-unavailable'):
                f12.service_running(api)
        api.OpenServiceW.return_value = 2

        def query(handle, status):
            status[0], status[1] = 0x10, state
            return True

        api.QueryServiceStatus.side_effect = query
        state = 4
        self.assertTrue(f12.service_running(api))
        state = 1
        with self.assertRaisesRegex(f12.Refused, 'expected-running'):
            f12.service_running(api)
        self.assertEqual([call.args[0].value for call in api.CloseServiceHandle.call_args_list],
                         [1, 1, 2, 1, 2, 1])

    def test_gui_registration(self):
        registry = Mock()
        registry.OpenKey.return_value = contextlib.nullcontext()
        values = dict(ObjectName='LocalSystem', Start=2, DelayedAutoStart=1, ImagePath=(
            r'"D:\Service Data\Velum\bin\velumd.exe" --service run --core '
            r'"D:\Service Data\Velum\bin\sing-box.exe" --token-file '
            r'"D:\Service Data\Velum\token" --tun --xray "D:\Service Data\Velum\bin\xray.exe"'))
        registry.QueryValueEx.side_effect = lambda key, field: (values[field], 0)
        root = PureWindowsPath(r'D:\Service Data\Velum')
        with patch.dict(sys.modules, winreg=registry):
            f12.verify_registration(root)
            for field in values:
                with patch.dict(values, {field: 'unexpected'}), self.assertRaisesRegex(
                        f12.Refused, 'registration-' + field):
                    f12.verify_registration(root)

    def test_no_paths_or_os_error_text_in_report(self):
        output = io.StringIO()
        with patch.object(f12, 'run', side_effect=PermissionError('private user')), \
                contextlib.redirect_stdout(output):
            self.assertEqual(f12.main(['clean', 'private zip', 'private folder', 'a' * 64]), 1)
        self.assertEqual(json.loads(output.getvalue()), {'error': 'checkpoint-unavailable'})


if __name__ == '__main__':
    unittest.main()
