"""Check guard ownership and interrupted upgrades with synthetic nft listings."""
import hashlib
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import velum_guard as guard


def encode(state):
    if state['version'] == 1:
        return json.dumps(dict(state, checksum=guard.digest(state))).encode()
    checksum = hashlib.sha256(guard.journal_bytes(state)).hexdigest()
    return guard.journal_bytes(dict(state, checksum=checksum))


def listing(policy, first=1):
    return [{key: dict(item, handle=index) for key, item in obj.items()}
            for index, obj in enumerate(guard.rules(policy), first)]


class GuardRecovery(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        for mock in (
            patch.object(guard, 'ROOT', Path(directory.name)),
            patch.object(guard, 'namespace', return_value='1-2'),
            patch.object(guard, 'boot', return_value='test-boot'),
            patch.object(guard, 'private_dir'),
            patch.object(guard, 'open_private', lambda path, limit: path.open('rb')),
            patch.object(guard, 'snapshot'),
            patch.object(guard, 'nft'),
            patch.object(guard, 'ip', side_effect=AssertionError('unexpected ip call')),
            patch.object(guard.socket, 'if_nameindex', return_value=[(2, 'lab0')]),
        ):
            mock.start()
            self.addCleanup(mock.stop)
        self.path = guard.journal_path()
        self.policy = dict(endpoint='198.18.0.2', interface='lab0', index=2, protocol='udp',
                           port=8443, nonce='a' * 32, tun=None)

    def state(self, policy, version=2, **changes):
        active = dict(policy=policy, receipt=guard.digest(listing(policy))) if policy else None
        return dict(active=active, boot=guard.boot(), version=version, namespace=guard.namespace(), **changes)

    def manage(self, operation):
        return guard.manage(SimpleNamespace(operation=operation), 0)

    def refuse(self, data, objects, operation='recover'):
        self.path.write_bytes(data)
        guard.snapshot.return_value = objects
        with self.assertRaises((ValueError, RuntimeError)):
            self.manage(operation)
        guard.nft.assert_not_called()
        self.assertEqual(self.path.read_bytes(), data)

    def test_repeated_nonce_cannot_adopt_recreated_table(self):
        state = self.state(self.policy, pending=self.policy)
        self.refuse(encode(state), listing(self.policy, first=20))

    def test_pending_tun_cannot_change_endpoint_or_reuse_group(self):
        tun = dict(index=7, session='b' * 32, group=65536)
        active = dict(self.policy, tun=tun)
        target = dict(self.policy, nonce='d' * 32, tun=dict(tun, index=8, session='e' * 32, group=65537))
        for invalid in (dict(target, port=9090), dict(target, tun=dict(target['tun'], group=tun['group'])),
                        dict(target, tun=dict(index=8, session='e' * 32))):
            with self.subTest(invalid=invalid):
                self.refuse(encode(self.state(active, pending=invalid)), listing(invalid, first=20))
        self.path.write_bytes(encode(self.state(active, pending=target)))
        guard.snapshot.return_value = listing(target, first=20)
        self.assertEqual(self.manage('recover')['state'], 'locked')
        self.assertEqual(guard.read_journal()[0]['active']['policy'], target)
        guard.nft.assert_not_called()

    def test_ipv6_recovery_with_missing_uplink(self):
        policy = dict(self.policy, endpoint='fd00:19::2', source='fd00:18::1', neighbor='fe80::2')
        guard.socket.if_nameindex.return_value = []
        for change in (dict(source=policy['endpoint']), dict(neighbor='::1'), dict(port=546)):
            invalid = dict(policy, **change)
            self.refuse(encode(self.state(None, pending=invalid)), listing(invalid))
        self.path.write_bytes(encode(self.state(None, pending=policy)))
        guard.snapshot.return_value = listing(policy)
        result = self.manage('recover')
        self.assertEqual(result['state'], 'locked')
        self.assertFalse(result['uplinkPresent'])
        guard.nft.assert_not_called()

    def test_replaced_table_and_unknown_rules_are_never_removed(self):
        saved = encode(self.state(self.policy))
        for operation in ('recover', 'disable'):
            self.refuse(saved, listing(self.policy, first=20), operation)
            self.refuse(saved, listing(self.policy) + [{'chain': {'name': 'foreign', 'handle': 7}}], operation)

    def test_duplicate_keys_cannot_override_checked_values(self):
        for version in (1, 2):
            data = encode(self.state(self.policy, version))
            for key in (b'active', b'port', b'checksum'):
                field = b'"' + key + b'":'
                with self.subTest(version=version, key=key):
                    self.refuse(data.replace(field, field + b'null,' + field), listing(self.policy), 'disable')

    def test_exact_v2_encoding_shared_with_daemon(self):
        # Same data and checksum as TestTUNGuardJournal in tun_ownership_linux_test.go.
        guard.boot.return_value = 'boot'
        guard.namespace.return_value = 'ns'
        policy = dict(self.policy, tun=dict(group=129046, index=7, session='cd' * 16))
        state = self.state(policy)
        state['active']['receipt'] = 'ab' * 32
        record = dict(state, checksum='7d50b40e4a46a6f2c8e5eb635b13bed1de318f16b44a0943a723aa5a690b8312')
        path = guard.journal_path()
        path.write_bytes(guard.journal_bytes(record))
        self.assertEqual(guard.read_journal()[0], state)
        path.write_text(json.dumps(record))
        with self.assertRaisesRegex(ValueError, 'encoding'):
            guard.read_journal()

    def test_reject_invalid_journal_even_with_valid_checksum(self):
        state = self.state(self.policy)
        for changed in (dict(state, version=True), dict(state, version=2.0), dict(state, unknown=0),
                        dict(state, active=dict(state['active'], unknown=0)), dict(state, active=None)):
            with self.subTest(changed=changed):
                self.refuse(encode(changed), listing(self.policy) if changed['active'] else [], 'disable')

    def test_reject_malformed_policy_before_recovering_either_state(self):
        tun = dict(index=7, session='b' * 32, group=65536)
        for change in (dict(unknown=0), dict(neighbor='fe80::1'), dict(port=True), dict(port=8443.0),
                       dict(port=53), dict(index=0), dict(index=2.0), dict(nonce='z' * 32),
                       dict(protocol='icmp'), dict(interface='lo'), dict(endpoint='127.0.0.1'),
                       dict(tun=dict(tun, index=True)), dict(tun=dict(tun, session='a')),
                       dict(tun=dict(tun, group=65535)), dict(tun=dict(tun, group=65536.0)),
                       dict(tun=dict(tun, extra=True))):
            with self.subTest(change=change):
                malformed = dict(self.policy, **change)
                self.refuse(encode(self.state(malformed)), listing(malformed), 'disable')
                pending = dict(malformed, nonce='c' * 32) if 'nonce' not in change else malformed
                self.refuse(encode(self.state(self.policy, pending=pending)), listing(self.policy))

    def test_pending_requires_exact_nft_numbers(self):
        data = encode(self.state(None, pending=self.policy))
        for replacement in (False, 0.0):
            objects = listing(self.policy)
            objects[-1]['rule']['expr'][2]['match']['right'] = replacement
            self.refuse(data, objects)

    def test_selector_type_changed_after_dry_run_blocks_delete(self):
        self.path.write_bytes(encode(self.state(self.policy)))
        altered = listing(self.policy)
        altered[-1]['rule']['expr'][2]['match']['right'] = False
        guard.snapshot.side_effect = [listing(self.policy), altered]
        with self.assertRaisesRegex(RuntimeError, 'table changed during preparation'):
            self.manage('disable')
        self.assertEqual(guard.nft.call_count, 1)
        self.assertIn('-c', guard.nft.call_args.args)
        self.assertIn('pending', guard.read_journal()[0])

    def test_legacy_recovery_allows_interrupted_revoke(self):
        legacy = dict(self.policy, tun=dict(index=7, session='b' * 32))
        self.path.write_bytes(encode(self.state(legacy, version=1)))
        guard.snapshot.return_value = listing(legacy)
        self.assertTrue(self.manage('status')['upgradeRequired'])
        target = dict(self.policy, nonce='c' * 32)
        for version in (1, 2):
            self.path.write_bytes(encode(self.state(legacy, version, pending=target)))
            self.assertTrue(self.manage('recover')['legacyTunRule'])
            self.assertTrue(self.manage('status')['legacyTunRule'])
        self.path.write_bytes(encode(self.state(legacy, pending=target)))
        guard.snapshot.return_value = listing(target, first=20)
        self.assertFalse(self.manage('recover')['legacyTunRule'])
        self.assertEqual(guard.read_journal()[0]['version'], 2)
        guard.nft.assert_not_called()


if __name__ == '__main__':
    unittest.main()
