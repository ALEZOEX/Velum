#!/usr/bin/env python3
"""Exercise the desktop archive CLI with inert x64 header fixtures."""
import hashlib
import io
import posixpath
import re
import runpy
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[2]
PACKAGER = ROOT / 'scripts/package-desktop.py'
ELF = b'\x7fELF\x02\x01' + bytes(12) + b'\x3e\x00' + bytes(44)
PE = b'MZ' + bytes(58) + b'\x40\0\0\0PE\0\0\x64\x86'
DAEMON = b'path\tvelum/daemon\nmod\tvelum/daemon\t(devel)\n'
XRAY = b'path\tgithub.com/xtls/xray-core/main\nmod\tgithub.com/xtls/xray-core\t(devel)\n'
WIREGUARD = (b'dep\tgithub.com/sagernet/wireguard-go\tv0.0.1-beta.7\n'
             b'=>\t./velum-wireguard-go\t(devel)\t\n\n')
UDP_LEASE = (b'dep\tgithub.com/sagernet/sing\tv0.7.13\n'
             b'=>\t./velum-sing-udp2-owner1\t(devel)\t\n\n')
INFO_START = bytes.fromhex("3077af0c9274080241e1c107e6d618e6")
INFO_END = bytes.fromhex("f932433186182072008242104116d8f2")
CORE = (INFO_START + b'path\tgithub.com/sagernet/sing-box/cmd/sing-box\n'
        b'mod\tgithub.com/sagernet/sing-box\t(devel)\n' + WIREGUARD)
CORE_SUPPORT = ('scripts/build-desktop-core.py', 'scripts/wireguard_compat.py',
                'scripts/dns_transport_compat.py', 'scripts/testdata/wireguard_addr_test.go',
                'mobile/dns_cancel_test.go', 'mobile/dns_transport_close_test.go',
                'mobile/dns_transport_reset_test.go', 'mobile/dns_transport_edns_test.go',
                'mobile/dns_transport_dial_test.go',
                'patches/README.md', 'bin/LICENSE.wireguard-go')
LINUX_CORE_SUPPORT = ('scripts/build-linux-core.py', 'patches/sing-box-1.12.12-tun-fd.patch',
                      'patches/sing-box-1.12.12-linux-process.patch', 'patches/socket_owner_linux.go',
                      'patches/sing-0.7.13-udp-lease.patch', 'patches/sing-box-1.12.12-udp-lease.patch',
                      'patches/udp_lease_linux.go', 'patches/udp_lease_linux_test.go',
                      'daemon/processowner/wire_linux.go', 'daemon/processowner/client_linux.go',
                      'patches/udp_cache_linux_test.go',
                      'patches/sing-box-1.12.12-linux-prematch.patch', 'patches/prematch_linux_test.go',
                      'patches/sing-box-1.12.12-wireguard-tcp.patch',
                      'scripts/testdata/wireguard_stack_tcp_test.go',
                      'scripts/testdata/socket_owner_linux_test.go')
TAGS = b'build\t-tags=with_utls,with_quic,with_clash_api,with_gvisor,with_wireguard'
WINDOWS_V2 = UDP_LEASE.replace(b'velum-sing-udp2-owner1', b'velum-win-owner2')
V2_TAGS = TAGS + b',velum_process_owner_v2'
WINDOWS_V2_SUPPORT = (
    'patches/sing-0.7.13-udp-lease.patch', 'patches/sing-box-1.12.12-udp-lease.patch',
    'patches/socket_owner_windows.go', 'patches/socket_match_windows.go',
    'patches/socket_table_windows.go', 'patches/udp_lease_windows.go',
    'patches/socket_tcp_windows_test.go', 'patches/socket_udp_windows_test.go',
    'patches/socket_table_windows_test.go', 'patches/udp_lease_windows_test.go',
)
FD = b'json:"file_descriptor,omitempty"'


class PreviewLinksTest(unittest.TestCase):
    def test_android_quick_start_links_follow_the_published_beta(self):
        url = 'https://github.com/ALEZOEX/Velum/releases/tag/v0.1.0-beta.1'
        for path in ('README.md', 'docs/android.md'):
            with self.subTest(path=path):
                text = (ROOT / path).read_text(encoding='utf-8')
                self.assertIn(f']({url})', text)
        for path in ('docs/README.md', 'docs/roadmap.md', 'docs/help/android-field-ru.md'):
            with self.subTest(path=path):
                text = (ROOT / path).read_text(encoding='utf-8')
                self.assertIn('android.md#установка-beta1)', text)

    def test_linux_quick_start_links_follow_the_published_preview(self):
        script = (ROOT / 'scripts/build-linux-preview.sh').read_text(encoding='utf-8')
        base, = re.findall(r'^base=(\d+\.\d+\.\d+-alpha\.\d+)$', script, re.M)
        number, = re.findall(r'^number=([1-9]\d*)$', script, re.M)
        published, = re.findall(r'^published=([1-9]\d*)$', script, re.M)
        self.assertLessEqual(int(published), int(number))
        self.assertIn('VELUM_LINUX_PREVIEW=$number', script)
        tag = f'linux-v{base}-preview.{published}'
        releases = 'https://github.com/ALEZOEX/Velum/releases/'
        links = {
            'README.md': {f'tag/{tag}'},
            'docs/linux.md': {f'tag/{tag}'},
            'docs/help/arch-start-ru.md': {
                f'download/{tag}/velum-linux-arch-x64.tar.gz',
                f'download/{tag}/SHA256SUMS',
            },
        }
        for path, expected in links.items():
            with self.subTest(path=path):
                text = (ROOT / path).read_text(encoding='utf-8')
                actual = re.findall(re.escape(releases) + r'((?:download|tag)/linux-v[^)\s]+)', text)
                self.assertEqual(set(actual), expected)


class PackageTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.gui = self.root / 'GUI release'
        self.bin = self.root / 'bin'
        self.output = self.root / 'output'
        self.bin.mkdir()
        self.output.mkdir()
        for path in ('data/icudtl.dat', 'data/flutter_assets/AssetManifest.bin',
                     'data/flutter_assets/NativeAssetsManifest.json', 'data/flutter_assets/NOTICES.Z',
                     'data/flutter_assets/assets/icons/LICENSE', 'data/flutter_assets/assets/fonts/LICENSE',
                     'data/flutter_assets/FontManifest.json', 'data/flutter_assets/assets/fonts/NotoSans-Regular.ttf',
                     'data/flutter_assets/assets/tray/velum.png',
                     'data/flutter_assets/assets/tray/tray_running.png', 'data/flutter_assets/assets/tray/tray_error.png',
                     'data/flutter_assets/assets/tray/tray_connecting.png',
                     'data/flutter_assets/assets/tray/tray_disconnected.png',
                     'lib/libapp.so', 'lib/libflutter_linux_gtk.so', 'lib/libfile_selector_linux_plugin.so',
                     'lib/libcnativeapi.so', 'flutter_windows.dll', 'data/app.so',
                     'file_selector_windows_plugin.dll', 'cnativeapi.dll', 'native_assets.json'):
            file = self.gui / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(PE if path.endswith('.dll') else b'asset')
        (self.gui / 'velum').write_bytes(ELF)
        (self.gui / 'velum.exe').write_bytes(PE)
        for name, info in (('velumd', DAEMON), ('xray', XRAY)):
            (self.bin / name).write_bytes(ELF + info)
            (self.bin / (name + '.exe')).write_bytes(PE + info)
        (self.bin / 'sing-box').write_bytes(ELF + CORE + UDP_LEASE + TAGS + b'\n' + INFO_END + FD +
                                            b'velum: ambiguous socket owner')
        (self.bin / 'sing-box.exe').write_bytes(PE + CORE + TAGS + b'\n' + INFO_END)
        for name in ('LICENSE.sing-box', 'LICENSE.xray', 'LICENSE.xray.exe', 'LICENSE.wintun',
                     'daemon.log', 'token'):
            (self.bin / name).write_text(name)

    def build(self, target, failure=None):
        result = subprocess.run(
            [sys.executable, str(PACKAGER), target, '--bundle', str(self.gui),
             '--bin-dir', str(self.bin), '--output-dir', str(self.output)],
            cwd=self.root, capture_output=True, text=True,
        )
        if failure is not None:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(failure, result.stderr)
            return
        self.assertEqual(result.returncode, 0, result.stderr)
        path = self.output / ('velum-linux-x64.tar.gz' if target == 'linux' else 'velum-windows-x64.zip')
        self.assertEqual(result.stdout.strip(), hashlib.sha256(path.read_bytes()).hexdigest() + '  ' + path.name)
        return path

    def test_numbered_linux_preview_matches_gui_checksum_and_release_sources(self):
        verifier = runpy.run_path(str(ROOT / 'scripts/verify-linux-preview.py'))
        version = '0.1.0-alpha.6-preview.11'
        (self.gui / 'lib/libapp.so').write_bytes(b'v' + version.encode() + b'\x00')
        archive = self.build('linux')
        sha = hashlib.sha256(archive.read_bytes()).hexdigest()
        self.assertGreater(verifier['verify'](archive, sha, version), 10)
        with self.assertRaisesRegex(ValueError, 'checksum mismatch'):
            verifier['verify'](archive, '0' * 64, version)
        with self.assertRaisesRegex(ValueError, 'version missing'):
            verifier['verify'](archive, sha, version[:-1])
        with self.assertRaisesRegex(ValueError, 'Invalid preview version'):
            verifier['verify'](archive, sha, '0.1.0-alpha.6')

    def test_linux_preview_rejects_bad_members_without_extracting_links(self):
        verifier = runpy.run_path(str(ROOT / 'scripts/verify-linux-preview.py'))
        for case in ('link', 'parent', 'setuid', 'duplicate', 'extra-dir'):
            with self.subTest(case=case), io.BytesIO() as data:
                root = self.root / case
                with tarfile.open(fileobj=data, mode='w:gz') as archive:
                    folder = tarfile.TarInfo('bundle')
                    folder.type, folder.mode = tarfile.DIRTYPE, 0o755
                    archive.addfile(folder)
                    file = tarfile.TarInfo('bundle/../outside' if case == 'parent' else 'bundle/velum')
                    file.mode = 0o4755 if case == 'setuid' else 0o755
                    if case == 'link':
                        file.type, file.linkname = tarfile.SYMTYPE, '../outside'
                    else:
                        file.size = 1
                    archive.addfile(file, io.BytesIO(b'x'))
                    if case == 'duplicate':
                        archive.addfile(file, io.BytesIO(b'y'))
                    if case == 'extra-dir':
                        folder.name = 'bundle/unused'
                        archive.addfile(folder)
                data.seek(0)
                with self.assertRaises(ValueError):
                    verifier['unpack'](data, root)
                self.assertFalse((self.root / 'outside').exists())

    def test_offline_documentation_links_in_both_archives(self):
        examples = {'docs/examples/routing/ru-direct.json',
                    'docs/examples/routing/games-proxy-ru-direct.json',
                    'docs/examples/routing/five-games-proxy-ru-direct.json'}
        for target in ('linux', 'windows'):
            with self.subTest(target=target):
                path = self.build(target)
                if target == 'linux':
                    with tarfile.open(path) as archive:
                        docs = {m.name.removeprefix('bundle/'): archive.extractfile(m).read()
                                for m in archive if m.isfile() and
                                (m.name.endswith('.md') or m.name.startswith('bundle/docs/examples/'))}
                else:
                    with zipfile.ZipFile(path) as archive:
                        docs = {name: archive.read(name) for name in archive.namelist()
                                if name.endswith('.md') or name.startswith('docs/examples/')}
                self.assertIn('docs/README.md', docs)
                self.assertIn('docs/help/geo-quickstart-ru.md', docs)
                self.assertIn('docs/help/desktop-games-ru.md', docs)
                self.assertIn('docs/help/android-apps-ru.md', docs)
                self.assertIn('docs/help/arch-start-ru.md', docs)
                self.assertEqual(docs['docs/linux.md'], (ROOT / 'docs/linux.md').read_bytes())
                self.assertIn('docs/windows-owner-lab.md', docs)
                self.assertIn('docs/sip008.md', docs)
                self.assertIn('docs/adr/0007-offline-geo.md', docs)
                self.assertIn('docs/adr/0008-android-updates.md', docs)
                self.assertIn('docs/adr/0010-linux-process-routing.md', docs)
                self.assertIn('docs/adr/0011-android-subscription-apps.md', docs)
                self.assertIn('docs/adr/0012-linux-resolver-filter.md', docs)
                self.assertIn('docs/adr/0013-linux-managed-guard.md', docs)
                self.assertIn('docs/adr/0006-linux-split-dns.md', docs)
                self.assertEqual({name for name in docs if name.startswith('docs/examples/')},
                                 examples | {'docs/examples/routing/README.md'})
                for name in examples:
                    self.assertEqual(docs[name], (ROOT / name).read_bytes())
                missing = set()
                for name, body in docs.items():
                    if not name.endswith('.md'):
                        continue
                    for url in re.findall(r'\]\(([^)]+)\)', body.decode()):
                        local = url.partition('#')[0]
                        if local and ':' not in local:
                            dest = posixpath.normpath(posixpath.join(posixpath.dirname(name), local))
                            if dest.endswith('.md') and dest not in docs:
                                missing.add(dest)
                self.assertEqual(missing, set())

    def test_linux_executable_modes_and_service_layout(self):
        with tarfile.open(self.build('linux')) as package:
            for name in ('velum', 'bin/velumd', 'bin/sing-box', 'bin/xray',
                         'scripts/init-client.py', 'scripts/install-linux-service.sh',
                         'scripts/uninstall-linux-service.sh', 'scripts/linux_service_installer.py',
                         'packaging/linux/velum-service-control'):
                self.assertEqual(package.getmember('bundle/' + name).mode, 0o755)
            for name in (*CORE_SUPPORT, *LINUX_CORE_SUPPORT, 'LICENSE', 'NOTICE',
                         'docs/packaging.md', 'docs/linux-service.md',
                         'scripts/linux-guard/velum_guard.py',
                         'docs/README.md', 'docs/feature-matrix.md', 'docs/adr/0002-android-tun-detach.md',
                         'packaging/linux/app.velum.service.policy', 'bin/LICENSE.sing-box',
                         'bin/LICENSE.xray', 'data/flutter_assets/NOTICES.Z', 'lib/libcnativeapi.so'):
                self.assertEqual(package.getmember('bundle/' + name).mode, 0o644)
            self.assertEqual(package.extractfile('bundle/bin/velumd').read(), ELF + DAEMON)
            entry = package.extractfile('bundle/share/applications/org.velum.velum.desktop').read()
            self.assertIn(b'Icon=org.velum.velum', entry.splitlines())
            self.assertIn(b'Exec=velum', entry.splitlines())
            self.assertEqual(
                package.extractfile('bundle/share/icons/hicolor/256x256/apps/org.velum.velum.png').read(),
                package.extractfile('bundle/data/flutter_assets/assets/tray/velum.png').read())
            for member in package:
                self.assertTrue(member.name == 'bundle' or member.name.startswith('bundle/'))
                self.assertIn(member.mode, (0o644, 0o755))
                self.assertFalse(member.name.endswith(('.exe', '.dll', '.log', '/token', 'native_assets.json')))

    def test_windows_rejects_non_pe_runtime_dll(self):
        for name in ('flutter_windows.dll', 'file_selector_windows_plugin.dll', 'cnativeapi.dll'):
            with self.subTest(name=name):
                path = self.gui / name
                original = path.read_bytes()
                path.write_bytes(ELF)
                self.build('windows', 'windows x64')
                path.write_bytes(original)

    def test_windows_gui_daemon_and_licenses(self):
        with zipfile.ZipFile(self.build('windows')) as package:
            self.assertIsNone(package.testzip())
            self.assertEqual(package.read('velum.exe'), PE)
            self.assertFalse(any(name.startswith('share/') for name in package.namelist()))
            for name in (*CORE_SUPPORT, 'bin/velumd.exe', 'bin/sing-box.exe', 'bin/xray.exe',
                         'bin/LICENSE.xray.exe', 'bin/LICENSE.sing-box', 'bin/LICENSE.wintun',
                         'LICENSE', 'NOTICE', 'docs/windows.md', 'docs/windows-service-acl.md',
                         'docs/README.md', 'docs/feature-matrix.md', 'docs/windows-runtime.md',
                         'README-WINDOWS.txt', 'scripts/install-windows-service.ps1',
                         'data/app.so', 'cnativeapi.dll', 'flutter_windows.dll'):
                self.assertIn(name, package.namelist())
            for name in (*LINUX_CORE_SUPPORT, *WINDOWS_V2_SUPPORT, 'bin/xray', 'bin/velumd', 'bin/daemon.log', 'bin/token', 'lib/libapp.so',
                         'native_assets.json', 'scripts/install-linux-service.sh',
                         'scripts/linux-guard/velum_guard.py'):
                self.assertNotIn(name, package.namelist())

    def test_windows_v2_includes_rebuild_sources(self):
        core = PE + CORE + WINDOWS_V2 + V2_TAGS + b'\n' + INFO_END
        (self.bin / 'sing-box.exe').write_bytes(core)
        with zipfile.ZipFile(self.build('windows')) as package:
            self.assertEqual(package.read('bin/sing-box.exe'), core)
            for name in WINDOWS_V2_SUPPORT:
                self.assertEqual(package.read(name), (ROOT / name).read_bytes())
            for name in (set(LINUX_CORE_SUPPORT) - set(WINDOWS_V2_SUPPORT)) | {'scripts/windows_tun_compat.py'}:
                self.assertNotIn(name, package.namelist())

    def test_go_linker_copies_must_be_identical_complete_records(self):
        # The linker can emit the same module info in both rodata and buildinfo.
        # An extra tag inside one record still fails the separate mixed-marker test.
        v2 = CORE + WINDOWS_V2 + V2_TAGS + b'\n' + INFO_END
        path = self.bin / 'sing-box.exe'
        path.write_bytes(PE + v2 + b'\x00' * 19 + v2)
        self.build('windows')
        for other in (v2[:-1], v2.replace(b'owner2', b'owner1'), CORE + TAGS + b'\n' + INFO_END):
            with self.subTest(other=other[-48:]):
                path.write_bytes(PE + v2 + b'\0' * 19 + other)
                self.build('windows', 'Go build information')
        linux = self.bin / 'sing-box'
        linux.write_bytes(linux.read_bytes() + CORE + UDP_LEASE + TAGS + b'\n' + INFO_END)
        self.build('linux')

    def test_windows_v2_rejects_mixed_and_partial_markers(self):
        for deps, tags, error in (
            (WINDOWS_V2, TAGS, 'Windows process owner'),
            (b'', V2_TAGS, 'Windows process owner'),
            (WINDOWS_V2.replace(b'owner2', b'owner20'), V2_TAGS, 'Windows process owner'),
            (WINDOWS_V2.replace(b'v0.7.13', b'v0.7.12'), V2_TAGS, 'Windows process owner'),
            (WINDOWS_V2.replace(b'(devel)', b'v2'), V2_TAGS, 'Windows process owner'),
            (WINDOWS_V2 * 2, V2_TAGS, 'Windows process owner'),
            (WINDOWS_V2 + UDP_LEASE, V2_TAGS, 'UDP session ownership'),
            (WINDOWS_V2 + b'=>\t./velum-wfp-lab-tun\t(devel)\t\n', V2_TAGS, 'WFP lab'),
            (WINDOWS_V2 + b'=>\t./velum-win-udp2\t(devel)\t\n', V2_TAGS, 'Windows UDP lab'),
            (WINDOWS_V2, V2_TAGS + b',velum_owner_lab', 'tags'),
            (WINDOWS_V2, V2_TAGS + b'\n' + TAGS + b',velum_udp_lab', 'tags'),
            (WINDOWS_V2, V2_TAGS + b'0', 'tags'),
            (WINDOWS_V2 + FD + b'\n', V2_TAGS, 'FD adapter'),
        ):
            with self.subTest(deps=deps, tags=tags):
                (self.bin / 'sing-box.exe').write_bytes(PE + CORE + deps + tags + b'\n' + INFO_END)
                self.build('windows', error)
        linux = self.bin / 'sing-box'
        linux.write_bytes(linux.read_bytes() + b'\n' + WINDOWS_V2)
        self.build('linux', 'Windows process owner')
        self.assertEqual(list(self.output.iterdir()), [])

    def test_missing_input_preserves_previous_archive(self):
        output = self.build('linux')
        original = output.read_bytes()
        for path in (self.bin / 'xray', self.bin / 'LICENSE.xray',
                     self.gui / 'lib/libapp.so', self.gui / 'data/flutter_assets/NOTICES.Z',
                     self.gui / 'data/flutter_assets/assets/tray/velum.png'):
            with self.subTest(path=path):
                data = path.read_bytes()
                path.unlink()
                self.build('linux', path.name)
                self.assertEqual(output.read_bytes(), original)
                path.write_bytes(data)

    def test_stock_or_mismatched_wireguard_is_rejected(self):
        for target, name in (('linux', 'sing-box'), ('windows', 'sing-box.exe')):
            path = self.bin / name
            original = path.read_bytes()
            for dependency in (
                b'',
                b'dep\tgithub.com/sagernet/wireguard-go\tv0.0.1-beta.7\th1:stock\n',
                WIREGUARD.replace(b'beta.7', b'beta.6'),
                WIREGUARD.replace(b'./velum-wireguard-go', b'./other'),
            ):
                with self.subTest(target=target, dependency=dependency):
                    path.write_bytes(original.replace(WIREGUARD, dependency))
                    self.build(target, 'wireguard-go replacement')

    def test_old_and_similar_udp_markers_rejected(self):
        for target, name in (('linux', 'sing-box'), ('windows', 'sing-box.exe')):
            path = self.bin / name
            base = path.read_bytes().replace(UDP_LEASE, b'')
            for marker in (b'velum-sing', b'velum-sing-udp2', b'velum-sing-udp20', b'velum-sing-udp2-owner10'):
                with self.subTest(target=target, marker=marker):
                    modified = UDP_LEASE.replace(b'velum-sing-udp2-owner1', marker)
                    path.write_bytes(base.replace(INFO_END, modified + INFO_END))
                    self.build(target, 'UDP session ownership')

    def test_incompatible_core_or_executable_is_rejected(self):
        for target, name, data, error in (
            ('linux', 'sing-box', ELF + CORE + TAGS + b'\n' + INFO_END + FD + b'velum: ambiguous socket owner',
             'UDP session ownership'),
            ('linux', 'sing-box', ELF + CORE + UDP_LEASE.replace(b'v0.7.13', b'v0.7.12') +
             TAGS + b'\n' + INFO_END + FD + b'velum: ambiguous socket owner', 'UDP session ownership'),
            ('windows', 'sing-box.exe', PE + CORE + UDP_LEASE + TAGS + b'\n' + INFO_END, 'UDP session ownership'),
            ('windows', 'sing-box.exe', PE + CORE + TAGS + b'\n=>\t./velum-wfp-lab-tun\t(devel)\t\n', 'WFP lab core'),
            ('linux', 'sing-box', ELF + CORE + TAGS.removesuffix(b',with_wireguard') + b'\n' + INFO_END + FD, 'with_wireguard'),
            ('linux', 'sing-box', ELF + CORE + TAGS + b'\n' + INFO_END, 'FD adapter'),
            ('linux', 'sing-box', ELF + CORE + TAGS + b'\n' + INFO_END + FD, 'socket owner'),
            ('windows', 'sing-box.exe', PE + CORE + TAGS + b'\n' + INFO_END + b'velum: ambiguous socket owner', 'socket owner'),
            ('windows', 'sing-box.exe', PE + CORE + TAGS + b'\n=>\t./velum-win-udp2\t(devel)\t\n',
             'Windows UDP lab'),
            ('windows', 'sing-box.exe', PE + CORE + TAGS + b'\n' + INFO_END + FD, 'FD adapter'),
            ('windows', 'sing-box.exe', PE + CORE + TAGS.removesuffix(b',with_wireguard') + b'\n' + INFO_END, 'tags'),
            ('windows', 'velumd.exe', ELF + DAEMON, 'windows x64'),
            ('linux', 'velumd', ELF + XRAY, 'Go package velum/daemon'),
            ('windows', 'xray.exe', PE + DAEMON, 'Go package github.com/xtls/xray-core/main'),
            ('windows', 'sing-box.exe', PE + XRAY + TAGS + b'\n' + INFO_END, 'Go package github.com/sagernet/sing-box'),
        ):
            with self.subTest(target=target, file=name, error=error):
                path = self.bin / name
                original = path.read_bytes()
                path.write_bytes(data)
                try:
                    self.build(target, error)
                finally:
                    path.write_bytes(original)
        self.assertEqual(list(self.output.iterdir()), [])

    @unittest.skipIf(sys.platform == 'win32', 'Requires filenames that Windows cannot store')
    def test_windows_ambiguous_asset_names_are_rejected_before_publication(self):
        assets = self.gui / 'data/flutter_assets'
        if (assets / 'assetmanifest.bin').exists():
            self.skipTest('Requires a case-sensitive filesystem')
        for name in ('assetmanifest.bin', 'NUL.json', 'logo.png:extra.bin', 'dir. /icon.png',
                     'fontmanifest.json/icon.png'):
            with self.subTest(name=name):
                path = assets / name
                path.parent.mkdir(exist_ok=True)
                path.write_bytes(b'different')
                try:
                    self.build('windows', 'Windows asset path')
                finally:
                    path.unlink()
                    if path.parent != assets:
                        path.parent.rmdir()
        self.assertEqual(list(self.output.iterdir()), [])

    def test_unexpected_asset_is_not_published(self):
        (self.gui / 'data/flutter_assets/token').write_bytes(b'local-only')
        self.build('windows', 'Unexpected Flutter asset')
        self.assertEqual(list(self.output.iterdir()), [])

    @unittest.skipIf(sys.platform == 'win32', 'Creating Windows symlinks may require elevation')
    def test_symlink_cannot_copy_external_data(self):
        (self.gui / 'data/flutter_assets/link').symlink_to(self.bin / 'token')
        self.build('linux', 'Symbolic links')
        self.assertEqual(list(self.output.iterdir()), [])


if __name__ == '__main__':
    unittest.main()
