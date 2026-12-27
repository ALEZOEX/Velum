"""Offline checks for the disposable Android private screen lab."""
from argparse import Namespace
import importlib.util
import json
from pathlib import Path
import struct
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'private_screen_lab', Path(__file__).resolve().parents[1] / 'test-android-private-screen.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
APP = b'Window{cafe u0 app.velum/app.velum.MainActivity}'
HOME = b'Window{abc u0 com.android.launcher3/com.android.launcher3.uioverrides.QuickstepLauncher}'


def dump(secure=False, focus=APP):
    return (b'  mCurrentFocus=' + focus + b'\n  Window #3 ' + APP + b':\n'
            b'    mAttrs={(0,0)(fillxfill) ty=BASE_APPLICATION\n'
            b'      fl=LAYOUT_IN_SCREEN' + (b' SECURE' if secure else b'') +
            b' HARDWARE_ACCELERATED\n      pfl=SECURE}\n'
            b'  Window #2 ' + HOME + b':\n    mAttrs={(0,0)\n      fl=SECURE}\n')


def capture(black=True):
    header = struct.pack('<4I', 320, 480, 1, 0)
    # Opaque black app and white system bars. One nonzero channel in the
    # interior is enough to invalidate a supposedly redacted capture.
    data = bytearray(header + b'\xff' * (4 * 320 * 60) + b'\0\0\0\xff' * (320 * 360)
                     + b'\xff' * (4 * 320 * 60))
    if not black:
        data[16 + 4 * 320 * 240 + 2] = 1
    return bytes(data)


class PrivateScreenTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.log = self.enterContext(patch('builtins.print'))
        self.shell = self.enterContext(patch.object(lab, 'shell'))
        self.adb = Mock()
        self.enterContext(patch.dict(lab.LAB, adb=self.adb))

    def test_requires_disposable_before_any_input(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(Namespace(disposable=False))
        self.shell.assert_not_called()
        self.adb.assert_not_called()

    def test_uses_debug_upgrade_guard_without_replacement(self):
        apk = Path(__file__).resolve()
        install, guard = Mock(), Mock()
        with patch.dict(lab.UPGRADE, version=lambda path: 42, install=install, guard=guard), \
                patch.object(lab, 'exercise') as exercise:
            lab.run(Namespace(disposable=True, apk=apk, software_rendering=False, background=True))
        install.assert_called_once_with(apk, 42, replace=False)
        guard.assert_called_once_with(installed=True)
        seed, launch = self.shell.call_args_list
        self.assertIn('set -C', seed.args[0])
        self.assertEqual(json.loads(seed.kwargs['data'])['profiles'], [lab.PROFILE])
        self.assertEqual(launch, call(lab.START, timeout=45))
        exercise.assert_called_once_with(True)

    def test_only_app_public_flags_count(self):
        self.assertFalse(lab.secure_flag(dump()))
        self.assertTrue(lab.secure_flag(dump(True)))
        self.assertTrue(lab.secure_flag(dump(True, HOME), background=True))
        self.assertFalse(lab.secure_flag(dump(True).replace(b' SECURE ', b' INSECURE ')))

    def test_refuses_wrong_focus_missing_or_duplicate_evidence(self):
        for data in (dump(True, HOME), dump(True, APP.replace(b'cafe', b'beef')),
                     dump() + dump(), dump().replace(b'fl=', b'unknown='),
                     dump().replace(b'LAYOUT_IN_SCREEN', b'0x00002000'),
                     dump().replace(APP, APP.replace(b'u0', b'u1'))):
            with self.subTest(), self.assertRaises(Failure):
                lab.secure_flag(data)
        with self.assertRaises(Failure):
            lab.secure_flag(dump(True), background=True)

    def test_black_interior_excludes_system_bars_and_alpha(self):
        self.assertTrue(lab.black_interior(capture()))
        self.assertFalse(lab.black_interior(capture(False)))
        for data in (b'', capture()[:-1], capture() + b'x',
                     struct.pack('<4I', 320, 480, 3, 0) + capture()[16:]):
            with self.assertRaises(Failure):
                lab.black_interior(data)

    def test_flag_and_capture_must_agree_without_logging_raw_data(self):
        for secure in (True, False):
            self.shell.return_value = dump(secure)
            self.adb.return_value = capture(secure)
            lab.check('test', secure)
            self.adb.assert_called_with('exec-out', 'screencap', timeout=30)
            self.adb.return_value = capture(not secure)
            with self.assertRaisesRegex(Failure, 'redaction'):
                lab.check('test', secure)
        self.shell.side_effect = [dump(True), dump(False)]
        self.adb.return_value = capture(True)
        with self.assertRaisesRegex(Failure, 'FLAG_SECURE'):
            lab.check('test', True)
        self.assertNotIn('Window{', str(self.log.call_args_list))
        self.assertNotIn('\\x', str(self.log.call_args_list))

    def test_home_must_retain_secure_window(self):
        self.shell.side_effect = [b'', dump(False, HOME)]
        with self.assertRaisesRegex(Failure, 'background'):
            lab.background_qr()
        self.adb.assert_not_called()

    def test_require_protection_only_during_sensitive_views(self):
        with patch.object(lab, 'ui'), patch.object(lab, 'tap'), \
                patch.object(lab, 'screen') as screen, patch.object(lab, 'check') as check:
            self.shell.side_effect = [b'', dump(True, HOME), b'']
            lab.exercise(True)
        self.assertEqual(self.shell.call_args_list, [
            call('input keyevent HOME'), call('dumpsys window'), call(lab.START, timeout=45)])
        self.assertIn(call('Показать', lab.PROMPT, 'Отмена', absent=(lab.QR, 'Закрыть')),
                      screen.call_args_list)
        self.assertEqual([entry.args for entry in check.call_args_list], [
            ('home', False), ('import', True), ('import dismissed', False),
            ('QR consent', False), ('QR declined', False), ('QR consent', False),
            ('QR visible', True), ('QR consent after resume', False),
            ('QR revealed again', True), ('QR closed', False)])


if __name__ == '__main__':
    unittest.main()
