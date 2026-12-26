"""Offline checks for the signed Geo probe, with inert APKs and no adb."""
from argparse import Namespace
import hashlib
import importlib.util
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'signed_geo', Path(__file__).resolve().parents[1] / 'test-android-signed-geo.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
apk = runpy.run_path(str(Path(__file__).with_name('android_apk_test.py')))
Failure = lab.LAB['Failure']
CERT = b'Signer #1 certificate SHA-256 digest: ' + b'ab' * 32 + b'\n'
OLD = b"package: name='app.velum' versionCode='14000' versionName='0.1.0-alpha.5'\nnative-code: 'x86_64'\n"
NEW = OLD.replace(b'14000', b'24000').replace(b'alpha.5', b'alpha.6')
PREVIEW = NEW.replace(b'24000', b'19000').replace(b'alpha.6', b'alpha.6-preview.1')


class SignedGeoTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch.dict('os.environ', ANDROID_HOME='/sdk'))
        self.enterContext(patch('builtins.print'))
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.args = Namespace(disposable=True, preview=False, previous=root / 'old.apk',
                              apk=root / 'new.apk', catalog=root)
        for path in (self.args.previous, self.args.apk):
            path.write_bytes(apk['archive'](apk['components'](True, 'x86_64')).getvalue())
        self.tools = self.enterContext(patch('subprocess.check_output', side_effect=[OLD, CERT, NEW, CERT]))
        self.files = {'geoip:ru': b'["ru"]', 'geosite:epicgames': b'["epicgames"]'}
        pins = {}
        for key, data in self.files.items():
            pins[key] = hashlib.sha256(data).hexdigest()
            (root / (pins[key] + '.json')).write_bytes(data)
        self.enterContext(patch.dict(lab.GEO['PINS'], pins))
        self.events = Mock()
        e = self.events
        self.enterContext(patch.dict(lab.CATALOG, catalog_pins=lambda: pins, open_catalog=e.open,
                                     control=e.control, select_status=e.select))
        self.enterContext(patch.dict(lab.CATALOG['SUBSCRIPTION'], pick_file=e.pick))
        self.enterContext(patch.dict(lab.LAB, control_center=lambda node: (100, 360)))
        # run_path returns a copy of the script globals.
        for scope in (vars(lab), lab.GEO['import_file'].__globals__):
            self.enterContext(patch.dict(scope, ui=e.ui, shell=e.shell, tap=e.tap))

    def test_requires_disposable_and_pinned_bytes(self):
        self.args.disposable = False
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(self.args)
        self.args.disposable = True
        digest = lab.GEO['PINS']['geosite:epicgames']
        (self.args.catalog / (digest + '.json')).write_bytes(b'wrong')
        with self.assertRaisesRegex(Failure, 'Wrong SHA-256'):
            lab.run(self.args)
        self.tools.assert_not_called()
        self.assertFalse(self.events.mock_calls)

    def test_requires_isolation_before_adb(self):
        adb = Mock()
        with patch.dict(lab.LAB, isolation=Mock(side_effect=Failure('no isolation')), adb=adb):
            with self.assertRaisesRegex(Failure, 'no isolation'):
                lab.run(self.args)
        adb.assert_not_called()

    def test_rejects_mismatched_certificate_debug_and_wrong_versions(self):
        with patch.dict(lab.UPGRADE, install=self.events.install):
            for preview, info, cert in (
                    (False, NEW, CERT.replace(b'ab', b'cd')),
                    (False, NEW + b'application-debuggable\n', CERT),
                    (False, PREVIEW, CERT), (True, NEW, CERT),
                    (False, NEW.replace(b'24000', b'19000'), CERT),
                    (True, PREVIEW.replace(b'19000', b'24000'), CERT)):
                self.args.preview = preview
                self.tools.side_effect = [OLD, CERT, info, cert]
                with self.subTest(info=info), self.assertRaises((Failure, lab.SIGNED['LAB']['Failure'])):
                    lab.run(self.args)
        self.events.install.assert_not_called()

    def test_rejects_lab_trust_even_in_aot_split(self):
        files = apk['components'](True, 'x86_64')
        files['classes.dex'] += b'velum-subscription-lab.pem'
        self.args.apk.write_bytes(apk['archive'](files).getvalue())
        with self.assertRaisesRegex(ValueError, 'lab trust'):
            lab.run(self.args)
        self.tools.assert_not_called()

    def test_preview_uses_same_signed_ui_path(self):
        self.args.preview = True
        self.tools.side_effect = [OLD, CERT, PREVIEW, CERT]
        with patch.dict(lab.UPGRADE, install=self.events.install, guard=self.events.guard):
            lab.run(self.args)
        self.events.install.assert_called_once_with(self.args.apk, 19000, replace=False)
        self.assertEqual(self.events.pick.call_count, 2)

    def test_restart_requires_verified_epic_even_when_count_matches(self):
        def observe(*labels, **kwargs):
            if labels == ('Установлен и проверен', 'Установлены · найдено 1 из 45', 'GeoSite · epicgames'):
                raise Failure('missing verified Epic')

        self.events.ui.side_effect = observe
        with patch.dict(lab.UPGRADE, install=self.events.install, guard=self.events.guard):
            with self.assertRaisesRegex(Failure, 'missing verified Epic'):
                lab.run(self.args)
        self.events.shell.assert_any_call('am force-stop app.velum')

    def test_only_public_picker_and_both_verified_after_restart(self):
        e = self.events
        with patch.dict(lab.UPGRADE, install=e.install, guard=e.guard):
            lab.run(self.args)
        e.install.assert_called_once_with(self.args.apk, 24000, replace=False)
        self.assertEqual(e.pick.call_count, 2)
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))
        timeline = iter(e.mock_calls)
        self.assertIn(call.open(), timeline)
        for pick, data in zip(e.pick.call_args_list, self.files.values()):
            name = pick.args[0]
            self.assertRegex(name, r'^vl-[0-9a-f]{12}\.json$')
            path = '/sdcard/Download/' + name
            for expected in [call.shell('input swipe 100 360 100 180 400'),
                             call.shell(f'cat >> {path}', data=data),
                             call.ui('Выбрать JSON', unique=True), call.pick(name),
                             call.guard(installed=True), call.shell(f'rm -f {path} && test ! -e {path}')]:
                self.assertIn(expected, timeline)
        for expected in [
            call.guard(installed=True), call.shell('am force-stop app.velum'), call.open(),
            call.select('Установлены'), call.ui('Установлены · найдено 2 из 45'),
            call.shell('input text geoip:ru && input keyevent ENTER'),
            call.ui('Установлен и проверен', 'Установлены · найдено 1 из 45', 'GeoIP · ru', unique=True),
            call.shell('input text epicgames && input keyevent ENTER'),
            call.ui('Установлен и проверен', 'Установлены · найдено 1 из 45', 'GeoSite · epicgames', unique=True),
            call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)


if __name__ == '__main__':
    unittest.main()
