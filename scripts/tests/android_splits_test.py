#!/usr/bin/env python3
"""Exercise the split checker with synthetic ZIPs and SDK command output."""
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest
import zipfile


CHECK = Path(__file__).resolve().parents[1] / 'check-android-splits.sh'
CERT = 'Signer #1 certificate SHA-256 digest: ' + 'ab' * 32 + '\n'


class AndroidSplitsTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='split checks ')
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        tools = self.root / 'build-tools' / 'fixture'
        tools.mkdir(parents=True)
        for name, body in {
            'aapt': '[[ $1 == dump && $2 == badging ]]\ncat "$3.badging"',
            'apksigner': ('[[ $1 == verify && $2 == --print-certs && $# == 3 ]]\n'
                          'cat "$3.signature"\n[[ ! -e $3.invalid ]]'),
            'dexdump': '''echo "(in Lapp/velum/VpnEngine;) name : 'protectSocket' type : '(I)Z' access : 0x9 (PUBLIC STATIC)"''',
        }.items():
            tool = tools / name
            tool.write_text('#!/bin/bash\nset -eu\n' + body + '\n')
            tool.chmod(0o700)

        for abi, offset in [('arm64-v8a', 2000), ('x86_64', 4000)]:
            for label, base in [('new', 20000), ('old', 10000)]:
                apk = self.root / f'{label}-{abi}.apk'
                self.write_apk(apk, [abi])
                apk.with_suffix('.apk.badging').write_text(
                    f"package: name='app.velum' versionCode='{base + offset}' versionName='{label}' platformBuildVersionName='16'\n"
                    f"native-code: '{abi}'\n")
                apk.with_suffix('.apk.signature').write_text(CERT)
        self.args = ['20000', 'new', 'new-arm64-v8a.apk', 'new-x86_64.apk']
        self.previous = ['--previous', 'old-arm64-v8a.apk', 'old-x86_64.apk']

    def write_apk(self, apk, abis, lab=False, dex=b'dex'):
        with zipfile.ZipFile(apk, 'w') as archive:
            archive.writestr('AndroidManifest.xml', b'manifest')
            archive.writestr('classes.dex', dex)
            for abi in abis:
                machine = {'arm64-v8a': 183, 'x86_64': 62}[abi]
                header = struct.pack('<7s9xHH44x', b'\x7fELF\x02\x01\x01', 3, machine)
                for lib in ('libapp.so', 'libflutter.so', 'libvelum.so'):
                    marker = b'velum-hy2-lab-ca.pem' if lab and lib == 'libvelum.so' else b''
                    archive.writestr(f'lib/{abi}/{lib}', header + marker)

    def check(self, *extra, status=0):
        result = subprocess.run(['bash', CHECK, *self.args, *extra], cwd=self.root, capture_output=True,
                                text=True, env={'ANDROID_HOME': str(self.root), 'BUILD_TOOLS': 'fixture'})
        self.assertEqual(result.returncode, status, result.stdout + result.stderr)

    def test_unsigned_ci_still_works(self):
        (self.root / 'build-tools/fixture/apksigner').unlink()
        self.check()

    def test_current_metadata_still_checked_before_signing(self):
        path = self.root / 'new-arm64-v8a.apk.badging'
        original = path.read_text()
        for bad in [original.replace('22000', '22001'), original.replace('new', 'old'),
                    original.replace('app.velum', 'app.other'), original + 'application-debuggable\n',
                    original + "native-code: 'x86_64'\n"]:
            with self.subTest(bad=bad):
                path.write_text(bad)
                self.check(status=1)

    def test_signed_upgrade(self):
        self.check(*self.previous)

    def test_current_splits_must_share_dex_even_with_matching_metadata_and_signer(self):
        apk = self.root / self.args[3]
        self.write_apk(apk, ['x86_64'], dex=b'old')
        self.check(status=1)
        self.check(*self.previous, status=1)
        self.write_apk(apk, ['x86_64'])
        with zipfile.ZipFile(apk, 'a') as archive:
            archive.writestr('classes2.dex', b'other')
        self.check(status=1)
        with zipfile.ZipFile(self.root / self.args[2], 'a') as archive:
            archive.writestr('classes2.dex', b'other')
        self.check()

    def test_matching_signers_cannot_override_lab_marker(self):
        with zipfile.ZipFile(self.root / self.args[3], 'a') as archive:
            archive.writestr('assets/config', b'velum-hy2-lab-ca.pem')
        self.check(*self.previous, status=1)

    def test_alpha6_signed_upgrade_rejects_relabelled_lab_or_wrong_signer(self):
        self.args[1] = '0.1.0-alpha.6'
        for name in self.args[2:]:
            path = self.root / (name + '.badging')
            path.write_text(path.read_text().replace("versionName='new'", f"versionName='{self.args[1]}'"))
        self.check()
        self.check(*self.previous)
        signature = self.root / (self.args[3] + '.signature')
        signature.write_text(CERT.replace('ab', 'cd'))
        self.check(*self.previous, status=1)
        signature.write_text(CERT)
        for name in (self.args[3], self.previous[2]):
            with self.subTest(apk=name):
                self.write_apk(self.root / name, ['x86_64'], lab=True)
                self.check(*self.previous, status=1)
                self.write_apk(self.root / name, ['x86_64'])

    def test_previous_requires_both_abis_in_order(self):
        self.check(*self.previous[:-1], status=2)
        self.check('--previous', '', '', status=2)
        self.check('--wrong', *self.previous[1:], status=2)
        self.check('--previous', *reversed(self.previous[1:]), status=1)

    def test_codes_must_increase_numerically_for_each_abi(self):
        for abi, old, replacement, status in [('arm64-v8a', '12000', '22000', 1),
                                              ('x86_64', '14000', '100000', 1),
                                              ('x86_64', '14000', '9999', 0)]:
            path = self.root / f'old-{abi}.apk.badging'
            original = path.read_text()
            path.write_text(original.replace(old, replacement))
            self.check(*self.previous, status=status)
            path.write_text(original)

    def test_signed_preview_between_alpha5_and_alpha6(self):
        candidate = self.args
        preview = ['15000', '0.1.0-alpha.6-preview.1']
        for abi, code in [('arm64-v8a', 17000), ('x86_64', 19000)]:
            apk = self.root / f'preview-{abi}.apk'
            self.write_apk(apk, [abi])
            apk.with_suffix('.apk.badging').write_text(
                f"package: name='app.velum' versionCode='{code}' versionName='{preview[1]}'\n"
                f"native-code: '{abi}'\n")
            apk.with_suffix('.apk.signature').write_text(CERT)
            preview.append(apk.name)
        self.args = preview
        self.check(*self.previous)
        self.args = candidate
        self.check('--previous', *preview[2:])

        # Matching certificates and codes must not admit a lab preview.
        with zipfile.ZipFile(self.root / preview[2], 'a') as archive:
            archive.writestr('assets/config', b'velum-subscription-lab.pem')
        self.check('--previous', *preview[2:], status=1)
        self.args = preview
        self.check(*self.previous, status=1)

    def test_release_base_must_advance_by_at_least_5000(self):
        for abi, code in [('arm64-v8a', 17000), ('x86_64', 19000)]:
            path = self.root / f'old-{abi}.apk.badging'
            path.write_text(path.read_text().replace(str(code - 5000), str(code)))
        self.check(*self.previous)
        for abi, code in [('arm64-v8a', 17000), ('x86_64', 19000)]:
            path = self.root / f'old-{abi}.apk.badging'
            original = path.read_text()
            path.write_text(original.replace(str(code), str(code + 1)))
            self.check(*self.previous, status=1)
            path.write_text(original)

    def test_previous_universal_must_match_both_splits(self):
        args = [*self.previous, '--previous-universal', 'universal.apk']
        apk = self.root / 'universal.apk'
        abis = ['arm64-v8a', 'x86_64']
        self.write_apk(apk, abis)
        badging = self.root / 'universal.apk.badging'
        info = ("package: name='app.velum' versionCode='1006' versionName='legacy'\n"
                "native-code: 'arm64-v8a' 'x86_64'\n")
        signature = self.root / 'universal.apk.signature'
        signature.write_text(CERT)
        badging.write_text(info)
        self.check(*args)
        self.write_apk(apk, abis, lab=True)
        self.check(*args, status=1)
        self.write_apk(apk, abis)
        for bad in [info.replace('1006', '22000'), info.replace(" 'x86_64'", '')]:
            badging.write_text(bad)
            self.check(*args, status=1)
        badging.write_text(info)
        signature.write_text(CERT.replace('ab', 'cd'))
        self.check(*args, status=1)
        self.check(*args[:-1], status=2)

    def test_wrong_package_or_non_numeric_previous_code(self):
        path = self.root / 'old-x86_64.apk.badging'
        original = path.read_text()
        path.write_text(original.replace('app.velum', 'app.other'))
        self.check(*self.previous, status=1)
        path.write_text(original.replace('14000', '1+2'))
        self.check(*self.previous, status=1)

    def test_all_four_signers_must_match(self):
        for apk in [*self.args[2:], *self.previous[1:]]:
            path = self.root / (apk + '.signature')
            path.write_text(CERT.replace('ab', 'cd'))
            self.check(*self.previous, status=1)
            path.write_text(CERT)
        # Each ABI is internally consistent, but they use different certificates.
        for apk in [self.args[3], self.previous[2]]:
            (self.root / (apk + '.signature')).write_text(CERT.replace('ab', 'cd'))
        self.check(*self.previous, status=1)

    def test_missing_ambiguous_or_malformed_certificate(self):
        for report in [CERT.replace('certificate', 'public key'), CERT + CERT.replace('#1', '#2'), CERT[:-2]]:
            for path in self.root.glob('*.signature'):
                path.write_text(report)
            self.check(*self.previous, status=1)

    def test_verification_failure_even_with_matching_digest(self):
        (self.root / 'new-x86_64.apk.invalid').touch()
        self.check(*self.previous, status=1)


if __name__ == '__main__':
    unittest.main()
