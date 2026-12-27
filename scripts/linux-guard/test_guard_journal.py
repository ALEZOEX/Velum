"""Simulate journal races without invoking nft, ip or the privileged CLI."""
import fcntl
import hashlib
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import velum_guard as guard


class EndpointPolicy(unittest.TestCase):
    def setUp(self):
        self.args = SimpleNamespace(endpoint='fd00:19::2', port=51820, protocol='udp', interface='lab0')
        self.link = dict(ifname='lab0', ifindex=2, flags=['UP', 'LOWER_UP'], link_type='ether')
        self.route = dict(dev='lab0', prefsrc='fd00:18::1', gateway='fe80::abcd:1234')
        fake_ip = patch.object(guard, 'ip', side_effect=self.ip)
        fake_ip.start()
        self.addCleanup(fake_ip.stop)

    def ip(self, *args):
        if args == ('-d', 'link', 'show', 'dev', 'lab0'):
            return [self.link]
        self.assertEqual(args, ('-6', 'route', 'get', self.args.endpoint, 'oif', 'lab0'))
        return [self.route]

    def test_gateway_only_permits_its_own_neighbor_discovery(self):
        policy = guard.endpoint(self.args)
        self.assertEqual(policy['neighbor'], 'fe80::abcd:1234')
        self.assertEqual(policy['source'], 'fd00:18::1')
        objects = guard.rules(policy)
        self.assertEqual(len(objects), 8)
        transport = objects[4]['rule']['expr']
        self.assertIn(guard.meta('skuid', 0), transport)
        self.assertIn(guard.payload('ip6', 'saddr', 'fd00:18::1'), transport)
        self.assertIn(guard.payload('ip6', 'daddr', 'fd00:19::2'), transport)
        self.assertIn(guard.payload('udp', 'dport', 51820), transport)
        for rule, (kind, dest, target) in zip(objects[5:], (
                (135, 'ff02::1:ffcd:1234', policy['neighbor']),
                (135, policy['neighbor'], policy['neighbor']),
                (136, policy['neighbor'], policy['source']))):
            self.assertEqual(rule['rule']['expr'], [
                guard.meta('oifname', 'lab0'), guard.meta('oif', 2),
                guard.payload('ip6', 'daddr', dest), guard.payload('ip6', 'nexthdr', 58),
                guard.payload('ip6', 'hoplimit', 255), guard.payload('icmpv6', 'type', kind),
                guard.payload('icmpv6', 'code', 0), guard.payload('icmpv6', 'taddr', target),
                {'accept': None},
            ])

    def test_on_link_and_loss_of_selected_path(self):
        del self.route['gateway']
        policy = guard.endpoint(self.args)
        self.assertEqual(policy['neighbor'], policy['endpoint'])
        with patch.object(guard.socket, 'if_nameindex', return_value=[(2, 'lab0')]), \
                patch.object(guard, 'require_journal'):
            self.assertTrue(guard.report(policy, None)['uplinkPresent'])
            for change in (dict(gateway='fe80::1'), dict(prefsrc='fd00:18::3'), dict(dev='other')):
                with patch.dict(self.route, change):
                    self.assertFalse(guard.report(policy, None)['uplinkPresent'])

    def test_unusable_addresses_and_control_ports_refused(self):
        for address in ('::', '::1', 'ff02::1', 'fe80::1', 'fd00:18::2%lab0',
                        '::ffff:198.18.0.2', 'fdfe:7665:6c75::3', 'fec0::1', 'vpn.example'):
            with self.subTest(address=address), self.assertRaises(ValueError):
                guard.endpoint(SimpleNamespace(**{**vars(self.args), 'endpoint': address}))
        for port in (53, 546, 547, 853, 5353, 5355):
            with self.subTest(port=port), self.assertRaises(ValueError):
                guard.endpoint(SimpleNamespace(**{**vars(self.args), 'port': port}))

    def test_invalid_source_or_next_hop_refused(self):
        for change in (dict(gateway='ff02::1'), dict(gateway='::'), dict(gateway='::ffff:192.0.2.1'),
                       dict(gateway='fd00:18::1'), dict(prefsrc='127.0.0.1'), dict(prefsrc='::1'),
                       dict(prefsrc=self.args.endpoint), dict(type='unreachable'), dict(dev='other')):
            with self.subTest(change=change), patch.dict(self.route, change), self.assertRaises(ValueError):
                guard.endpoint(self.args)


class JournalChanges(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        # Keep the real journal parser, writer and transaction logic. Replace
        # only host identity, root ownership checks and the kernel interfaces.
        for mock in (
            patch.object(guard, 'ROOT', Path(directory.name)),
            patch.object(guard, 'TUN_ROOT', Path(directory.name) / 'tuns'),
            patch.object(guard, 'namespace', return_value='1-2'),
            patch.object(guard, 'boot', return_value='test-boot'),
            patch.object(guard, 'private_dir'),
            patch.object(guard, 'open_private', lambda path, limit: path.open('rb')),
            patch.object(guard, 'nft', self.nft),
            patch.object(guard, 'ip', side_effect=self.tun_links),
            patch.object(guard.socket, 'if_nameindex', return_value=[(2, 'lab0')]),
        ):
            mock.start()
            self.addCleanup(mock.stop)
        self.path = guard.journal_path()
        policy = dict(endpoint='198.18.0.2', interface='lab0', index=2, protocol='udp',
                      port=8443, nonce='a' * 32, tun=None)
        self.objects = self.with_handles(guard.rules(policy))
        active = dict(policy=policy, receipt=guard.digest(self.objects))
        self.state = dict(active=active, boot=guard.boot(), version=2, namespace=guard.namespace())
        self.original = self.encode(self.state)
        self.path.write_bytes(self.original)
        self.stage = None
        self.commits = []

    def tun_links(self, *args):
        self.assertEqual(args, ('-d', 'link', 'show', 'type', 'tun'))
        return []

    @staticmethod
    def with_handles(objects):
        return [{key: dict(item, handle=index) for key, item in obj.items()}
                for index, obj in enumerate(objects, 1)]

    @staticmethod
    def encode(state):
        checksum = hashlib.sha256(guard.journal_bytes(state)).hexdigest()
        return guard.journal_bytes(dict(state, checksum=checksum))

    def nft(self, lock, *args, commands=None):
        if args == ('list', 'tables', 'inet'):
            return self.objects[:1]
        if args == ('list', 'table', 'inet', guard.TABLE):
            if self.stage == 'before-commit' and self.path.read_bytes() != self.original:
                self.path.unlink()
            if self.stage == 'replace-during-read':
                self.path.write_bytes(b'changed')
            return self.objects
        if args == ('-c', '-f', '-'):
            if self.stage == 'dry-run':
                self.path.unlink()
            if self.stage == 'appeared':
                self.path.touch()
        elif args == ('-f', '-'):
            self.commits.append(commands)
            self.objects = self.with_handles([next(iter(cmd.values())) for cmd in commands if 'delete' not in cmd])
            if self.stage == 'after-commit':
                self.path.write_bytes(self.original)
        else:
            self.fail(f'unexpected nft arguments {args!r}')

    def check_lost_journal(self, stage):
        self.stage = stage
        with self.assertRaisesRegex(RuntimeError, 'journal changed'):
            guard.manage(SimpleNamespace(operation='disable'), 0)
        self.assertFalse(self.commits)
        self.assertFalse(self.path.exists())
        self.assertFalse(list(guard.ROOT.glob('.pending-*')))

    def test_loss_during_dry_run_preserves_table(self):
        self.check_lost_journal('dry-run')

    def test_gateway_change_before_commit_preserves_old_table_and_recovers(self):
        switch = SimpleNamespace(operation='set-endpoint', endpoint='fd00:19::2',
                                 interface='lab0', protocol='tcp', port=8080)
        link = dict(ifname='lab0', ifindex=2, flags=['UP', 'LOWER_UP'], link_type='ether')
        route = dict(dev='lab0', prefsrc='fd00:18::1', gateway='fe80::2')
        # The idle TUN scan must precede the initial endpoint lookup.
        with patch.object(guard, 'ip', side_effect=[[], [link], [route], [dict(route, gateway='fe80::3')]]):
            with self.assertRaisesRegex(RuntimeError, 'uplink changed'):
                guard.manage(switch, 0)
        self.assertFalse(self.commits)
        self.assertIn('pending', guard.read_journal()[0])
        self.assertEqual(guard.manage(SimpleNamespace(operation='recover'), 0)['endpoint'], '198.18.0.2')
        self.assertEqual(self.path.read_bytes(), self.original)

    def check_failed_switch(self, applied):
        switch = SimpleNamespace(operation='set-endpoint', endpoint='198.18.0.3',
                                 interface='lab0', protocol='tcp', port=8080)
        link = dict(ifname='lab0', ifindex=2, flags=['UP', 'LOWER_UP'], link_type='ether')
        route = dict(dev='lab0', prefsrc='198.18.0.1')

        def interrupted(lock, *args, commands=None):
            if args != ('-f', '-'):
                return self.nft(lock, *args, commands=commands)
            if applied:
                self.nft(lock, *args, commands=commands)
            raise OSError('lost nft reply')

        with patch.object(guard, 'nft', interrupted), patch.object(
                guard, 'ip', side_effect=[[], [link], [route], []]):
            with self.assertRaisesRegex(RuntimeError, 'run recover: lost nft reply'):
                guard.manage(switch, 0)
        state, pending = guard.read_journal()
        self.assertEqual(state['active'], self.state['active'])
        self.assertEqual(state['pending']['endpoint'], switch.endpoint)
        recover = SimpleNamespace(operation='recover')
        with self.assertRaisesRegex(RuntimeError, 'unfinished transaction'):
            guard.manage(switch, 0)
        # Even an exact match cannot establish ownership across boots.
        with patch.object(guard, 'boot', return_value='next-boot'):
            with self.assertRaisesRegex(RuntimeError, 'journal identity'):
                guard.manage(recover, 0)
        self.assertEqual(self.path.read_bytes(), pending)

        expected = state['pending'] if applied else state['active']['policy']
        for operation in (recover, SimpleNamespace(operation='status')):
            result = guard.manage(operation, 0)
            self.assertEqual(result['state'], 'locked')
            self.assertEqual(result['endpoint'], expected['endpoint'])
        self.assertNotIn('pending', guard.read_journal()[0])
        self.assertEqual(len(self.commits), int(applied))

    def test_failed_switch_recovers_original_filter_only_on_same_boot(self):
        self.check_failed_switch(applied=False)

    def test_lost_switch_reply_recovers_new_filter_only_on_same_boot(self):
        self.check_failed_switch(applied=True)

    def test_clean_reboot_reports_disabled_without_reinstalling_rules(self):
        self.path.unlink()
        self.objects = []
        with patch.object(guard, 'boot', return_value='next-boot'):
            for operation in ('status', 'recover'):
                self.assertEqual(guard.manage(SimpleNamespace(operation=operation), 0), {'state': 'disabled'})
        self.assertFalse(self.commits)
        self.assertFalse(self.path.exists())

    def test_reboot_without_journal_cannot_adopt_or_remove_existing_table(self):
        self.path.unlink()
        with patch.object(guard, 'boot', return_value='next-boot'):
            for operation in ('recover', 'disable', 'enable'):
                with self.subTest(operation=operation), self.assertRaisesRegex(
                        RuntimeError, 'ownership journal'):
                    guard.manage(SimpleNamespace(operation=operation), 0)
        self.assertFalse(self.commits)
        self.assertFalse(self.path.exists())

    def test_loss_before_commit_preserves_table(self):
        self.check_lost_journal('before-commit')

    def test_change_during_pending_sync_is_not_overwritten(self):
        with patch.object(guard.os, 'fsync', side_effect=lambda fd: self.path.write_bytes(b'changed')):
            with self.assertRaisesRegex(RuntimeError, 'journal changed'):
                guard.manage(SimpleNamespace(operation='disable'), 0)
        self.assertFalse(self.commits)
        self.assertEqual(self.path.read_bytes(), b'changed')
        self.assertFalse(list(guard.ROOT.glob('.pending-*')))

    def test_replacement_after_disable_is_not_unlinked(self):
        self.stage = 'after-commit'
        with self.assertRaisesRegex(RuntimeError, 'journal changed') as error:
            guard.manage(SimpleNamespace(operation='disable'), 0)
        self.assertNotIn('run recover', str(error.exception))
        self.assertEqual(len(self.commits), 1)
        self.assertEqual(self.path.read_bytes(), self.original)

    def test_recover_preserves_replacement(self):
        self.path.write_bytes(self.encode(dict(self.state, pending=None)))
        self.stage = 'replace-during-read'
        with self.assertRaisesRegex(RuntimeError, 'journal changed'):
            guard.manage(SimpleNamespace(operation='recover'), 0)
        self.assertFalse(self.commits)
        self.assertEqual(self.path.read_bytes(), b'changed')
        self.assertFalse(list(guard.ROOT.glob('.pending-*')))

    def test_status_refuses_stale_journal(self):
        self.stage = 'replace-during-read'
        with self.assertRaisesRegex(RuntimeError, 'journal changed'):
            guard.manage(SimpleNamespace(operation='status'), 0)
        self.assertFalse(self.commits)

    def test_enable_preserves_newly_appeared_file(self):
        self.path.unlink()
        self.objects = []
        self.stage = 'appeared'
        with patch.object(guard, 'endpoint', return_value=self.state['active']['policy'].copy()):
            with self.assertRaisesRegex(RuntimeError, 'journal changed'):
                guard.manage(SimpleNamespace(operation='enable'), 0)
        self.assertFalse(self.commits)
        self.assertEqual(self.path.read_bytes(), b'')

    def test_disable_holds_lease_through_commit_and_releases_it(self):
        folder = guard.TUN_ROOT / 'net-1-2'
        folder.mkdir(parents=True)
        phases = []
        with (folder / 'lock').open('xb') as contender:
            def ensure_locked(lock, *args, commands=None):
                if commands:
                    phases.append(args)
                    with self.assertRaises(BlockingIOError):
                        fcntl.flock(contender, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return self.nft(lock, *args, commands=commands)
            with patch.object(guard, 'nft', ensure_locked):
                guard.manage(SimpleNamespace(operation='disable'), 0)
            fcntl.flock(contender, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertEqual(phases, [('-c', '-f', '-'), ('-f', '-')])

    def test_disable_rechecks_a_lease_created_during_dry_run(self):
        folder = guard.TUN_ROOT / 'net-1-2'
        def acquire_during_dry_run(lock, *args, commands=None):
            if args == ('-c', '-f', '-'):
                folder.mkdir(parents=True)
                owner = (folder / 'lock').open('xb')
                self.addCleanup(owner.close)
                fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return self.nft(lock, *args, commands=commands)
        with patch.object(guard, 'nft', acquire_during_dry_run), self.assertRaisesRegex(
                RuntimeError, 'disconnect'):
            guard.manage(SimpleNamespace(operation='disable'), 0)
        self.assertFalse(self.commits)
        self.assertEqual(guard.manage(SimpleNamespace(operation='recover'), 0)['state'], 'locked')
        self.assertEqual(self.path.read_bytes(), self.original)

    def test_renamed_tun_found_on_recheck_preserves_guard(self):
        renamed = dict(ifname='renamed0', ifalias='velum:' + 'b' * 32)
        guard.ip.side_effect = [[], [renamed]]
        with self.assertRaisesRegex(RuntimeError, 'disconnect'):
            guard.manage(SimpleNamespace(operation='disable'), 0)
        self.assertFalse(self.commits)
        self.assertEqual(guard.manage(SimpleNamespace(operation='recover'), 0)['state'], 'locked')
        self.assertEqual(self.path.read_bytes(), self.original)

    def test_disable_preserves_chain_added_during_last_tun_scan(self):
        def scan(*args):
            if self.path.read_bytes() != self.original:
                self.objects = [*self.objects, {'chain': {'name': 'foreign', 'handle': 7}}]
            return self.tun_links(*args)

        guard.ip.side_effect = scan
        with self.assertRaisesRegex(RuntimeError, 'table changed during preparation'):
            guard.manage(SimpleNamespace(operation='disable'), 0)
        self.assertFalse(self.commits)
        self.assertIn('pending', guard.read_journal()[0])
        with self.assertRaisesRegex(RuntimeError, 'differs from both'):
            guard.manage(SimpleNamespace(operation='recover'), 0)

    def test_unchanged_disable(self):
        unrelated = [dict(ifname='other0', ifalias='foreign'), dict(ifname='other1')]
        guard.ip.side_effect = [unrelated, unrelated]
        self.assertEqual(guard.manage(SimpleNamespace(operation='disable'), 0), {'state': 'disabled'})
        self.assertEqual(self.commits, [[{'delete': {'table': {'family': 'inet', 'handle': 1}}}]])
        self.assertFalse(self.path.exists())


if __name__ == '__main__':
    unittest.main()
