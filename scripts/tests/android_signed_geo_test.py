"""Offline checks for the signed Geo probe, with inert APKs and no adb."""
from argparse import Namespace
import hashlib
import importlib.util
import json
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
PREVIEW2 = NEW.replace(b'24000', b'19001').replace(b'alpha.6', b'alpha.6-preview.2')


class SignedGeoTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch.dict('os.environ', ANDROID_HOME='/sdk'))
        self.enterContext(patch('builtins.print'))
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.args = Namespace(disposable=True, preview=False, previous=root / 'old.apk',
                              apk=root / 'new.apk', catalog=root, bundle=None)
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
        for scope in (vars(lab), lab.GEO['import_file'].__globals__,
                      lab.BUNDLE['import_bundle'].__globals__):
            self.enterContext(patch.dict(scope, ui=e.ui, shell=e.shell, tap=e.tap))

    def prepare_bundle(self):
        items = ['velum-geo-v1']
        pins = {}
        for i in range(47):
            raw = f'["пример&{i}"]\r\n'
            digest = hashlib.sha256(raw.encode()).hexdigest()
            pins[f'geosite:test-{i}'] = digest
            (self.args.catalog / (digest + '.json')).write_bytes(raw.encode())
            items.append(raw)
        self.enterContext(patch.dict(lab.CATALOG['fixtures'].__globals__, catalog_pins=lambda: pins))
        data = json.dumps(items, ensure_ascii=False, separators=(',', ':')).replace('&', r'\u0026').encode()
        self.args.bundle = self.args.catalog / 'velum-geo-bundle.json'
        self.args.bundle.write_bytes(data)
        self.enterContext(patch.dict(lab.UPGRADE, install=self.events.install, guard=self.events.guard))
        self.enterContext(patch.dict(lab.BUNDLE['import_bundle'].__globals__,
                                     check_store=Mock(side_effect=AssertionError('Private store'))))
        return data

    def test_bundle_requires_exact_export_and_all_pins_before_install(self):
        data = self.prepare_bundle()
        for bad in (data[:-1], data + b' ', data.replace(b'v1', b'v2')):
            self.args.bundle.write_bytes(bad)
            with self.assertRaisesRegex(Failure, 'differs'):
                lab.run(self.args)
        self.args.bundle.write_bytes(data)
        digest = hashlib.sha256(json.loads(data)[-1].encode()).hexdigest()
        (self.args.catalog / (digest + '.json')).write_bytes(b'wrong')
        with self.assertRaisesRegex(Failure, 'Wrong SHA-256 for geosite:test-46'):
            lab.run(self.args)
        self.tools.assert_not_called()
        self.assertFalse(self.events.mock_calls)

    def test_bundle_requires_matching_signer(self):
        self.prepare_bundle()
        self.tools.side_effect = [OLD, CERT, NEW, CERT.replace(b'ab', b'cd')]
        with self.assertRaisesRegex(Failure, 'certificate mismatch'):
            lab.run(self.args)
        self.assertFalse(self.events.mock_calls)

    def test_bundle_one_public_picker_and_all_installed_after_restart(self):
        data = self.prepare_bundle()
        e = self.events
        with patch.dict(lab.CATALOG['exercise_all'].__globals__, ui=e.ui, shell=e.shell, tap=e.tap,
                        select_status=e.select, control=e.control):
            lab.run(self.args)
        e.install.assert_called_once_with(self.args.apk, 24000, replace=False)
        e.pick.assert_called_once()
        name = e.pick.call_args.args[0]
        self.assertRegex(name, r'^vl-[0-9a-f]{12}\.json$')
        path = '/sdcard/Download/' + name
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))
        timeline = iter(e.mock_calls)
        for expected in [
            call.open(), call.shell(f'cat >> {path}', data=data),
            call.ui('Импорт геобаз из файла', unique=True), call.pick(name),
            call.ui('Установить (47)', 'Установить наборы из файла?', 'Отмена', unique=True, timeout=60),
            call.ui('Установлено из файла — 47 из 47.', timeout=180),
            call.guard(installed=True), call.shell(f'rm -f {path} && test ! -e {path}'),
            call.guard(installed=True), call.shell('am force-stop app.velum'), call.open(),
            call.select('Установлены'), call.ui('Установлены · найдено 47 из 47'),
            call.ui('Установлены · найдено 1 из 47', 'GeoSite · steam', 'Установлен и проверен'),
            call.select('С ошибками'), call.ui('С ошибками · найдено 0 из 47'),
            call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)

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
                    (False, PREVIEW2, CERT), (True, PREVIEW2, CERT), (2, PREVIEW, CERT),
                    (2, PREVIEW2.replace(b'19001', b'19000'), CERT),
                    (2, PREVIEW2, CERT.replace(b'ab', b'cd')),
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

    def test_official_requires_adjacent_previews_and_pinned_signer_before_install(self):
        self.args.official = True
        pinned = CERT.replace(b'ab' * 32, lab.SIGNED['VELUM_SIGNER'])
        seventh = PREVIEW.replace(b'preview.1', b'preview.7').replace(b'19000', b'19006')
        eighth = PREVIEW.replace(b'preview.1', b'preview.8').replace(b'19000', b'19007')
        ninth = PREVIEW.replace(b'preview.1', b'preview.9').replace(b'19000', b'19008')
        with patch.dict(lab.UPGRADE, install=self.events.install, guard=self.events.guard):
            for target, reports, message in [
                (0, [], 'preview 2'), (1, [], 'preview 2'),
                (9, [seventh], 'preview.8'), (8, [OLD], 'preview.7'),
                (8, [seventh, pinned, eighth, CERT], 'certificate mismatch'),
                (8, [seventh, CERT, eighth, CERT], 'Velum signing certificate'),
                (8, [seventh, pinned, eighth.replace(b'19007', b'19008'), pinned], 'version codes'),
            ]:
                self.args.preview = target
                self.tools.side_effect = reports
                with self.subTest(target=target, message=message), self.assertRaisesRegex(Failure, message):
                    lab.run(self.args)
                self.events.install.assert_not_called()
            for target, before, after in [(8, seventh, eighth), (9, eighth, ninth)]:
                self.args.preview = target
                self.tools.side_effect = [before, pinned, after, pinned]
                lab.run(self.args)
                self.events.install.assert_called_once_with(self.args.apk, 18999 + target, replace=False)
                self.events.install.reset_mock()

    def test_preview_two_installs_only_the_requested_candidate(self):
        self.args.preview = 2
        self.tools.side_effect = [OLD, CERT, PREVIEW2, CERT]
        with patch.dict(lab.UPGRADE, install=self.events.install, guard=self.events.guard):
            lab.run(self.args)
        self.events.install.assert_called_once_with(self.args.apk, 19001, replace=False)

    def test_preview_uses_same_signed_ui_path(self):
        self.args.preview = True
        self.tools.side_effect = [OLD, CERT, PREVIEW, CERT]
        with patch.dict(lab.UPGRADE, install=self.events.install, guard=self.events.guard):
            lab.run(self.args)
        self.events.install.assert_called_once_with(self.args.apk, 19000, replace=False)
        self.assertEqual(self.events.pick.call_count, 2)

    def test_restart_requires_verified_epic_even_when_count_matches(self):
        def observe(*labels, **kwargs):
            if labels == ('Установлен и проверен', 'Установлены · найдено 1 из 47', 'GeoSite · epicgames'):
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
            call.select('Установлены'), call.ui('Установлены · найдено 2 из 47'),
            call.shell('input text geoip:ru && input keyevent ENTER'),
            call.ui('Установлен и проверен', 'Установлены · найдено 1 из 47', 'GeoIP · ru', unique=True),
            call.shell('input text epicgames && input keyevent ENTER'),
            call.ui('Установлен и проверен', 'Установлены · найдено 1 из 47', 'GeoSite · epicgames', unique=True),
            call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)


if __name__ == '__main__':
    unittest.main()
