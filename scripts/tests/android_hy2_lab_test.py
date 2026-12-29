#!/usr/bin/env python3
"""Offline checks for the disposable Hysteria2 fixture. No ADB, APK or network."""
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import call, patch


def load(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).resolve().parents[1] / (name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


server = load('test-android-transports')
vpn = load('test-android-vpn')
builder = load('build-android-hy2-lab')


class HysteriaLabTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.folder = Path(tmp.name)
        # Synthetic key placeholders. Only the local certificate generator runs.
        with patch.object(server.subprocess, 'check_output', return_value='PrivateKey: test\nPublicKey: ' + 'A' * 43):
            cls.profiles, cls.inbounds = server.credentials('unused', cls.folder, 'vision-test')

    def test_only_server_root_verifies_localhost(self):
        for name, result in [('ca', 0), ('control', 2)]:
            proc = subprocess.run(['openssl', 'verify', '-verify_hostname', 'localhost', '-purpose', 'sslserver',
                                   '-CAfile', self.folder / (name + '.pem'), self.folder / 'cert.pem'],
                                  capture_output=True)
            self.assertEqual(proc.returncode, result)

    def test_profile_and_inbound_separation(self):
        path = self.folder / 'profiles.json'
        path.write_text(json.dumps(self.profiles))
        normal, _, lab = vpn.profiles(path)
        self.assertIsNone(lab)
        self.assertNotIn(b'hy2://', normal)
        payload, vision, (ca, control, expected) = vpn.profiles(path, True)
        self.assertNotEqual(ca, control)
        self.assertNotIn(b'CERTIFICATE', payload)
        self.assertNotIn(b'PRIVATE KEY', path.read_bytes())
        self.assertNotEqual(vision, expected)
        self.assertNotEqual(expected, vpn.NONCE)
        rules = server.server_config(self.inbounds, 30101, 30102)['route']['rules']
        self.assertEqual(rules[-1], {'action': 'reject'})
        self.assertEqual([(r['inbound'], r['override_port']) for r in rules[:-1]],
                         [(['vision'], 30101), (['hy2'], 30102)])

    def test_reject_foreign_endpoint_reused_root_and_ambiguous_responses(self):
        ca = self.profiles['ca_pem']
        changes = [{'control_pem': ca}, {'ca_pem': ca + ca}, {'ca_pem': 'not a certificate'},
                   {'hy2': self.profiles['hy2'].replace('localhost', 'other')},
                   {'hy2': self.profiles['hy2'].replace('10.0.2.2', '192.0.2.1')},
                   {'nonce': self.profiles['hy2_nonce']}, {'hy2_nonce': None},
                   {'hy2_nonce': 'hy2-' + 'a' * 31}, {'hy2_nonce': 'hy2-' + 'g' * 32}]
        for changeset in changes:
            path = self.folder / 'invalid.json'
            path.write_text(json.dumps({**self.profiles, **changeset}))
            with self.assertRaises(vpn.Failure):
                vpn.profiles(path, True)

    def test_vision_cannot_accept_a_successful_reply_from_the_socks_fixture(self):
        path = self.folder / 'wrong-reply.json'
        for value in (None, '', vpn.NONCE.decode(), 42, 'not-ascii-ю'):
            data = dict(self.profiles, nonce=value)
            if value is None:
                del data['nonce']
            path.write_text(json.dumps(data))
            with self.subTest(value=value), self.assertRaises(vpn.Failure):
                vpn.profiles(path)

    def test_vision_requires_the_expected_reality_transport_before_install(self):
        path = self.folder / 'wrong-transport.json'
        for field, replacement in (('localhost', 'other.invalid'), ('type=tcp', 'type=xhttp'),
                                   ('xtls-rprx-vision', ''), ('19444', '19447'),
                                   ('fp=chrome', 'fp=chrome&sni=localhost')):
            uri = self.profiles['vision'].replace(field, replacement)
            path.write_text(json.dumps(dict(self.profiles, vision=uri)))
            with self.subTest(field=field), self.assertRaises(vpn.Failure):
                vpn.profiles(path)

    def test_control_rejects_stale_http_and_adb_failures(self):
        vision = b'HTTP/1.1 200 OK\r\n\r\nvision-test\nNC=0'
        for result, output, control in [(0, vision, True), (0, vision, False),
                                        (0, b'\nNC=127', True), (1, b'\nNC=1', True)]:
            with patch.object(vpn.subprocess, 'Popen') as process:
                child = process.return_value.__enter__.return_value
                child.wait.return_value = result
                child.stdout = io.BytesIO(output)
                with self.assertRaises(vpn.Failure):
                    vpn.http(vpn.IPV4, self.profiles['hy2_nonce'].encode(), wrong_ca=control)

    def test_hy2_handover_requires_explicit_lab_and_exclusive_cycle(self):
        base = ['--disposable', '--apk', 'lab.apk']
        fixture = ['--transports', 'profiles.json']
        flag = ['--hy2-cellular-cycle']
        lab = fixture + ['--hy2']
        for extra in (fixture, ['--hy2'], ['--xhttp', 'other.json', '--hy2'],
                      lab + ['--wifi-cycle'], lab + ['--cellular-cycle']):
            with self.subTest(extra=extra), patch('sys.stderr', io.StringIO()), self.assertRaises(SystemExit) as error:
                vpn.parse_options(base + extra + flag)
            self.assertEqual(error.exception.code, 2)
        for extra in ([], ['--cellular-cycle'], flag):
            _, args = vpn.parse_options(base + lab + extra)
            self.assertEqual(args.hy2_cellular_cycle, extra == flag)
            self.assertEqual(args.cellular_cycle, extra == ['--cellular-cycle'])

    def test_handover_only_after_both_control_probes_and_trusted_recovery(self):
        expected = self.profiles['hy2_nonce'].encode()
        lab = (b'ca', b'control', expected)
        wifi = dict(WIFI='1', MOBILE='2', VPN='3', under='[1]')
        mobile = dict(MOBILE='2', VPN='3', under='[2]')
        counts = [dict.fromkeys(('tun0', 'wlan0', 'eth0'), (i, i)) for i in range(6)]
        for cellular in (False, True):
            events = []

            def shell(command, *, data=None):
                events.append(data if data else command)

            def http(address, nonce, *, wrong_ca=False):
                events.append((address, nonce, wrong_ca))

            with self.subTest(cellular=cellular), patch.object(vpn, 'shell', shell), \
                    patch.object(vpn, 'switch', events.append), patch.object(vpn, 'active'), \
                    patch.object(vpn, 'tunnels', return_value=[b'tun0']), patch.object(vpn, 'expect_tunnels'), \
                    patch.object(vpn, 'http', http), patch.object(vpn, 'emulator'), patch('builtins.print'), \
                    patch.object(vpn, 'uplinks', side_effect=[wifi] * 3 + [mobile] * 2 + [wifi] * 2), \
                    patch.object(vpn, 'counters', side_effect=counts):
                vpn.exercise_hy2(lab, b'vision', cellular=cellular)
            good = [(vpn.IPV4, expected, False), (vpn.IPV6, expected, False)]
            bad = [(vpn.IPV4, expected, True), (vpn.IPV6, expected, True)]
            vision = ['Vision', (vpn.IPV4, b'vision', False)]
            trusted = [b'ca', 'VelumHY2'] + good
            controls = trusted + vision + [b'control', 'VelumHY2'] + bad + vision + trusted
            cycle = good + ['svc wifi disable'] + good + ['svc wifi enable'] + good
            self.assertEqual(events, controls + (cycle if cellular else []))

    def test_changed_vpn_during_mobile_traffic_fails_and_restores_wifi(self):
        wifi = dict(WIFI='1', MOBILE='2', VPN='3', under='[1]')
        mobile = dict(MOBILE='2', VPN='3', under='[2]')
        counts = [dict.fromkeys(('tun0', 'wlan0', 'eth0'), (i, i)) for i in range(4)]
        with patch.object(vpn, 'shell') as shell, patch.object(vpn, 'emulator'), patch('builtins.print'), \
                patch.object(vpn, 'tunnels', return_value=[b'tun0']), patch.object(vpn, 'expect_tunnels'), \
                patch.object(vpn, 'counters', side_effect=counts), patch.object(vpn, 'http'), \
                patch.object(vpn, 'uplinks', side_effect=[wifi] * 3 + [mobile, dict(mobile, VPN='4')]):
            with self.assertRaisesRegex(vpn.Failure, 'changed during Hysteria2 traffic'):
                vpn.cellular_cycle(self.profiles['hy2_nonce'].encode(), hy2=True)
        self.assertEqual(shell.call_args_list, [call('svc wifi disable'), call('svc wifi enable')])

    def test_overlay_leaves_ordinary_source_intact(self):
        root = self.folder / 'build'
        overlay = builder.stage(root)
        self.assertTrue((root / 'scripts/dns_transport_compat.py').is_file())
        self.assertTrue((root / 'scripts/wireguard_compat.py').is_file())
        for module in ('android-xray/session.go', 'android-singbox/pool.go'):
            with self.subTest(module=module):
                source = Path(builder.ROOT) / 'scripts' / module
                self.assertEqual((root / 'scripts' / module).read_bytes(), source.read_bytes())
        original = root / 'mobile/config.go'
        replacement = Path(json.loads(overlay.read_text())['Replace'][str(original)])
        self.assertNotIn('velum-hy2-lab-ca.pem', original.read_text())
        self.assertIn('velum-hy2-lab-ca.pem', replacement.read_text())
        self.assertFalse((root / 'app/android/app/src/main/jniLibs').exists())
        with self.assertRaises(FileExistsError):
            builder.stage(root)
        link = self.folder / 'link'
        link.symlink_to(root, target_is_directory=True)
        with self.assertRaises(ValueError):
            builder.stage(link / 'bad')


if __name__ == '__main__':
    unittest.main()
