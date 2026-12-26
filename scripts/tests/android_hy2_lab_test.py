#!/usr/bin/env python3
"""Offline checks for the disposable Hysteria2 fixture. No ADB, APK or network."""
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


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
                   {'nonce': self.profiles['hy2_nonce']}]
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

    def test_overlay_leaves_ordinary_source_intact(self):
        root = self.folder / 'build'
        overlay = builder.stage(root)
        self.assertTrue((root / 'scripts/wireguard_compat.py').is_file())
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
