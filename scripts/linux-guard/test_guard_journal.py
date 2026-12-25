"""Simulate journal races without invoking nft, ip or the privileged CLI."""
import hashlib
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import velum_guard as guard


class JournalChanges(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        # Keep the real journal parser, writer and transaction logic. Replace
        # only host identity, root ownership checks and the kernel interfaces.
        for mock in (
            patch.object(guard, 'ROOT', Path(directory.name)),
            patch.object(guard, 'namespace', return_value='1-2'),
            patch.object(guard, 'boot', return_value='test-boot'),
            patch.object(guard, 'private_dir'),
            patch.object(guard, 'open_private', lambda path, limit: path.open('rb')),
            patch.object(guard, 'nft', self.nft),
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

    def test_unchanged_disable(self):
        self.assertEqual(guard.manage(SimpleNamespace(operation='disable'), 0), {'state': 'disabled'})
        self.assertEqual(self.commits, [[{'delete': {'table': {'family': 'inet', 'handle': 1}}}]])
        self.assertFalse(self.path.exists())


if __name__ == '__main__':
    unittest.main()
