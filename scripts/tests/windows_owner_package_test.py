"""Private ZIP checks with inert PE headers. No VM, downloads or native payloads."""
import io
import json
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import package_desktop_test as fixtures
import windows_owner_package as candidate


class OwnerPackageTest(unittest.TestCase):
    def setUp(self):
        fixture = fixtures.PackageTest()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        self.temp, self.bin, self.gui = fixture.root.resolve(), fixture.bin, fixture.gui
        core = self.bin / 'sing-box.exe'
        core.write_bytes(fixtures.PE + fixtures.CORE + fixtures.WINDOWS_V2 +
                         fixtures.V2_TAGS + b'\n' + fixtures.INFO_END)
        self.enterContext(patch.dict(os.environ, VELUM_OWNER_SHA256=candidate.digest(core)))

    def test_release_packager_stages_only_the_three_verified_binaries(self):
        evidence = candidate.stage_package(self.temp, self.bin, self.gui)
        archive = self.temp / 'velum-package/velum-windows-x64.zip'
        self.assertEqual(evidence['archive_sha256'], candidate.digest(archive))
        with zipfile.ZipFile(archive) as package:
            self.assertIn('velum.exe', package.namelist())
            self.assertTrue(set(fixtures.WINDOWS_V2_SUPPORT).issubset(package.namelist()))
        staged = self.temp / 'velum-owner-lab'
        images = {'sing-box.exe': 'core_sha256', 'velumd.exe': 'daemon_sha256', 'xray.exe': 'xray_sha256'}
        self.assertEqual({p.name for p in staged.iterdir()}, set(images))
        for name, key in images.items():
            self.assertEqual(evidence[key], candidate.digest(staged / name))
            self.assertEqual(evidence[key], candidate.digest(self.bin / name))

    def test_only_the_packaged_candidate_reaches_the_packet_stage(self):
        stock = self.temp / 'velum-owner-stock/sing-box.exe'
        stock.parent.mkdir()
        stock.write_bytes(b'ordinary')
        staged = self.temp / 'velum-owner-lab'
        report = self.temp / 'velum-owner-lab.json'
        pack = candidate.stage_package
        digest = os.environ['VELUM_OWNER_SHA256']

        def packet_test(*, owner_lab):
            self.assertTrue(owner_lab)
            self.assertEqual(candidate.digest(staged / 'sing-box.exe'), digest)
            report.write_text(json.dumps(dict(owner_mode='release_candidate', baseline_restored=True,
                                              core_sha256=digest)), encoding='utf-8')

        with patch.dict(os.environ, RUNNER_TEMP=str(self.temp), VELUM_STOCK_SHA256=candidate.digest(stock)), \
                patch.object(candidate.probe, 'owner_mode', return_value='release_candidate'), \
                patch.object(candidate.probe, 'check_host'), patch.object(candidate.probe, 'check_owner_image'), \
                patch.object(candidate, 'stage_dependencies'), \
                patch.object(candidate, 'stage_package', side_effect=lambda t, b, g: pack(t, self.bin, self.gui)), \
                patch.object(candidate.runtime, 'snapshot'), patch.object(candidate.runtime, 'check_baseline'), \
                patch.object(candidate.runtime, 'wait_for_baseline'), \
                patch.object(candidate, 'idle_status', side_effect=[0, 2]) as idle, \
                patch.object(candidate.probe, 'run', side_effect=packet_test):
            candidate.run()
        self.assertEqual([c.args for c in idle.call_args_list], [
            (staged / 'velumd.exe', stock, self.temp, False),
            (staged / 'velumd.exe', staged / 'sing-box.exe', self.temp, True),
        ])
        evidence = json.loads(report.read_text(encoding='utf-8'))['package']
        self.assertEqual((evidence['stock_version'], evidence['candidate_version']), (0, 2))
        self.assertEqual(evidence['core_sha256'], digest)

    def test_changed_build_is_not_packaged(self):
        (self.bin / 'sing-box.exe').write_bytes(b'changed')
        with patch.object(candidate.subprocess, 'check_output') as packager:
            with self.assertRaisesRegex(RuntimeError, 'before packaging'):
                candidate.stage_package(self.temp, self.bin, self.gui)
            packager.assert_not_called()

    def test_replaced_daemon_is_not_launched(self):
        original = candidate.runtime.stage_packaged_engines

        def corrupt(*args, **kwargs):
            checksum = original(*args, **kwargs)
            (self.temp / 'velum-windows-runtime/velumd.exe').write_bytes(b'other')
            return checksum

        with patch.object(candidate.runtime, 'stage_packaged_engines', side_effect=corrupt):
            with self.assertRaisesRegex(RuntimeError, 'differs from build'):
                candidate.stage_package(self.temp, self.bin, self.gui)
        self.assertFalse((self.temp / 'velum-owner-lab').exists())

    def test_strict_idle_capability(self):
        for enabled in (True, False):
            status = dict(state='disconnected', engineState='stopped', connectionPending=False,
                          tunAllowed=True, xrayAvailable=True, processRouteGuard=enabled,
                          windowsTunOwnerVersion=2 if enabled else 0)
            candidate.verify_status(status, enabled)
            for key, bad in [('windowsTunOwnerVersion', n) for n in
                             (None, '2', 2.0, False, 0.0, 1, 0 if enabled else 2)] + [
                    ('processRouteGuard', not enabled), ('xrayAvailable', False),
                    ('state', 'running'), ('engineState', 'running'),
                    ('connectionPending', True), ('tunAllowed', False)]:
                with self.subTest(key=key, bad=bad), self.assertRaises(RuntimeError):
                    candidate.verify_status(status | {key: bad}, enabled)

    def test_vm_and_mode_gate_before_any_fetch(self):
        with patch.object(candidate, 'stage_dependencies') as fetch, \
                patch.object(candidate.probe, 'check_host', side_effect=RuntimeError('host')) as host, \
                patch.object(candidate.probe, 'owner_mode', side_effect=['baseline', 'release_candidate']):
            with self.assertRaisesRegex(RuntimeError, 'Only the owner'):
                candidate.run()
            host.assert_not_called()
            with self.assertRaisesRegex(RuntimeError, 'host'):
                candidate.run()
            fetch.assert_not_called()

    def test_download_must_match_pin_before_decoding(self):
        with patch.object(candidate.urllib.request, 'urlopen', return_value=io.BytesIO(b'invalid')):
            with self.assertRaisesRegex(RuntimeError, 'checksum mismatch'):
                candidate.pinned_zip('https://example.invalid/', '0' * 64)


if __name__ == '__main__':
    unittest.main()
