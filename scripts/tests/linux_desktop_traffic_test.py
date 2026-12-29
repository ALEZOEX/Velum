"""Static and mocked checks only. No listener or namespace is created."""
import importlib.util
from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock, patch

DATA = Path(__file__).parents[1] / 'testdata'
spec = importlib.util.spec_from_file_location('traffic', DATA / 'linux-desktop-traffic.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
LINK = runpy.run_path(str(DATA / 'linux-desktop-subscription.py'))['LINKS'][1]
FAILURE = lab.UI['Failure']
PROBE = Path(lab.UI['PROBE'])


class TrafficTest(unittest.TestCase):
    def test_south_tls_transport_and_only_echo_destination(self):
        for name in ('ECHO', 'CLIENT'):
            compile(getattr(lab, name), name, 'exec')
        cfg = lab.server_config(LINK)
        inbound, = cfg['inbounds']
        self.assertEqual((inbound['listen'], inbound['port']), ('192.0.2.1', 443))
        stream = inbound['streamSettings']
        self.assertEqual((stream['network'], stream['security']), ('xhttp', 'tls'))
        self.assertEqual(stream['xhttpSettings'], dict(host='edge.invalid', path='/stream', mode='auto'))
        self.assertEqual(cfg['outbounds'][0]['settings']['finalRules'],
                         [dict(action='allow', ip=['198.19.0.2/32'], port='8080')])
        for bad in ('front2.invalid', '192.0.2.1', 'stream-up', 'edge.invalid'):
            with self.subTest(field=bad), self.assertRaises(FAILURE):
                lab.server_config(LINK.replace(bad, 'wrong'))

    def test_isolation_and_init_required_before_mutation(self):
        for isolated in (False, True):
            with patch.dict(lab.UI, check_isolation=Mock(
                    side_effect=None if isolated else FAILURE('unsafe'))), \
                    patch.object(lab.os, 'getpid', return_value=2), \
                    patch.object(lab, 'process') as child, \
                    patch.object(lab.shutil, 'copyfile') as copy, self.assertRaises(FAILURE):
                with lab.traffic(Path('/tmp/bundle/velum'), LINK, PROBE):
                    self.fail()
            child.assert_not_called()
            copy.assert_not_called()

    def test_no_veth_before_distinct_verified_namespace(self):
        child = Mock(pid=20)
        child.poll.return_value = None
        with patch.object(Path, 'samefile', return_value=True), \
                patch.object(lab, 'command') as command, \
                patch.object(lab, 'wait', side_effect=lambda p, _, check: lab.require(check(), 'same')), \
                self.assertRaisesRegex(FAILURE, 'same'):
            lab.configure(child)
        command.assert_not_called()
        with patch.object(Path, 'samefile', return_value=False), self.assertRaises(FAILURE):
            lab.peer_namespace(child)

    def simulate(self, mode, sources, *, corrupt=False, duplicate=False):
        journal = Mock()
        journal.read_text.return_value = ''
        server = Mock()
        server.poll.return_value = None
        calls = []

        def exchange(argv, **kwargs):
            target, proto, nonce = argv[-3:]
            self.assertEqual(target, '198.19.0.2')
            source = sources[len(calls) // 2]
            calls.append((argv[0], proto, nonce))
            record = f'{proto} {"stale" if corrupt else nonce} {source}\n'
            journal.read_text.return_value += record * (2 if duplicate else 1)
            return Mock(returncode=0)

        with patch.object(lab, 'snapshot', return_value=[]), \
                patch.object(lab.socket, 'if_nameindex', return_value=[]), \
                patch.dict(lab.NETWORK, check_tun_routes=Mock()), \
                patch.object(lab.subprocess, 'run', side_effect=exchange):
            traffic = lab.Traffic(PROBE, journal, server)
            traffic.check(mode)
            traffic.clean()
        self.assertEqual([(exe, proto) for exe, proto, _ in calls],
                         [(exe, proto) for exe in (PROBE, lab.sys.executable)
                          for proto in ('tcp', 'udp')])
        self.assertEqual(len({nonce for _, _, nonce in calls}), 4)

    def test_packet_matrix_and_negative_controls(self):
        direct, proxy = '198.18.0.1', '198.19.0.2'
        with patch('builtins.print'):
            self.simulate('direct', [direct, proxy])
            self.simulate('only', [proxy, direct])
            self.simulate('provider', [proxy, proxy])
            for sources, flags in (([direct, proxy], {}), ([proxy, direct], {}),
                                   ([proxy, proxy], dict(corrupt=True)),
                                   ([proxy, proxy], dict(duplicate=True))):
                with self.subTest(sources=sources, flags=flags), self.assertRaises(FAILURE):
                    self.simulate('provider', sources, **flags)

    def test_clean_rejects_residual_interface_or_rules(self):
        for interfaces, routes in (([(3, 'velum0')], []), ([], ['stale rule'])):
            with patch.object(lab, 'snapshot', side_effect=[[], routes]), \
                    patch.object(lab.socket, 'if_nameindex', side_effect=[[], interfaces]), \
                    patch.object(lab, 'wait', side_effect=lambda p, _, check: lab.require(check(), 'leak')), \
                    self.assertRaisesRegex(FAILURE, 'leak'):
                lab.Traffic(PROBE, Mock(), Mock()).clean()


if __name__ == '__main__':
    unittest.main()
