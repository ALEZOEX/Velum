"""Offline checks for the signed Camera2 probe. No ADB, emulator or camera."""
from argparse import Namespace
import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, call, patch
from xml.etree.ElementTree import Element


spec = importlib.util.spec_from_file_location(
    'signed_camera', Path(__file__).resolve().parents[1] / 'test-android-signed-camera.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


def node(label, **attrs):
    return Element('node', {'content-desc': label, 'enabled': 'true', 'bounds': '[10,40][30,60]', **attrs})


class CameraTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No network')))
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.dict(os.environ, ANDROID_AVD_HOME=str(self.tmp)))

    def test_frame_uses_only_fixed_stdin_and_never_replaces_files(self):
        target = self.tmp / 'qr.png'
        png = b'\x89PNG\r\n\x1a\nfixture'
        with patch.object(lab.subprocess, 'run', return_value=Namespace(stdout=png)) as run:
            lab.frame(target)
            self.assertEqual(run.call_args.kwargs['input'], lab.PAYLOAD.encode())
            self.assertNotIn(lab.USER, str(run.call_args.args))
            self.assertNotIn(lab.PASSWORD, str(run.call_args.args))
            target.write_bytes(b'original')
            with self.assertRaises(FileExistsError):
                lab.frame(target)
            self.assertEqual(target.read_bytes(), b'original')

    def test_only_synthetic_camera_and_hidden_devices(self):
        config = self.tmp / 'VelumLab.avd/hardware-qemu.ini'
        config.parent.mkdir()
        for front, back in [('webcam0', 'virtualscene'), ('none', 'webcam0'),
                            ('none', 'none'), ('none', 'imagefile:relative')]:
            config.write_text(f'hw.camera.front = {front}\nhw.camera.back = {back}\n')
            with self.assertRaises(Failure):
                lab.cameras(self.tmp, self.tmp)
        frame = self.tmp / 'frame.png'
        config.write_text(f'hw.camera.back = imagefile:{frame}\nhw.camera.front = none\n')
        self.enterContext(patch.object(lab, 'expected_frame', return_value=b'good'))
        frame.write_bytes(b'fake')
        with self.assertRaises(Failure):
            lab.cameras(self.tmp, self.tmp)
        frame.write_bytes(b'good')
        lab.cameras(self.tmp, self.tmp)
        (self.tmp / 'video0').symlink_to('/dev/null')
        lab.cameras(self.tmp, self.tmp)
        (self.tmp / 'video1').touch()
        with self.assertRaises(Failure):
            lab.cameras(self.tmp, self.tmp)

    def test_credential_on_unrelated_control_or_log_fails_without_echo(self):
        for marker in (lab.USER, lab.PASSWORD.upper()):
            nodes = [node(lab.NAME), node('other', text=marker)]
            with patch.dict(lab.SUB, app_screens=lambda **kwargs: [nodes]):
                with self.assertRaises(Failure) as err:
                    lab.screen(lab.NAME)
                self.assertNotIn(marker, str(err.exception))
            with patch.object(lab, 'shell', side_effect=[b'package:app.velum uid:10123', marker.encode()]) as shell:
                with self.assertRaises(Failure) as err:
                    lab.logs()
                self.assertNotIn(marker, str(err.exception))
                self.assertIn('--uid=10123', shell.call_args.args[0])

    def test_denial_requires_error_and_unique_target(self):
        row = [node(lab.SCAN), node(lab.FILE)]
        with patch.object(lab, 'shell') as shell:
            with patch.dict(lab.SUB, app_screens=lambda **kwargs: [row, row + [node(lab.ERROR)]]):
                self.assertIs(lab.screen(lab.SCAN, lab.FILE, lab.ERROR), row[0])
                shell.assert_called_once_with('input swipe 20 50 20 25 400')
            with patch.dict(lab.SUB, app_screens=lambda **kwargs: [row]):
                with self.assertRaises(Failure):
                    lab.screen(lab.SCAN, lab.FILE, lab.ERROR)
            with patch.dict(lab.SUB, app_screens=lambda **kwargs: [row * 2]):
                with self.assertRaises(Failure):
                    lab.screen(lab.SCAN, lab.FILE)

    def test_wrong_system_action_never_tapped(self):
        wait = Mock(return_value=node('Only this time'))
        with patch.dict(lab.LAB, wait_ui=wait), patch.object(lab, 'tap') as tap:
            with self.assertRaises(Failure):
                lab.consent(True)
            tap.assert_not_called()
            self.assertEqual(wait.call_args.kwargs['package'], 'com.android.permissioncontroller')
            self.assertEqual(wait.call_args.kwargs['resource'], ':id/permission_allow_foreground_only_button')

    def test_permission_requires_exact_state(self):
        for output in (b'', b'android.permission.CAMERA: granted=false',
                       b'android.permission.CAMERA: granted=true\n' * 2):
            with patch.object(lab, 'shell', return_value=output), self.assertRaises(Failure):
                lab.permission(True)

    def test_guard_import_and_restart_order(self):
        args = Namespace(disposable=False, apk=Path('candidate.apk'), preview=9)
        events = Mock()
        events.candidate.return_value = (args.apk, 19008)
        events.shell.return_value = b''
        events.screen.side_effect = lambda label, *args, **kwargs: label
        self.enterContext(patch.dict(lab.PREP, guard=events.guard))
        self.enterContext(patch.dict(lab.GEO, candidate=events.candidate))
        self.enterContext(patch.dict(lab.UPGRADE, install=events.install, guard=events.check))
        self.enterContext(patch('builtins.print'))
        for name in ('screen', 'tap', 'shell', 'permission', 'logs', 'cameras', 'consent'):
            self.enterContext(patch.object(lab, name, getattr(events, name)))
        with self.assertRaises(Failure):
            lab.run(args)
        self.assertEqual(events.mock_calls, [])
        args.disposable = True
        lab.run(args)
        timeline = iter(events.mock_calls)
        for expected in [
            call.guard(disposable_local=True), call.cameras(self.tmp, Path('/dev')),
            call.candidate(args), call.install(args.apk, 19008, replace=False),
            call.tap('Добавить сервер или подписку'), call.screen(lab.SCAN, lab.FILE),
            call.permission(False), call.tap(lab.SCAN), call.consent(False),
            call.screen(lab.SCAN, lab.FILE, lab.ERROR), call.permission(False),
            call.tap(lab.SCAN), call.consent(True), call.tap('Отмена'), call.permission(True),
            call.shell('input keyevent BACK'),
            call.screen('Сканировать QR-код', 'Добавить сервер', 'Вставить ссылку', 'Добавить сервер или подписку'),
            call.permission(True), call.tap('Сканировать QR-код'),
            call.screen('Отмена', 'Добавить сервер?', lab.PREVIEW, 'Добавить', timeout=90),
            call.tap('Отмена'), call.permission(True), call.screen(lab.SCAN, lab.FILE),
            call.shell('input keyevent BACK'), call.tap('Добавить сервер или подписку'), call.tap(lab.SCAN),
            call.screen('Добавить', 'Добавить сервер?', lab.PREVIEW, 'Отмена', timeout=90),
            call.tap('Добавить'), call.screen(lab.NAME, 'Подключить VPN', timeout=60),
            call.check(installed=True), call.logs(), call.shell('am force-stop app.velum'),
            call.shell('pidof app.velum || true'), call.shell(lab.START, timeout=45),
            call.screen(lab.NAME, 'Подключить VPN', timeout=90), call.logs(), call.check(installed=True),
        ]:
            self.assertIn(expected, timeline)
        self.assertEqual(events.consent.call_count, 2)
        taps = [item.args[0] for item in events.tap.call_args_list]
        self.assertEqual(taps, [
            'Добавить сервер или подписку', lab.SCAN, lab.SCAN, 'Отмена',
            'Сканировать QR-код', 'Отмена', 'Добавить сервер или подписку', lab.SCAN, 'Добавить',
        ])

        events.reset_mock()
        args.preview = 8
        events.candidate.return_value = (args.apk, 19007)
        lab.run(args)
        self.assertNotIn(call(lab.HOME_QR), events.tap.call_args_list)
        self.assertEqual(events.consent.call_args_list, [call(False), call(True)])


if __name__ == '__main__':
    unittest.main()
