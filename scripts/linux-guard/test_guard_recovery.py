"""Check guard ownership and interrupted upgrades with synthetic nft listings."""
import fcntl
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
            patch.object(guard, 'TUN_ROOT', Path(directory.name) / 'tuns'),
            patch.object(guard, 'namespace', return_value='1-2'),
            patch.object(guard, 'boot', return_value='test-boot'),
            patch.object(guard, 'private_dir'),
            patch.object(guard, 'open_private', lambda path, limit: path.open('rb')),
            patch.object(guard, 'snapshot'),
            patch.object(guard, 'nft'),
            patch.object(guard, 'ip', side_effect=self.tun_links),
            patch.object(guard.socket, 'if_nameindex', return_value=[(2, 'lab0')]),
        ):
            mock.start()
            self.addCleanup(mock.stop)
        self.path = guard.journal_path()
        self.policy = dict(endpoint='198.18.0.2', interface='lab0', index=2, protocol='udp',
                           port=8443, nonce='a' * 32, tun=None)

    def tun_links(self, *args):
        self.assertEqual(args, ('-d', 'link', 'show', 'type', 'tun'))
        return []

    def state(self, policy, version=2, **changes):
        active = dict(policy=policy, receipt=guard.digest(listing(policy))) if policy else None
        return dict(active=active, boot=guard.boot(), version=version, namespace=guard.namespace(), **changes)

    def manage(self, operation):
        return guard.manage(SimpleNamespace(operation=operation), 0)

    def split_fixture(self):
        tun = dict(index=7, session='b' * 32, group=76000)
        policy = dict(self.policy, tun=tun)
        self.path.write_bytes(encode(self.state(policy)))
        guard.snapshot.return_value = listing(policy)
        guard.socket.if_nameindex.return_value = [(2, 'lab0'), (7, 'velum0')]
        guard.ip.side_effect = None
        guard.ip.return_value = [dict(group=tun['group'])]
        mock = patch.object(guard, 'velum_tun', return_value=tun)
        mock.start()
        self.addCleanup(mock.stop)
        return {
            ('domain', '2'): 'Link 2 (lab0): ~corp.example',
            ('dns', '7'): 'Link 7 (velum0): 172.28.0.2 fdfe:7665:6c75::2',
            ('domain', '7'): 'Link 7 (velum0): ~.',
            ('default-route', '7'): 'Link 7 (velum0): yes',
        }

    def split(self, domain='corp.example', confirm=True):
        return guard.manage(SimpleNamespace(operation='route-domain', domain=domain, confirm_vpn_dns=confirm), 0)

    def test_split_requires_consent_and_matching_uplink_route_only_suffix(self):
        values = self.split_fixture()
        writes = []

        def resolver(*args):
            if len(args) > 2:
                writes.append(args)
            return values.get(args)

        with patch.object(guard, 'resolved', resolver):
            with self.assertRaises((RuntimeError, ValueError)):
                self.split(confirm=False)
            for name in ('example', 'host.corp.example', '.corp.example', 'corp..example', 'corp.example.',
                         'corp.example\n', '*', '~.', '.', '127.0.0.1', 'home.local', '-bad.example',
                         'invalid.xyz', 'a' * 64 + '.example'):
                with self.subTest(name=name), self.assertRaises((RuntimeError, ValueError)):
                    self.split(name)
            for result in ('Link 2 (lab0): corp.example', 'Link 3 (lab0): ~corp.example',
                           'Link 2 (other): ~corp.example', 'Link 2 (lab0): ~corp.example\nGlobal: foo'):
                values['domain', '2'] = result
                with self.subTest(result=result), self.assertRaises(RuntimeError):
                    self.split()
        self.assertEqual(writes, [])
        guard.nft.assert_not_called()

    def test_split_publishes_to_selected_tun_only_and_repeats_without_writing(self):
        values = self.split_fixture()
        original = self.path.read_bytes()
        writes = []

        def resolver(*args):
            if len(args) > 2:
                writes.append(args)
                values['domain', '7'] = 'Link 7 (velum0): ~corp.example ~.'
                return ''
            return values[args]

        with patch.object(guard, 'resolved', resolver):
            for _ in range(2):
                result = self.split()
                self.assertEqual(result['state'], 'locked')
                self.assertTrue(result['domainPresent'])
        self.assertEqual(writes, [('domain', '7', '~.', '~corp.example')])
        self.assertEqual(self.path.read_bytes(), original)
        guard.nft.assert_not_called()

    def test_split_will_not_overwrite_foreign_settings_or_unlock_a_live_tun(self):
        values = self.split_fixture()
        for field, response in (
                ('domain', '~. ~other.example'), ('domain', 'corp.example'), ('domain', ''),
                ('dns', '192.0.2.3'), ('dns', '172.28.0.2 192.0.2.4'), ('default-route', 'no')):
            data = dict(values)
            data[field, '7'] = 'Link 7 (velum0): ' + response
            with self.subTest(field=field, response=response), patch.object(
                    guard, 'resolved', lambda *args: data[args]), self.assertRaises(RuntimeError):
                self.split()
        with self.assertRaisesRegex(RuntimeError, 'disconnect'):
            self.manage('disable')
        # Revoking TUN selection alone does not remove its DNS.
        self.path.write_bytes(encode(self.state(self.policy)))
        guard.snapshot.return_value = listing(self.policy)
        with self.assertRaisesRegex(RuntimeError, 'disconnect'):
            self.manage('disable')
        with self.assertRaises(RuntimeError):
            self.split()
        guard.nft.assert_not_called()

    def test_allow_tun_waits_for_route_plan_after_resolver_rules(self):
        folder = guard.TUN_ROOT / 'net-1-2'
        folder.mkdir(parents=True)
        session = 'b' * 32
        link = dict(ifname='velum0', ifindex=7, ifalias='velum:' + session, group=76000, flags=['UP'],
                    linkinfo=dict(info_kind='tun', info_data=dict(type='tun', persist=False)))
        guard.socket.if_nameindex.return_value = [(2, 'lab0'), (7, 'velum0')]
        guard.ip.side_effect = None
        guard.ip.return_value = [link]
        saved = encode(self.state(self.policy))
        self.path.write_bytes(saved)
        guard.snapshot.return_value = listing(self.policy)

        def publish(objects):
            plan = json.dumps(objects, separators=(',', ':')).encode()
            state = dict(Version=1, Boot=guard.boot(), Namespace=guard.namespace(), Mark=link['group'],
                         Session=session, Objects=objects, Attempt=len(objects), Hash=hashlib.sha256(plan).hexdigest())
            (folder / 'journal.json').write_text(json.dumps(state))

        with (folder / 'lock').open('xb') as owner:
            fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
            rules = [dict(Kind='rule', Wire='AQ=='), dict(Kind='rule', Wire='Ag==')]
            publish(rules)
            with self.assertRaisesRegex(RuntimeError, 'route plan'):
                self.manage('allow-tun')
            guard.nft.assert_not_called()
            self.assertEqual(self.path.read_bytes(), saved)
            publish([*rules, dict(Kind='route', Wire='Aw==')])
            self.assertEqual(guard.velum_tun(), dict(index=7, session=session, group=76000))

    def test_enable_and_rotate_require_an_idle_lease_even_before_the_link_exists(self):
        folder = guard.TUN_ROOT / 'net-1-2'
        folder.mkdir(parents=True)
        with (folder / 'lock').open('xb') as owner, patch.object(guard, 'endpoint', return_value=self.policy):
            fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for operation in ('enable', 'set-endpoint'):
                if operation == 'set-endpoint':
                    self.path.write_bytes(encode(self.state(self.policy)))
                original = self.path.read_bytes() if self.path.exists() else None
                guard.snapshot.return_value = listing(self.policy) if original else []
                with self.subTest(operation=operation), self.assertRaisesRegex(RuntimeError, 'disconnect'):
                    self.manage(operation)
                self.assertEqual(self.path.read_bytes() if self.path.exists() else None, original)
                guard.nft.assert_not_called()

    def test_disable_refuses_a_live_lease_even_if_tun_was_renamed_and_revoked(self):
        guard.socket.if_nameindex.return_value = [(2, 'lab0'), (7, 'renamed0')]
        self.path.write_bytes(encode(self.state(self.policy)))
        guard.snapshot.return_value = listing(self.policy)
        original = self.path.read_bytes()
        folder = guard.TUN_ROOT / 'net-1-2'
        folder.mkdir(parents=True)
        with (folder / 'lock').open('xb') as owner:
            fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(RuntimeError, 'disconnect'):
                self.manage('disable')
        self.assertEqual(self.path.read_bytes(), original)
        guard.nft.assert_not_called()

    def test_disable_refuses_renamed_tun_after_lease_release_and_revocation(self):
        folder = guard.TUN_ROOT / 'net-1-2'
        folder.mkdir(parents=True)
        with (folder / 'lock').open('xb') as owner:
            fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
        guard.socket.if_nameindex.return_value = [(2, 'lab0'), (7, 'renamed0')]
        guard.ip.side_effect = None
        guard.ip.return_value = [dict(ifname='renamed0', ifindex=7, ifalias='velum:' + 'b' * 32,
                                      linkinfo=dict(info_kind='tun'))]
        self.refuse(encode(self.state(self.policy)), listing(self.policy), 'disable')

    def test_split_refuses_more_specific_zones_on_the_uplink(self):
        values = self.split_fixture()
        for narrower in ('~vpn.corp.example', 'it.CORP.example', '~sub.it.corp.example.'):
            values['domain', '2'] = 'Link 2 (lab0): ~corp.example ' + narrower
            with self.subTest(zone=narrower), patch.object(
                    guard, 'resolved', lambda *args: values.get(args, '')), self.assertRaisesRegex(
                        RuntimeError, 'more specific'):
                self.split()
        guard.nft.assert_not_called()

    def test_split_preserves_domains_changed_during_guard_recheck(self):
        values = self.split_fixture()
        writes = []
        foreign = 'Link 7 (velum0): ~. ~other.example'

        def resolver(*args):
            if len(args) > 2:
                writes.append(args)
                values['domain', '7'] = 'Link 7 (velum0): ~. ~corp.example'
                return ''
            result = values[args]
            if args == ('domain', '7'):
                values[args] = foreign
            return result

        with patch.object(guard, 'resolved', resolver), self.assertRaisesRegex(RuntimeError, 'domains changed'):
            self.split()
        self.assertEqual(writes, [])
        self.assertEqual(values['domain', '7'], foreign)
        guard.nft.assert_not_called()

    def test_split_aborts_if_session_changes_during_resolver_reads(self):
        values = self.split_fixture()

        original = guard.velum_tun.return_value
        for change_at in (1, 2):
            guard.velum_tun.return_value = original
            reads = 0

            def resolver(*args):
                nonlocal reads
                if args == ('domain', '7'):
                    reads += 1
                    if reads == change_at:
                        guard.velum_tun.return_value = dict(original, session='c' * 32)
                return values[args]

            with self.subTest(change_at=change_at), patch.object(
                    guard, 'resolved', resolver), self.assertRaisesRegex(RuntimeError, 'identity'):
                self.split()
        guard.nft.assert_not_called()

    def test_split_rereads_kernel_before_writing_and_verifies_actual_domains(self):
        values = self.split_fixture()
        original = self.path.read_bytes()
        with patch.object(guard, 'resolved', lambda *args: values[args]):
            guard.snapshot.side_effect = [guard.snapshot.return_value, []]
            with self.assertRaisesRegex(RuntimeError, 'guard'):
                self.split()
        guard.snapshot.side_effect = None
        with patch.object(guard, 'resolved', lambda *args: values.get(args, '')):
            with self.assertRaisesRegex(RuntimeError, 'confirmed'):
                self.split()
        with patch.object(guard, 'resolved', lambda *args: values[args]):
            guard.velum_tun.return_value = dict(guard.velum_tun.return_value, session='a' * 32)
            with self.assertRaisesRegex(RuntimeError, 'identity'):
                self.split()
        self.assertEqual(self.path.read_bytes(), original)
        guard.nft.assert_not_called()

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

    def test_managed_requires_v2_exact_hash_and_grouped_tun(self):
        for profile in ('', None, 1, 'a' * 63, 'a' * 65, 'A' * 64, 'z' * 64):
            invalid = dict(self.policy, profile=profile)
            self.refuse(encode(self.state(invalid)), listing(invalid))
        managed = dict(self.policy, profile='ab' * 32)
        self.refuse(encode(self.state(managed, version=1)), listing(managed))
        legacy = dict(managed, tun=dict(index=7, session='b' * 32))
        self.refuse(encode(self.state(legacy)), listing(legacy))
        # The profile is covered by the table marker as well as the journal.
        self.refuse(encode(self.state(managed)), listing(self.policy))

    def test_managed_recovery_cannot_drop_add_or_replace_pin(self):
        managed = dict(self.policy, profile='ab' * 32)
        target = dict(managed, nonce='d' * 32)
        for previous, pending in ((managed, dict(self.policy, nonce='d' * 32)),
                                  (self.policy, target), (managed, dict(target, profile='cd' * 32)),
                                  (managed, dict(target, endpoint='198.18.0.3')),
                                  (managed, dict(target, port=9090))):
            self.refuse(encode(self.state(previous, pending=pending)), listing(pending))
        selected = dict(target, tun=dict(index=7, session='b' * 32, group=76000))
        self.path.write_bytes(encode(self.state(managed, pending=selected)))
        guard.snapshot.return_value = listing(selected, first=20)
        result = self.manage('recover')
        self.assertTrue(result['managed'])
        self.assertEqual(result['generation'], json.loads(self.path.read_bytes())['checksum'])
        self.assertEqual(result, self.manage('status'))
        self.assertEqual(guard.read_journal()[0]['active']['policy'], selected)
        guard.nft.assert_not_called()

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
