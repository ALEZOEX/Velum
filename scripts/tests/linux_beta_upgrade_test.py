"""Offline Linux service transactions with inert preview payloads."""
import importlib.util
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock


class BetaUpgradeTest(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        source = Path(__file__).resolve().parents[1] / 'linux_service_installer.py'
        spec = importlib.util.spec_from_file_location('installer', source)
        service = self.service = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(service)
        service.BASE = self.root / 'lib/velum'
        service.CONFIG = self.root / 'config/velum'
        service.UNIT = self.root / 'units/velum.service'
        service.POLICY = self.root / 'policies/app.velum.service.policy'
        for target in (service.BASE, service.CONFIG, service.UNIT, service.POLICY):
            target.parent.mkdir()

        # Replace host ownership and system operations on this private module only.
        def open_fixture(path, owners=(0,), source=False):
            Path(path).relative_to(self.root)
            return os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)

        service.open_dir = open_fixture
        service.check_info = Mock()
        service.check_acl = Mock()
        service.systemctl = Mock()
        service.verify_unit_fragment = Mock()
        service.service_state = Mock(return_value=(True, True))
        service.require_tun_cleanup = Mock()
        service.subprocess = Mock()
        token = self.root / 'client/token'
        token.parent.mkdir()
        token.write_bytes(b'a' * 64 + b'\n')
        token.chmod(0o600)
        self.args = SimpleNamespace(action='install', uid=1000, interface=None,
                                    token_file=token, no_start=True, bin_dir=None)

    def bundle(self, version):
        root = self.root / version / 'bundle'
        script = root / 'scripts/linux_service_installer.py'
        for name, path in self.service.layout(script).items():
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f'{version} {name}')
            path.chmod(0o644 if name.endswith('.policy') else 0o755)
        return script

    def test_installed_reinstall_then_explicit_bundle_upgrade(self):
        service = self.service
        old = self.bundle('preview.1')
        new = self.bundle('preview.2')
        profile = self.args.token_file.parent / 'profile.json'
        profile.write_bytes(b'{"name":"saved"}')
        service.transact(self.args, old)
        extra = service.CONFIG / 'local-data'
        extra.write_bytes(b'keep')
        service.transact(self.args, service.BASE / 'linux_service_installer.py')
        self.assertEqual((service.BASE / 'velumd').read_text(), 'preview.1 velumd')

        service.transact(self.args, new)
        for name, source in service.layout(new).items():
            installed = service.BASE / name
            self.assertEqual(installed.read_bytes(), source.read_bytes())
            self.assertEqual(installed.stat().st_mode & 0o777, source.stat().st_mode & 0o777)
        self.assertEqual(service.POLICY.read_bytes(), (service.BASE / service.POLICY.name).read_bytes())
        self.assertEqual(profile.read_bytes(), b'{"name":"saved"}')
        self.assertEqual(extra.read_bytes(), b'keep')
        self.assertEqual(self.args.token_file.read_bytes(), b'a' * 64 + b'\n')
        service.subprocess.run.assert_not_called()


if __name__ == '__main__':
    unittest.main()
