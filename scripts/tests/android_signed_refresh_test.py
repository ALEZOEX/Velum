"""Offline checks for the in-place signed Android preview upgrade."""
from argparse import Namespace
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, call, patch
import xml.etree.ElementTree as ET
import zipfile


spec = importlib.util.spec_from_file_location(
    'refresh', Path(__file__).resolve().parents[1] / 'test-android-signed-refresh.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
CERT = b'Signer #1 certificate SHA-256 digest: ' + b'ab' * 32 + b'\n'
OLD = (b"package: name='app.velum' versionCode='19000' versionName='0.1.0-alpha.6-preview.1'\n"
       b"native-code: 'x86_64'\n")
NEW = OLD.replace(b'19000', b'19001').replace(b'preview.1', b'preview.2')
NEXT = NEW.replace(b'19001', b'19002').replace(b'preview.2', b'preview.3')
FOURTH = NEXT.replace(b'19002', b'19003').replace(b'preview.3', b'preview.4')
FIFTH = FOURTH.replace(b'19003', b'19004').replace(b'preview.4', b'preview.5')
SIXTH = FIFTH.replace(b'19004', b'19005').replace(b'preview.5', b'preview.6')
SEVENTH = SIXTH.replace(b'19005', b'19006').replace(b'preview.6', b'preview.7')
EIGHTH = SEVENTH.replace(b'19006', b'19007').replace(b'preview.7', b'preview.8')
NINTH = EIGHTH.replace(b'19007', b'19008').replace(b'preview.8', b'preview.9')


class SignedRefreshTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch.dict('os.environ', ANDROID_HOME='/sdk'))
        self.enterContext(patch('builtins.print'))
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.args = Namespace(disposable=True, preview=None, migration=False, official=False,
                              previous=root / 'old.apk', apk=root / 'new.apk')
        for path in (self.args.previous, self.args.apk):
            with zipfile.ZipFile(path, 'w') as archive:
                archive.writestr('AndroidManifest.xml', b'manifest')
                archive.writestr('classes.dex', b'dex')
                for name in ('libapp.so', 'libflutter.so', 'libvelum.so'):
                    header = b'\x7fELF\x02\x01\x01'.ljust(16, b'\0') + b'\x03\x00\x3e\x00'
                    archive.writestr('lib/x86_64/' + name, header.ljust(64, b'\0'))
        self.tools = self.enterContext(patch('subprocess.check_output', side_effect=[OLD, CERT, NEW, CERT]))
        self.events = e = Mock()
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.guard, launch=e.launch))
        self.enterContext(patch.dict(lab.SUB, import_file=e.import_file))
        for scope in (vars(lab), lab.SIGNED['choose'].__globals__):
            self.enterContext(patch.dict(scope, ui=e.ui, shell=e.shell, tap=e.tap, control=e.control))

    def test_preview_cli_pins_adjacent_releases(self):
        parser = lab.refresh_parser()
        base = ['--disposable', '--previous', str(self.args.previous), '--apk', str(self.args.apk)]
        pairs = [
            ([], OLD, NEW, 19000),
            (['--preview', '3'], NEW, NEXT, 19001),
            (['--preview', '4'], NEXT, FOURTH, 19002),
            (['--preview', '5'], FOURTH, FIFTH, 19003),
            (['--preview', '6'], FIFTH, SIXTH, 19004),
            (['--preview', '7'], SIXTH, SEVENTH, 19005),
            (['--preview', '8'], SEVENTH, EIGHTH, 19006),
            (['--preview', '9'], EIGHTH, NINTH, 19007),
        ]
        for flags, previous, current, code in pairs:
            args = parser.parse_args(base + flags)
            for before, after in [(OLD, NEXT), (OLD, NEW), (NEW, NEXT), (NEW, FOURTH), (NEXT, FOURTH),
                                  (NEXT, FIFTH), (FOURTH, FIFTH), (FOURTH, SIXTH), (FIFTH, SIXTH),
                                  (FIFTH, SEVENTH), (SIXTH, SEVENTH), (SEVENTH, EIGHTH),
                                  (EIGHTH, NINTH), (SEVENTH, NINTH), (NINTH, EIGHTH),
                                  (previous.replace(str(code).encode(), b'24000'), current),
                                  (previous, current.replace(str(code + 1).encode(), b'24000'))]:
                self.tools.side_effect = [before, CERT, after, CERT]
                self.events.reset_mock()
                with self.subTest(flags=flags, before=before, after=after):
                    if (before, after) == (previous, current):
                        lab.run(args)
                        self.assertEqual(self.events.install.call_args_list, [
                            call(args.previous, code, replace=False), call(args.apk, code + 1, replace=True)])
                    else:
                        with self.assertRaises(Failure):
                            lab.run(args)
                        self.events.install.assert_not_called()

    def test_migration_requires_at_least_eight_before_commands(self):
        self.args.migration = True
        self.args.preview = 7
        with self.assertRaisesRegex(Failure, 'preview 8'):
            lab.run(self.args)
        self.tools.assert_not_called()
        self.events.install.assert_not_called()

    def test_preview_eight_rejects_other_split_or_signer_before_install(self):
        self.args.preview = 8
        for reports in (
            [SEVENTH.replace(b'19006', b'17006'), CERT, EIGHTH, CERT],
            [SEVENTH, CERT, EIGHTH.replace(b'19007', b'17007'), CERT],
            [SEVENTH, CERT, EIGHTH, CERT.replace(b'ab', b'cd')],
            [SEVENTH, CERT, EIGHTH, CERT + CERT.replace(b'#1', b'#2')],
        ):
            self.tools.side_effect = reports
            with self.subTest(reports=reports), self.assertRaises(Failure):
                lab.run(self.args)
            self.events.install.assert_not_called()

    def test_favorite_waits_for_unobstructed_servers_tab(self):
        def node(label):
            return ET.Element('node', {'content-desc': label})

        home = [node(lab.LAST), node('Подключить VPN')]
        covered, clear = node('Серверы'), node('Серверы')
        summary = node('Импортировано 5 из 5. Пропущено дублей 0.')
        menu = node('Действия с сервером')
        screens = Mock(return_value=iter([
            home + [covered, summary], home + [clear],
            [node('Extra5\nSNI · extra5.invalid'), node('Профилей 1 из 193  ·  TCP-адресов 1'), menu],
        ]))
        e = self.events
        with patch.dict(lab.MANAGEMENT['X'], app_screens=screens), patch.dict(lab.SIGNED, control=e.control):
            lab.add_favorite()
        self.assertEqual(e.tap.call_args_list, [
            call(clear), call(e.control.return_value), call(menu), call(e.ui.return_value)])
        e.control.assert_called_with('Extra5', 'SNI · extra5.invalid', 'В избранном')

    def test_migration_only_seeds_the_old_release(self):
        self.check_migration(8, SEVENTH, EIGHTH, 19006, 19007)

    def test_migration_from_eight_to_nine(self):
        self.check_migration(9, EIGHTH, NINTH, 19007, 19008)

    def test_official_pair_does_not_accept_two_identically_resigned_apks(self):
        self.args.official = True
        self.args.preview = 9
        self.tools.side_effect = [EIGHTH, CERT, NINTH, CERT]
        with self.assertRaisesRegex(Failure, 'Velum signing certificate'):
            lab.run(self.args)
        self.events.install.assert_not_called()
        official = CERT.replace(b'ab' * 32, lab.VELUM_SIGNER)
        self.tools.side_effect = [EIGHTH, official, NINTH, official]
        lab.run(self.args)
        self.assertEqual(self.events.install.call_args_list, [
            call(self.args.previous, 19007, replace=False), call(self.args.apk, 19008, replace=True)])

    def test_official_migration_beta1_to_beta2(self):
        previous = OLD.replace(b'19000', b'29000').replace(b'alpha.6-preview.1', b'beta.1')
        current = OLD.replace(b'19000', b'34000').replace(b'alpha.6-preview.1', b'beta.2')
        self.check_migration(14, previous, current, 29000, 34000, official=True)

    def check_migration(self, target, previous, current, code, next_code, *, official=False):
        args = lab.refresh_parser().parse_args([
            '--disposable', '--previous', str(self.args.previous), '--apk', str(self.args.apk),
            '--preview', str(target), '--migration'] + (['--official'] if official else []))
        cert = CERT.replace(b'ab' * 32, lab.VELUM_SIGNER) if official else CERT
        self.tools.side_effect = [previous, cert, current, cert]
        e = self.events
        self.enterContext(patch.dict(lab.SIGNED, control=e.control))
        self.enterContext(patch.dict(lab.MANAGEMENT, screen=e.screen))
        self.enterContext(patch.dict(lab.ROUTING, restart_editor=e.editor, import_profile=e.profile))
        self.enterContext(patch.dict(lab.PROBE['GEO'], exercise_selection=e.exercise))
        lab.run(args)
        self.assertEqual(e.install.call_args_list, [
            call.install(args.previous, code, replace=False), call.install(args.apk, next_code, replace=True)])
        self.assertEqual(e.import_file.call_count, 2)
        groups, extra = [json.loads(c.kwargs['data']) for c in e.import_file.call_args_list]
        self.assertEqual(sum(len(row['outbounds']) for row in groups), 188)
        self.assertEqual(len(extra), 5)
        self.assertEqual({row['outbounds'][0]['settings']['vnext'][0]['address'] for row in groups + extra},
                         {'192.0.2.1'})
        self.assertEqual(extra[-1]['outbounds'][0]['streamSettings']['realitySettings']['serverName'],
                         'extra5.invalid')
        self.assertEqual([rule['action'] for rule in json.loads(e.profile.call_args.args[0])['rules']],
                         ['block', 'direct'])
        timeline = iter(e.mock_calls)
        for expected in [call.ui('Профилей 1 из 188'), call.import_file(**e.import_file.call_args.kwargs),
                         call.screen('Серверы', 'Подключить VPN', lab.LAST,
                                     absent=('Импортировано 5 из 5. Пропущено дублей 0.',)),
                         call.control(), call.shell('input text extra5.invalid && input keyevent ENTER'),
                         call.ui('В избранное', 'Параметры сервера', unique=True),
                         call.control('Extra5', 'SNI · extra5.invalid', 'В избранном'),
                         call.editor(1, home=lab.LAST), call.profile(e.profile.call_args.args[0]),
                         call.editor(2, home=lab.LAST),
                         call.install(args.apk, next_code, replace=True), call.launch(lab.LAST),
                         call.ui('Избранное', lab.LAST, unique=True), call.control('Extra5'),
                         call.ui('Профилей 1 из 193'), call.editor(2, home=lab.LAST),
                         call.exercise('MigrationLab', 2, home=lab.LAST)]:
            self.assertIn(expected, timeline)

    def test_preview_four_rejects_changed_signer_before_install(self):
        self.args.preview = 4
        self.tools.side_effect = [NEXT, CERT, FOURTH, CERT.replace(b'ab', b'cd')]
        with self.assertRaisesRegex(Failure, 'Signing certificate mismatch'):
            lab.run(self.args)
        self.events.install.assert_not_called()

    def test_rejects_invalid_preview_options(self):
        parser = lab.refresh_parser()
        base = ['--disposable', '--previous', 'old.apk', '--apk', 'new.apk']
        unregistered = str(max(lab.SIGNED['CANDIDATES']) + 1)
        for flags in (['--prev', '3'], ['--preview'], ['--preview', '2'], ['--preview', unregistered],
                      ['--preview', '04'],
                      ['--preview', '4', '--preview', '3'], ['--preview', '03'], ['--preview', '3', '--preview', '3']):
            with self.subTest(flags=flags), patch('sys.stderr'), self.assertRaises(SystemExit) as error:
                parser.parse_args(base + flags)
            self.assertEqual(error.exception.code, 2)

    def test_requires_disposable_before_commands(self):
        self.args.disposable = False
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(self.args)
        self.tools.assert_not_called()
        self.assertFalse(self.events.mock_calls)

    def test_rejects_wrong_release_pairs_before_install(self):
        for reports in (
            [OLD.replace(b'alpha.6-preview.1', b'alpha.5')],
            [OLD.replace(b'19000', b'14000'), CERT, NEW, CERT],
            [OLD, CERT, NEW.replace(b'preview.2', b'preview.1')],
            [OLD, CERT, NEW.replace(b'19001', b'24000'), CERT],
            [OLD, CERT, NEW, CERT.replace(b'ab', b'cd')],
            [OLD, CERT, NEW.replace(b'x86_64', b'arm64-v8a')],
            [OLD + b'application-debuggable\n'],
        ):
            self.tools.side_effect = reports
            with self.subTest(reports=reports), self.assertRaises(Failure):
                lab.run(self.args)
            self.events.install.assert_not_called()

    def test_rejects_lab_assets_in_either_apk(self):
        for path in (self.args.apk, self.args.previous):
            original = path.read_bytes()
            with zipfile.ZipFile(path, 'a') as archive:
                archive.writestr('assets/trust', b'velum-subscription-lab.pem')
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, 'lab trust'):
                lab.run(self.args)
            path.write_bytes(original)
            self.events.install.assert_not_called()

    def test_import_only_before_upgrade_then_verify_selection_and_count(self):
        lab.run(self.args)
        e = self.events
        self.assertEqual(e.install.call_args_list, [
            call(self.args.previous, 19000, replace=False), call(self.args.apk, 19001, replace=True)])
        e.import_file.assert_called_once()
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))
        timeline = iter(e.mock_calls)
        for expected in [
            call.install(self.args.previous, 19000, replace=False),
            call.import_file(data=lab.PROBE['GROUPS']['fixture'](), first='Group001 · TCP'),
            call.shell('input text Group094%sxhttp.invalid && input keyevent ENTER'),
            call.ui('Профилей 1 из 188'),
            call.control('Group094 · XHTTP', 'SNI · xhttp.invalid', 'VLESS · XHTTP · TLS'),
            call.ui('Group094 · XHTTP', 'Подключить VPN', unique=True),
            call.install(self.args.apk, 19001, replace=True), call.launch('Group094 · XHTTP'),
            call.shell('input text Group001%stcp.invalid && input keyevent ENTER'),
            call.ui('Профилей 1 из 188'),
            call.control('Group001 · TCP', 'SNI · tcp.invalid', 'VLESS · TCP · REALITY'),
            call.shell('input text Group094%sxhttp.invalid && input keyevent ENTER'),
            call.ui('Профилей 1 из 188'),
            call.control('Group094 · XHTTP', 'SNI · xhttp.invalid', 'VLESS · XHTTP · TLS'),
            call.ui('Group094 · XHTTP', 'Подключить VPN', unique=True),
            call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)


if __name__ == '__main__':
    unittest.main()
