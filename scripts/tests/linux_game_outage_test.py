"""Offline checks for physical egress evidence during a proxy outage."""
import contextlib
import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch


path = Path(__file__).resolve().parents[1] / 'test-linux-network.py'
spec = importlib.util.spec_from_file_location('lab', path)
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


def snapshot(proxy, direct):
    return json.dumps({'nftables': [{'metainfo': {}}, *[
        {'rule': {'expr': [{'counter': {'packets': count}}]}} for count in (proxy, direct)]]})


class GameOutageTest(unittest.TestCase):
    def setUp(self):
        self.policy = Mock(return_value=contextlib.nullcontext())
        self.tcp = Mock(side_effect=[None, TimeoutError(), None] * 2)
        self.samples = iter([snapshot(0, 5), snapshot(2, 5)] * 2)
        self.run = Mock(side_effect=lambda *cmd: next(self.samples) if '-j' in cmd else '')
        self.isolation = Mock()
        mocks = patch.multiple(lab, require_isolation=self.isolation, run=self.run)
        mocks.start()
        self.addCleanup(mocks.stop)

    def test_isolation_failure_precedes_policy_and_nft(self):
        self.isolation.side_effect = RuntimeError('missing namespace')
        with self.assertRaises(RuntimeError):
            lab.check_game_outage(self.policy, self.tcp)
        self.run.assert_not_called()
        self.policy.assert_not_called()

    def test_fresh_policy_and_numeric_controls_for_both_names(self):
        lab.check_game_outage(self.policy, self.tcp)
        ru, direct = '2.16.20.1', '198.18.0.1'
        control = call(direct, ru, ru)
        self.assertEqual(self.tcp.call_args_list, [
            control, call(None, ru, 'geoblock.epicgames.com'), control,
            control, call(None, ru, 'steamcommunity.com'), control])
        self.assertEqual(self.policy.call_count, 2)
        for request in self.policy.call_args_list:
            self.assertEqual(request.kwargs['settings']['rules'], [
                {'type': 'geosite', 'value': name, 'action': 'proxy'} for name in ('steam', 'epicgames')
            ] + [{'type': 'geoip', 'value': 'ru', 'action': 'direct'}])

    def test_extended_outage_uses_the_five_service_rules(self):
        self.samples = iter([snapshot(0, 3), snapshot(2, 3)] * 3)
        self.tcp.side_effect = [None, TimeoutError(), None] * 3
        lab.check_game_outage(self.policy, self.tcp, extended=True)
        self.assertEqual([args.args[2] for args in self.tcp.call_args_list[1::3]],
                         ['cdn.riotgames.com', 'cdn.xbox.com', 'cdn.playstation.com'])
        for request in self.policy.call_args_list:
            self.assertEqual(request.kwargs['settings']['rules'], [
                {'type': 'geosite', 'value': name, 'action': 'proxy'}
                for name in ('epicgames', 'steam', 'riot', 'xbox', 'playstation')
            ] + [{'type': 'geoip', 'value': 'ru', 'action': 'direct'}])

    def test_timeout_cannot_hide_leak_or_missing_evidence(self):
        for before, after in [((0, 5), (1, 6)), ((1, 5), (1, 5)), ((0, 0), (1, 0))]:
            with self.subTest(before=before, after=after):
                self.samples = iter([snapshot(*before), snapshot(*after)])
                self.tcp.side_effect = [None, TimeoutError()]
                with self.assertRaises(AssertionError):
                    lab.check_game_outage(self.policy, self.tcp)
                self.assertEqual(self.run.call_args, call('nft', 'delete', 'table', 'ip', 'game_outage'))


if __name__ == '__main__':
    unittest.main()
