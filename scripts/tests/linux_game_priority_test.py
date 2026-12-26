"""Offline checks for the Linux lab's reordered gaming profiles."""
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


class GamePriorityTest(unittest.TestCase):
    def test_geoip_first_keeps_games_and_changes_only_the_matching_tcp_path(self):
        ru, outside, direct = '2.16.20.1', '198.19.0.2', '198.18.0.1'
        epic = 'geoblock.epicgames.com'
        for extended in (False, True):
            with self.subTest(extended=extended):
                runs = []
                probes = Mock()

                @contextlib.contextmanager
                def policy(label, *, settings):
                    probes.reset_mock()
                    yield
                    runs.append((settings, probes.mock_calls))

                with patch.object(lab, 'check_example_dns', probes.dns):
                    lab.check_example_profiles(None, policy, probes.tcp, probes.udp,
                                               five_games=extended, reorder=True)
                files = ['games-proxy-ru-direct.json']
                if extended:
                    files.append('five-games-proxy-ru-direct.json')
                for filename, (settings, calls) in zip(files, runs, strict=True):
                    path = lab.ROOT / 'docs/examples/routing' / filename
                    rules = json.loads(path.read_text(encoding='utf-8'))['rules']
                    self.assertEqual(settings, {'routeMode': 'rules', 'rules': rules[-1:] + rules[:-1]})
                    hosts = [ru, epic, 'steamcommunity.com', 'fakeepicgames.com']
                    if extended:
                        for domain in ('riotgames.com', 'xbox.com', 'playstation.com'):
                            hosts.extend([f'cdn.{domain}', f'fake{domain}'])
                    self.assertEqual(calls, [
                        *(call.tcp(direct, ru, host) for host in hosts),
                        call.tcp(outside, outside, outside),
                        call.udp(direct, address=ru), call.udp(outside, address=outside),
                        call.dns(None, epic, ru)])


if __name__ == '__main__':
    unittest.main()
