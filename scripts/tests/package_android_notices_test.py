#!/usr/bin/env python3
"""Check notice selection against synthetic Go metadata, without an APK or network."""
import base64
import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import zipfile


spec = importlib.util.spec_from_file_location(
    'notices', Path(__file__).resolve().parents[1] / 'package-android-notices.py')
notices = importlib.util.module_from_spec(spec)
spec.loader.exec_module(notices)

verify_library = runpy.run_path(str(notices.ROOT / 'scripts/android-engine-mod.py'))['verify_library']

QPACK = 'github.com/quic-go/qpack'
XRAY = 'github.com/xtls/xray-core'
XRAY_VERSION = 'v1.260327.1-0.20261031132019-a4a3dff5b20c'
BOX = 'github.com/sagernet/sing-box'
WG = 'github.com/sagernet/wireguard-go'


class AndroidNoticesTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name).resolve()
        (self.folder / 'LICENSE').write_text('Go')
        self.files = {name: b'Go' for name in ('daemon/wireguardprofile/profile.go',
                                               'daemon/wireguardprofile/desktop.go',
                                               'scripts/android-singbox/pool.go',
                                               'scripts/android-xray/session.go',
                                               'scripts/dns_transport_compat.py',
                                               'scripts/wireguard_compat.py')}
        self.mod = {'Require': [], 'Replace': []}
        self.sums = []
        self.deps = []
        self.add_module(QPACK, 'v0.6.0')
        self.add_module('velum/qpack051', 'v0.5.1', {'Path': QPACK, 'Version': 'v0.5.1'})
        self.add_module(WG, 'v0.0.1-beta.7', {'Path': str(self.folder / 'wireguard-go')},
                        'conn/bind_std.go')
        self.add_module(XRAY, XRAY_VERSION, {'Path': str(self.folder / 'xray')},
                        'transport/internet/splithttp/velum_session.go')
        self.add_module(BOX, 'v1.12.12', {'Path': str(self.folder / 'sing-box')},
                        'transport/wireguard/endpoint.go')
        self.dns = self.folder / 'sing-box/dns/transport/udp.go'
        self.dns.parent.mkdir(parents=True)
        self.dns.write_bytes(b'patched DNS')
        self.dialer = self.folder / 'sing-box/common/dialer/default.go'
        self.dialer.parent.mkdir(parents=True)
        self.dialer.write_bytes(b'patched probe socket')
        self.streams = {}
        for module in ('v2rayhttp', 'v2raygrpclite'):
            path = self.folder / 'sing-box/transport' / module / 'conn.go'
            path.parent.mkdir(parents=True)
            path.write_bytes(b'patched stream')
            self.streams[module] = path
            path.with_name('client.go').write_bytes(b'patched client')
        self.pool = self.streams['v2rayhttp'].with_name('velum_pool.go')
        self.pool.write_bytes(self.files['scripts/android-singbox/pool.go'])
        self.add_module('velum/daemon', 'v0.0.0', {'Path': '../daemon'})
        self.files['mobile/xray.sum'] = ''.join(self.sums).encode()
        self.builds = {}
        for abi, arch in (('arm64-v8a', 'arm64'), ('x86_64', 'amd64')):
            settings = {'GOOS': 'android', 'GOARCH': arch, '-buildmode': 'c-shared',
                        'vcs.revision': 'abc', 'vcs.modified': 'false', '-trimpath': 'true'}
            self.builds[abi] = {'Path': 'velum/mobile', 'Main': {'Path': 'velum/mobile'},
                                'GoVersion': 'go1.27', 'Deps': copy.deepcopy(self.deps),
                                'Settings': [{'Key': k, 'Value': v} for k, v in settings.items()]}

    def add_module(self, path, version, replacement=None, changed=None):
        dep = {'Path': path, 'Version': version}
        self.mod['Require'].append(dep.copy())
        self.deps.append(dep)
        if replacement:
            self.mod['Replace'].append({'Old': {'Path': path}, 'New': replacement})
            if 'Version' not in replacement:
                target = Path(replacement['Path'])
                built_path = './.velum-android-modules/' + target.name if changed else str(target)
                dep['Replace'] = {'Path': built_path, 'Version': '(devel)'}
                if not changed:
                    return
                source = target / changed
                source.parent.mkdir(parents=True)
                source.write_bytes(b'Go')
            else:
                dep['Replace'] = replacement.copy()
                dep = dep['Replace']
                path, version = dep['Path'], dep['Version']
        archive = self.folder / 'cache/download' / path / '@v' / (version + '.zip')
        archive.parent.mkdir(parents=True, exist_ok=True)
        name = f'{path}@{version}/LICENSE' + ('.md' if path == QPACK else '')
        members = {name: b'terms'}
        if path == BOX:
            members[f'{path}@{version}/dns/transport/udp.go'] = b'upstream DNS'
            members[f'{path}@{version}/common/dialer/default.go'] = b'upstream dialer'
            for module in ('v2rayhttp', 'v2raygrpclite'):
                members[f'{path}@{version}/transport/{module}/conn.go'] = b'upstream stream'
                members[f'{path}@{version}/transport/{module}/client.go'] = b'upstream client'
        if path == WG:
            members[f'{path}@{version}/{changed}'] = b'upstream Go'
        line = ''
        with zipfile.ZipFile(archive, 'w') as package:
            for name, data in sorted(members.items()):
                package.writestr(name, data)
                line += f'{hashlib.sha256(data).hexdigest()}  {name}\n'
        checksum = 'h1:' + base64.b64encode(hashlib.sha256(line.encode()).digest()).decode()
        self.sums.append(f'{path} {version} {checksum}\n')
        if not changed:
            dep['Sum'] = checksum

    def command(self, args, **kwargs):
        if args == ['git', 'rev-parse', 'HEAD']:
            return 'abc'
        self.assertEqual(kwargs['env']['GOPROXY'], 'off')
        if args[:2] == ['go', 'env']:
            return json.dumps({'GOVERSION': 'go1.27', 'GOROOT': str(self.folder),
                               'GOMODCACHE': str(self.folder)})
        if args[:3] == ['go', 'mod', 'edit']:
            return json.dumps(self.mod)
        self.assertEqual(args[:4], ['go', 'version', '-m', '-json'])
        self.assertEqual(Path(args[-1]).name, 'libvelum.so')
        return json.dumps(self.builds[Path(args[-1]).parent.name])

    def collect(self):
        with patch.object(notices.subprocess, 'run'), \
             patch.object(notices.subprocess, 'check_output', side_effect=self.command):
            notices.collect(self.files, self.folder)

    def test_notice_uses_both_qpack_sources_and_the_patched_modules(self):
        self.collect()
        for version in ('v0.5.1', 'v0.6.0'):
            self.assertEqual(self.files[f'licenses/{QPACK}@{version}/LICENSE.md'], b'terms')
            self.assertIn(f'{QPACK} {version} h1:'.encode(), self.files['NOTICE'])
        self.assertEqual(self.files[f'licenses/{WG}@v0.0.1-beta.7/LICENSE'], b'terms')
        self.assertEqual(self.files[f'modified/{WG}@v0.0.1-beta.7/conn/bind_std.go'], b'Go')
        self.assertIn(b'conn/bind_std.go', self.files['NOTICE'])
        self.assertIn('scripts/wireguard_compat.py', notices.SOURCES)
        self.assertIn('scripts/dns_transport_compat.py', notices.SOURCES)
        self.assertEqual(self.files[f'modified/{BOX}@v1.12.12/dns/transport/udp.go'], b'patched DNS')
        self.assertEqual(self.files[f'modified/{BOX}@v1.12.12/common/dialer/default.go'], b'patched probe socket')
        for module in self.streams:
            self.assertEqual(self.files[f'modified/{BOX}@v1.12.12/transport/{module}/conn.go'], b'patched stream')
            self.assertEqual(self.files[f'modified/{BOX}@v1.12.12/transport/{module}/client.go'], b'patched client')
        self.assertIn('scripts/android-singbox', notices.SOURCES)
        self.assertEqual(self.files[f'modified/{BOX}@v1.12.12/transport/v2rayhttp/velum_pool.go'],
                         self.files['scripts/android-singbox/pool.go'])
        self.assertNotIn(b'velum/qpack051', self.files['NOTICE'])
        self.assertNotIn(b'/build/tmp', self.files['NOTICE'])
        self.assertIn(f'modified/{XRAY}@{XRAY_VERSION}/transport/internet/splithttp/velum_session.go',
                      self.files)

    def test_reject_unchanged_dns_even_with_modified_wireguard_adapter(self):
        self.dns.write_bytes(b'upstream DNS')
        with self.assertRaisesRegex(ValueError, 'Missing Android engine.*dns/transport/udp.go'):
            self.collect()

    def test_reject_unchanged_probe_dialer(self):
        self.dialer.write_bytes(b'upstream dialer')
        with self.assertRaisesRegex(ValueError, 'Missing Android engine.*common/dialer/default.go'):
            self.collect()

    def test_require_both_stream_setup_changes(self):
        project = self.files.copy()
        for module, path in self.streams.items():
            self.files = project.copy()
            path.write_bytes(b'upstream stream')
            with self.subTest(module=module), self.assertRaisesRegex(ValueError, f'transport/{module}/conn.go'):
                self.collect()
            path.write_bytes(b'patched stream')

    def test_require_both_client_changes(self):
        for module, path in self.streams.items():
            with self.subTest(module=module), patch.dict(self.files):
                client = path.with_name('client.go')
                client.write_bytes(b'upstream client')
                with self.assertRaisesRegex(ValueError, f'transport/{module}/client.go'):
                    self.collect()
                client.write_bytes(b'patched client')

    def test_reject_missing_pool_source(self):
        del self.files['scripts/android-singbox/pool.go']
        with self.assertRaisesRegex(ValueError, 'Missing Android engine.*scripts/android-singbox/pool.go'):
            self.collect()

    def test_reject_missing_pool_copy(self):
        self.pool.unlink()
        with self.assertRaisesRegex(ValueError, 'Missing Android engine.*transport/v2rayhttp/velum_pool.go'):
            self.collect()

    def test_reject_unchanged_wireguard_source(self):
        (self.folder / 'wireguard-go/conn/bind_std.go').write_bytes(b'upstream Go')
        with self.assertRaisesRegex(ValueError, 'Expected modified Go files.*wireguard-go'):
            self.collect()

    def test_build_and_notices_require_private_wireguard_in_each_abi(self):
        for abi, build in self.builds.items():
            library = notices.JNI / abi / 'libvelum.so'
            dep = next(d for d in build['Deps'] if d['Path'] == WG)
            with patch.object(notices.subprocess, 'check_output', return_value=json.dumps(build)):
                verify_library(library)
            for change in ({'Sum': 'h1:upstream'},
                           {'Replace': {'Path': '/build/tmp/wireguard-go', 'Version': '(devel)'}},
                           {'Replace': {'Path': '/other/wireguard-go', 'Version': '(devel)'}},
                           {'Replace': {'Path': '/build/tmp/other', 'Version': '(devel)'}}):
                with self.subTest(abi=abi, change=change), patch.dict(dep):
                    del dep['Replace']
                    dep.update(change)
                    with self.assertRaisesRegex(ValueError, abi):
                        self.collect()
                    with patch.object(notices.subprocess, 'check_output', return_value=json.dumps(build)):
                        with self.assertRaisesRegex(SystemExit, abi):
                            verify_library(library)

    def test_notice_rejects_even_consistent_absolute_replacement_paths(self):
        for build in self.builds.values():
            for dep in build['Deps']:
                target = dep.get('Replace')
                if target and target['Path'].startswith('./.velum-android-modules/'):
                    target['Path'] = '/private/build/tmp/' + Path(target['Path']).name
        with self.assertRaisesRegex(ValueError, 'arm64-v8a'):
            self.collect()

    @unittest.skipUnless(os.name == 'posix', 'Android core builds use Linux')
    def test_build_keeps_other_files_and_refuses_a_second_writer(self):
        mobile = self.folder / 'mobile'
        mobile.mkdir()
        script = self.folder / 'scripts/build-android-core.sh'
        script.parent.mkdir()
        script.write_bytes((notices.ROOT / 'scripts' / script.name).read_bytes())
        tmp = self.folder / 'temporary files'
        tmp.mkdir()
        alias = mobile / '.velum-android-modules'
        owner = self.folder / 'existing'
        owner.mkdir()
        (owner / 'marker').write_text('in use')
        env = dict(os.environ, TMPDIR=str(tmp))

        def attempt():
            return subprocess.run(['bash', script, '--test'], cwd=self.folder, env=env,
                                  text=True, capture_output=True, timeout=5)

        for kind in ('directory', 'symlink'):
            with self.subTest(kind=kind):
                if kind == 'directory':
                    alias.mkdir()
                else:
                    alias.symlink_to(owner, target_is_directory=True)
                result = attempt()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('already occupied', result.stderr)
                self.assertEqual(list(tmp.iterdir()), [])
                if kind == 'directory':
                    self.assertEqual(list(alias.iterdir()), [])
                    alias.rmdir()
                else:
                    self.assertEqual(alias.readlink(), owner)
                    self.assertEqual((owner / 'marker').read_text(), 'in use')
                    self.assertEqual(list(owner.iterdir()), [owner / 'marker'])
                    alias.unlink()
        # A failure during preparation (missing generator here) must also
        # release our alias and work directory.
        self.assertNotEqual(attempt().returncode, 0)
        self.assertFalse(os.path.lexists(alias))
        self.assertEqual(list(tmp.iterdir()), [])

    def test_version_specific_replace_does_not_override_another_version(self):
        self.mod['Replace'].append({'Old': {'Path': QPACK, 'Version': 'v0.5.0'},
                                    'New': {'Path': QPACK, 'Version': 'v0.5.1'}})
        self.collect()
        self.assertIn(f'licenses/{QPACK}@v0.6.0/LICENSE.md', self.files)

    def test_exact_replace_wins_over_a_later_wildcard(self):
        self.mod['Replace'][0]['Old']['Version'] = 'v0.5.1'
        self.mod['Replace'].append({'Old': {'Path': 'velum/qpack051'},
                                    'New': {'Path': QPACK, 'Version': 'v0.6.0'}})
        self.collect()
        self.assertIn(f'licenses/{QPACK}@v0.5.1/LICENSE.md', self.files)

    def test_missing_qpack_is_detected_even_if_both_libraries_match_the_manifest(self):
        self.mod['Require'].pop(0)
        for build in self.builds.values():
            build['Deps'].pop(0)
        with self.assertRaisesRegex(ValueError, 'qpack@v0.6.0'):
            self.collect()

    def test_reject_incomplete_or_different_native_dependencies(self):
        for abi, build in self.builds.items():
            for path in (QPACK, 'velum/qpack051', WG, XRAY, BOX, 'velum/daemon'):
                with self.subTest(abi=abi, missing=path), patch.dict(
                        build, Deps=[d for d in self.deps if d['Path'] != path]):
                    with self.assertRaisesRegex(ValueError, abi):
                        self.collect()

    def test_reject_replacement_hash_revision_and_abi_mismatches(self):
        build = self.builds['x86_64']
        deps = build['Deps']
        for target, change in (
                (deps[0], {'Sum': 'h1:other'}), (deps[1]['Replace'], {'Version': 'v0.6.0'}),
                (deps[2], {'Version': 'v0.0.1-beta.6'}), (deps[3]['Replace'], {'Path': '/tmp/other'}),
                (deps[5]['Replace'], {'Path': '../untracked'}),
                (build, {'Deps': deps + [deps[0]]}),
                (build, {'Deps': deps + [{'Path': 'extra', 'Version': 'v1.0.0'}]}),
                (build, {'GoVersion': 'go1.26'}), (build['Settings'][1], {'Value': 'arm64'}),
                (build['Settings'][3], {'Value': 'old'}), (build['Settings'][5], {'Value': 'false'})):
            with self.subTest(change=list(change)), patch.dict(target, change):
                with self.assertRaisesRegex(ValueError, 'x86_64'):
                    self.collect()


if __name__ == '__main__':
    unittest.main()
