"""Offline checks for the QEMU wrapper. Never execute the guest or nft."""
import hashlib
import json
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch


wrapper = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'test-linux-systemd-vm.py'))


class RecoveryVMTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.log = self.root / 'serial'
        self.packages = self.root / 'nft-debs'
        self.read = wrapper['read_result']
        self.stage = wrapper['stage_nft']

    def test_only_pinned_bytes_enter_seed(self):
        data = b'fixture'
        (self.root / 'nftables.deb').write_bytes(data)
        (self.root / 'unrelated.deb').write_bytes(b'unrelated')
        with patch.dict(wrapper['NFT_DEBS'], {'nftables': hashlib.sha256(data).hexdigest()}, clear=True):
            self.stage(self.root, self.packages)
        self.assertEqual(list(self.packages.iterdir()), [self.packages / 'nftables.deb'])
        self.assertEqual((self.packages / 'nftables.deb').read_bytes(), data)

    def test_rejects_missing_changed_or_linked_packages(self):
        known = self.root / 'source'
        known.write_bytes(b'fixture')
        package = self.root / 'nftables.deb'
        pin = {'nftables': hashlib.sha256(known.read_bytes()).hexdigest()}
        with patch.dict(wrapper['NFT_DEBS'], pin, clear=True):
            for case in ('missing', 'changed', 'linked'):
                with self.subTest(case=case):
                    if case == 'changed':
                        package.write_bytes(b'other')
                    if case == 'linked':
                        package.unlink()
                        package.symlink_to(known)
                    with self.assertRaises(ValueError):
                        self.stage(self.root, self.root / case)

    def test_requires_full_evidence_and_unambiguous_guest_exit(self):
        proof = dict(success=True, mode='guard-package', xray=True, passed=wrapper['GUARD_SCENARIOS'])
        def marker(**updates):
            return 'VELUM_SYSTEMD_RESULT:' + json.dumps({**proof, **updates}) + '\r\n'
        ok = 'GUEST_EXIT:0\r\n'
        self.log.write_text(marker() + ok)
        self.assertEqual(self.read(self.log, 'guard-package', True), proof)
        for bad in (marker(passed=proof['passed'][:-1]) + ok, marker(mode='gui-package') + ok,
                    marker(success=False) + ok, marker(xray=False) + ok, marker() * 2 + ok,
                    marker() + ok + 'GUEST_EXIT:1\n', marker(), ok):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                self.log.write_text(bad)
                self.read(self.log, 'guard-package', True)


if __name__ == '__main__':
    unittest.main()
