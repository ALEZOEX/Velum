"""Offline checks for the Linux lab's optional routing examples."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, call, patch


path = Path(__file__).resolve().parents[1] / 'test-linux-network.py'
spec = importlib.util.spec_from_file_location('lab', path)
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class GameProfilesTest(unittest.TestCase):
    def test_examples_require_offline_api_import_and_reach_isolated_child(self):
        with patch.object(lab.sys, 'platform', 'linux'), patch.object(lab, 'XRAY', Mock()), \
                patch.object(lab.os, 'readlink', return_value='host'), patch.object(lab.subprocess, 'run') as run, \
                patch.object(lab, 'isolated') as isolated, contextlib.redirect_stderr(io.StringIO()):
            for args in ([], ['--geo-dir', '.'], ['--import-geo-api']):
                with self.assertRaises(SystemExit) as error:
                    lab.main(['--example-profiles', *args])
                self.assertEqual(error.exception.code, 2)
            run.assert_not_called()
            isolated.assert_not_called()
            lab.main(['--example-profiles', '--geo-dir', '.', '--import-geo-api', '--game-geosite', 'riot'])
            command = run.call_args.args[0]
            self.assertIn('--net', command)
            lab.main(command[command.index('--isolated'):])
            isolated.assert_called_once_with(0, Path.cwd(), False, 0, ['riot'],
                                             import_geo_api=True, example_profiles=True)

    def test_profiles_keep_documented_order_and_change_only_game_tcp_path(self):
        settings_seen = []

        @contextlib.contextmanager
        def policy(label, *, settings):
            settings_seen.append(settings)
            yield

        tcp, udp = Mock(), Mock()
        with patch.object(lab, 'check_example_dns') as dns:
            lab.check_example_profiles(None, policy, tcp, udp)
        expected = []
        for filename in ('ru-direct.json', 'games-proxy-ru-direct.json'):
            profile = json.loads((lab.ROOT / 'docs/examples/routing' / filename).read_text(encoding='utf-8'))
            expected.append({'routeMode': 'rules', 'rules': profile['rules']})
        self.assertEqual(settings_seen, expected)
        ru, outside, direct = '2.16.20.1', '198.19.0.2', '198.18.0.1'
        for index, peer in enumerate((direct, ru)):
            self.assertEqual(tcp.call_args_list[index * 5:(index + 1) * 5], [
                call(direct, ru, ru), call(peer, ru, 'geoblock.epicgames.com'),
                call(peer, ru, 'steamcommunity.com'), call(direct, ru, 'fakeepicgames.com'),
                call(outside, outside, outside)])
        self.assertEqual(udp.call_args_list, [call(direct, address=ru), call(outside, address=outside)] * 2)
        self.assertEqual(dns.call_args_list, [call(None, 'geoblock.epicgames.com', ru)] * 2)

    def test_extra_domains_change_path_only_in_the_five_service_example(self):
        hits = {}

        @contextlib.contextmanager
        def policy(label, *, settings):
            nonlocal current
            current = hits[label.split()[0]] = {}
            yield

        current = None
        with patch.object(lab, 'check_example_dns'):
            lab.check_example_profiles(None, policy,
                                       lambda source, _, host: current.update({host: source}),
                                       Mock(), five_games=True)
        self.assertEqual(len(hits), 3)
        for filename, table in hits.items():
            peer = '2.16.20.1' if filename == 'five-games-proxy-ru-direct.json' else '198.18.0.1'
            for name in ('riotgames.com', 'xbox.com', 'playstation.com'):
                self.assertEqual(table['cdn.' + name], peer)
                self.assertEqual(table['fake' + name], '198.18.0.1')

    def test_dns_requires_fresh_proxied_receipt_even_with_correct_answer(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(lab.socket, 'socket') as socket:
            folder = Path(tmp)
            host, ru = 'geoblock.epicgames.com', '2.16.20.1'
            log = folder / 'doh.log'
            question = (lab.dns_name(host) + b'\x00\x01\x00\x01').hex()
            receipt = f'{question} /dns-query 1.1.1.1\n'
            log.write_text(receipt)
            dns = socket.return_value.__enter__.return_value
            header = b'EX' + lab.struct.pack('!HHHHH', 0x8180, 1, 1, 0, 0)
            record = b'\xc0\x0c' + lab.struct.pack('!HHIH', 1, 1, 30, 4) + lab.ipaddress.ip_address(ru).packed
            dns.recv.return_value = header + bytes.fromhex(question) + record
            for event in ('', f'{question} /dns-query 198.18.0.1\n', receipt * 2, receipt):
                dns.sendto.side_effect = lambda *_: log.write_text(log.read_text() + event)
                with self.subTest(event=event):
                    with contextlib.nullcontext() if event == receipt else self.assertRaises(AssertionError):
                        lab.check_example_dns(folder, host, ru)


if __name__ == '__main__':
    unittest.main()
