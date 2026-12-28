"""Offline negative checks for the hosted WireGuard/Wintun fixture."""
import hashlib
from itertools import product
import json
import os
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_wireguard_tun as probe
from windows_wireguard_tun import runtime, wg


class WireGuardTunTest(unittest.TestCase):
    def test_outer_transport_counts_exclude_keepalives_and_invalid_handshakes(self):
        front = Mock(getsockname=lambda: (wg.LOCAL, 30100))
        back = Mock(getpeername=lambda: (wg.LOCAL, 30101))
        lab = wg.Fixture(front, back, Mock(), [], ('private', 'public'))

        def frame(kind, size):
            return struct.pack('<I', kind) + bytes(size - 4)

        def relay(outgoing, incoming):
            front.recvfrom.return_value = (outgoing, (wg.LOCAL, 30102))
            back.recvfrom.return_value = (incoming, (wg.LOCAL, 30101))
            front.send.return_value = len(incoming)
            back.send.return_value = len(outgoing)
            with patch.object(lab.stop, 'is_set', side_effect=[False, True]), \
                    patch.object(wg.select, 'select', return_value=([front, back], [], [])):
                lab.relay()
            self.assertFalse(lab.failed)

        relay(frame(1, 147), frame(2, 91))
        self.assertFalse(lab.initiation or lab.response)
        relay(frame(1, 148), frame(2, 92))
        self.assertTrue(lab.initiation and lab.response)
        relay(frame(4, 32), frame(4, 32))
        self.assertEqual((lab.data_sent, lab.data_received), (0, 0))
        relay(frame(4, 96), frame(4, 128))
        self.assertEqual((lab.data_sent, lab.data_received), (1, 1))

    def test_refuse_other_jobs_and_non_disposable_hosts_before_build_or_network(self):
        for env in ({}, {'GITHUB_JOB': 'wireguard-tun'}, {'GITHUB_JOB': 'wfp', 'VELUM_WG_VM': 'disposable-hosted'}):
            with patch.dict(os.environ, env, clear=True), patch.object(runtime, 'check_vm') as guard, \
                    self.assertRaises(RuntimeError):
                probe.run()
            guard.assert_not_called()
        with patch.dict(os.environ, GITHUB_JOB='wireguard-tun', VELUM_WG_VM='disposable-hosted'), \
                patch.object(runtime, 'check_vm'), patch.object(runtime, 'powershell', return_value=False), \
                self.assertRaisesRegex(RuntimeError, 'Server 2025'):
            probe.check_host()

    def test_owner_lab_requires_manual_job_and_clean_elevated_host(self):
        env = dict(GITHUB_ACTIONS='true', RUNNER_ENVIRONMENT='github-hosted', RUNNER_OS='Windows',
                   RUNNER_ARCH='X64', GITHUB_EVENT_NAME='workflow_dispatch', GITHUB_REF='refs/heads/main',
                   GITHUB_WORKFLOW='Windows owner lab', GITHUB_JOB='owner-lab', VELUM_OWNER_VM='disposable-hosted')
        with patch.object(sys, 'platform', 'win32'), patch.object(probe.ctypes, 'windll', create=True) as dll, \
                patch.object(runtime, 'powershell') as ps, patch.dict(os.environ, env, clear=True):
            for key, value in env.items():
                with self.subTest(key=key), patch.dict(os.environ, {key: value + '-other'}), \
                        self.assertRaisesRegex(RuntimeError, 'manual hosted'):
                    probe.run(owner_lab=True)
            with self.assertRaisesRegex(RuntimeError, 'WireGuard job'):
                probe.run()
            admin = dll.shell32.IsUserAnAdmin
            admin.assert_not_called()
            admin.return_value = False
            with self.assertRaisesRegex(RuntimeError, 'elevated'):
                probe.run(owner_lab=True)
            ps.assert_not_called()
            admin.return_value = True
            ps.return_value = False
            with self.assertRaisesRegex(RuntimeError, 'pre-existing'):
                probe.run(owner_lab=True)
            ps.side_effect = [True, False]
            with self.assertRaisesRegex(RuntimeError, 'Server 2025'):
                probe.run(owner_lab=True)
            self.assertIn(r'*\sing-box*.exe', ps.call_args.args[0])

    def test_lab_requires_tagged_image_and_writes_own_evidence_after_cleanup(self):
        digest = hashlib.sha256(b'lab').hexdigest()
        state = dict(routes=['3|0.0.0.0/0|10.0.0.1|20|10'], dns=['3|2|'], source=[], source6=[], adapter=[])
        with tempfile.TemporaryDirectory() as temp, patch.dict(
                os.environ, RUNNER_TEMP=temp, VELUM_WG_SHA256=digest, VELUM_OWNER_SHA256='bad',
                GITHUB_SHA='commit', GITHUB_RUN_ID='1', GITHUB_RUN_ATTEMPT='2'), \
                patch.object(probe, 'check_host') as host, patch.object(probe.subprocess, 'check_output') as version, \
                patch.object(runtime, 'snapshot', return_value=state), patch.object(runtime, 'wait_for_baseline') as cleanup, \
                patch.object(probe, 'exercise', return_value=[]) as exercise, patch('builtins.print'):
            core = Path(temp).resolve() / 'velum-owner-lab/sing-box-owner-lab.exe'
            core.parent.mkdir()
            core.write_bytes(b'lab')
            with self.assertRaisesRegex(RuntimeError, 'changed after build'):
                probe.run(owner_lab=True)
            version.assert_not_called()
            os.environ['VELUM_OWNER_SHA256'] = digest
            version.return_value = '\tbuild\t-tags=with_gvisor,velum_owner_lab_fake\n'
            with self.assertRaisesRegex(RuntimeError, 'build tag'):
                probe.run(owner_lab=True)
            version.assert_called_once_with(['go', 'version', '-m', core], text=True, timeout=10)
            exercise.assert_not_called()
            report = Path(temp) / 'velum-owner-lab.json'
            version.side_effect = ['\tbuild\t-tags=with_gvisor,velum_owner_lab\n', '1.12.12'] * 3
            cleanup.side_effect = [RuntimeError('dirty'), None]
            with self.assertRaisesRegex(RuntimeError, 'dirty'):
                probe.run(owner_lab=True)
            self.assertFalse(report.exists())
            exercise.assert_called_once()
            cleanup.side_effect = None
            cleanup.reset_mock()
            exercise.side_effect = [['original'], RuntimeError('selected failed')]
            with self.assertRaisesRegex(RuntimeError, 'selected failed'):
                probe.run(owner_lab=True)
            self.assertEqual(cleanup.call_count, 2)
            self.assertFalse(report.exists())
            host.reset_mock()
            exercise.reset_mock()
            exercise.side_effect = [['original'], ['selected']]
            probe.run(owner_lab=True)
            self.assertEqual(host.call_count, 3)
            self.assertTrue(all(call.kwargs == {'owner_lab': True} for call in host.call_args_list))
            self.assertEqual(exercise.call_args.args[0], core)
            self.assertEqual([c.kwargs for c in exercise.call_args_list],
                             [dict(owner_lab=True), dict(owner_lab=True, selected=True)])
            evidence = json.loads(report.read_text())
            self.assertEqual(evidence['flows'], ['original'])
            self.assertEqual(evidence['selected_flows'], ['selected'])
            self.assertIn('owner lab core', json.loads(report.read_text())['scope'])
            self.assertFalse((Path(temp) / 'velum-wg-runtime.json').exists())

    def test_only_on_link_sources_and_destinations_reach_userspace_peer(self):
        ports = [(10001, 10002), (10003, 10004)]
        settings = probe.config((wg.LOCAL, 18000), ('private', 'public'), ports)
        self.assertNotIn('dns', settings)
        self.assertEqual(settings['outbounds'], [dict(type='direct', tag='direct')])
        inbound, = settings['inbounds']
        self.assertEqual(inbound, dict(type='tun', tag='probe', interface_name='Velum-CI',
                                       address=['192.0.2.1/30', '2001:db8:19::1/126'], stack='gvisor',
                                       mtu=1500, auto_route=False, strict_route=False))
        endpoint, = settings['endpoints']
        self.assertFalse(endpoint['system'])
        self.assertEqual(endpoint['peers'], [dict(address='127.0.0.1', port=18000, public_key='public',
                                                  allowed_ips=['192.0.2.1/32', '2001:db8:18::1/128'])])
        self.assertEqual(settings['route']['final'], 'wg')
        rules = settings['route']['rules']
        self.assertEqual(len(rules), 7)
        for direct, proxy in ((rules[0], rules[1]), (rules[2], rules[3])):
            self.assertEqual(proxy['process_name'], ['python.exe'])
            self.assertEqual(direct, dict(proxy, process_name=['pythonw.exe'], outbound='direct',
                                          override_address='127.0.0.1'))
        rules = [rules[1], rules[3], *rules[4:]]
        self.assertEqual(rules[-1], {'action': 'reject'})
        for i, rule in enumerate(rules[:-1]):
            self.assertEqual(rule['network'], ('tcp', 'udp')[i % 2])
            self.assertEqual(rule['ip_cidr'], [('192.0.2.2/32', '2001:db8:19::2/128')[i // 2]])
            self.assertEqual(rule['source_ip_cidr'], [('192.0.2.1/32', '2001:db8:19::1/128')[i // 2]])
            self.assertEqual((rule['inbound'], rule['port'], rule['outbound']), ('probe', 18080, 'wg'))
            self.assertEqual(rule['override_address'], ('192.0.2.1', '2001:db8:18::1')[i // 2])
            self.assertEqual(rule['override_port'], 10001 + i)
        lab = probe.config((wg.LOCAL, 18000), ('private', 'public'), ports, owner_lab=True)
        split = lab['route']['rules']
        self.assertEqual(len(split), 9)
        self.assertEqual(split[-1], {'action': 'reject'})
        for i, rule in enumerate(rules[:-1]):
            direct, proxy = split[2*i:2*i+2]
            self.assertEqual(proxy, dict(rule, process_name=['python.exe']))
            self.assertEqual(direct, dict(rule, process_name=['pythonw.exe'], outbound='direct',
                                          override_address=('127.0.0.1', '::1')[i // 2]))
        for relay in [('10.0.0.4', 18000), ('127.0.0.1', 53)]:
            with self.assertRaises(RuntimeError):
                probe.config(relay, ('a', 'b'), ports)

    def test_require_exact_process_images_parents_and_socket_owners(self):
        core = Path('runtime/sing-box.exe')
        child = Mock(pid=1, poll=lambda: None)
        lab = Mock(server=Mock(pid=2, poll=lambda: None), server_port=12345, failed=False)
        lab.front.getpeername.return_value = (wg.LOCAL, 12346)
        origin = Mock(getsockname=lambda: (wg.LOCAL, 12347))
        processes = [dict(pid=i, parent=os.getpid(), path=str(core)) for i in (1, 2)]
        state = dict(processes=processes, listeners=[], client=[1], server=[2], source=[2])
        with patch.object(runtime, 'powershell', return_value=state) as ps:
            args = (core, child, lab, 'tcp', (wg.LOCAL, 12348), origin)
            probe.check_owners(*args)
            with self.assertRaises(RuntimeError):
                probe.check_owners(*args, direct=True)
            ps.return_value = dict(state, source=[1])
            probe.check_owners(*args, direct=True)
            for change in (dict(listeners=None), dict(listeners=[53]), dict(client=[1, 2]), dict(server=[]), dict(source=[1]),
                           dict(processes=processes[:1]), dict(processes=[processes[0], dict(processes[1], parent=0)]),
                           dict(processes=[dict(processes[0], path='other/sing-box.exe'), processes[1]])):
                ps.return_value = dict(state, **change)
                with self.subTest(change=change), self.assertRaises(RuntimeError):
                    probe.check_owners(*args)

            candidate = core.with_name(probe.LAB_IMAGE)
            ps.return_value = state
            with self.assertRaisesRegex(RuntimeError, 'core image'):
                probe.check_owners(candidate, *args[1:])
            ps.return_value = dict(state, processes=[dict(p, path=str(candidate)) for p in processes])
            probe.check_owners(candidate, *args[1:])
            self.assertIn("Name='sing-box-owner-lab.exe'", ps.call_args.args[0])

    def test_direct_process_must_own_socket_and_remain_alive(self):
        image = Path('runtime/pythonw.exe')
        sender = Mock(pid=3, poll=lambda: None)
        state = dict(owners=[3], path=str(image), parent=os.getpid())
        with patch.object(runtime, 'powershell', return_value=state) as ps:
            for link, proto in product(probe.LINKS, ('tcp', 'udp')):
                ps.return_value = state
                probe.check_sender(proto, link, 30001, image, sender)
                self.assertIn(f'-LocalAddress {link[0]} -LocalPort 30001', ps.call_args.args[0])
                if proto == 'tcp':
                    self.assertIn(f'-RemoteAddress {link[1]} -RemotePort 18080', ps.call_args.args[0])
                for change in (dict(owners=[]), dict(owners=[3, 5]), dict(owners=[4]),
                               dict(path='runtime/python.exe'), dict(parent=0)):
                    ps.return_value = dict(state, **change)
                    with self.subTest(link=link, proto=proto, change=change), self.assertRaises(RuntimeError):
                        probe.check_sender(proto, link, 30001, image, sender)
            sender.poll = Mock(side_effect=[None, 1])
            ps.return_value = state
            with self.assertRaises(RuntimeError):
                probe.check_sender('udp', probe.LINKS[0], 30001, image, sender)

    def test_direct_datagram_requires_new_port_and_fresh_roundtrip(self):
        for port, data, status in ((30002, b'new', 0), (30001, b'new', 0),
                                   (30002, b'old', 0), (30002, b'new', 3)):
            with self.subTest(port=port, data=data, status=status), \
                    patch.object(probe.subprocess, 'Popen') as launch, patch.object(probe, 'check_sender'), \
                    patch.object(probe, 'check_owners') as owners, \
                    patch.object(probe.secrets, 'token_bytes', side_effect=[b'new', b'reply']):
                origin, source = Mock(), (wg.LOCAL, 30100)
                origin.recvfrom.return_value = (struct.pack('!H', port) + data, source)
                origin.sendto.return_value = 5
                sender = launch.return_value.__enter__.return_value
                sender.wait.return_value = status
                args = (Path('sing-box.exe'), Mock(), Mock(), 17, probe.LINKS[0], 'udp', origin, 30001)
                if port == 30001 or data != b'new' or status:
                    with self.assertRaises(RuntimeError):
                        probe.direct_exchange(*args)
                else:
                    probe.direct_exchange(*args)
                    owners.assert_called_once_with(*args[:3], 'udp', source, origin, direct=True)
                    origin.sendto.assert_called_once_with(b'reply', source)

    def test_direct_tcp_reads_fragmented_challenge_and_stops_stalled_child(self):
        for timeout in (False, True):
            with self.subTest(timeout=timeout), patch.object(probe.subprocess, 'Popen') as launch, \
                    patch.object(probe, 'check_sender') as check_sender, patch.object(probe, 'check_owners') as owners, \
                    patch.object(probe.secrets, 'token_bytes', side_effect=[b'new', b'reply']):
                origin, source, conn = Mock(), ('::1', 30100, 0, 0), MagicMock()
                origin.accept.return_value = conn, source
                conn.recv.side_effect = [struct.pack('!H', 30002), b'n', b'ew']
                sender = launch.return_value.__enter__.return_value
                sender.wait.return_value = 0
                sender.poll.return_value = None if timeout else 0
                args = (Path('sing-box.exe'), Mock(), Mock(), 17, probe.LINKS[1], 'tcp', origin, 30001)
                if timeout:
                    origin.accept.side_effect = TimeoutError()
                    with self.assertRaisesRegex(RuntimeError, 'No direct tcp'):
                        probe.direct_exchange(*args)
                    sender.kill.assert_called_once_with()
                    sender.wait.assert_called_once_with(timeout=10)
                    owners.assert_not_called()
                else:
                    probe.direct_exchange(*args)
                    self.assertEqual(launch.call_args.args[0][4:8], ['tcp', '17', *probe.LINKS[1]])
                    check_sender.assert_called_once_with('tcp', probe.LINKS[1], 30002,
                                                         Path(sys.executable).with_name('pythonw.exe'), sender)
                    owners.assert_called_once_with(*args[:3], 'tcp', source, origin, direct=True)
                    conn.sendall.assert_called_once_with(b'reply')
                    sender.kill.assert_not_called()

    def test_direct_client_pins_both_families_and_checks_reply(self):
        for i, link in enumerate(probe.LINKS):
            for proto in ('tcp', 'udp'):
                argv = ['-c', proto, '17', *link, 'aa' * 64, 'bb' * 64]
                with self.subTest(link=link, proto=proto), patch.object(sys, 'argv', argv), \
                        patch.object(probe.socket, 'socket') as create:
                    client = create.return_value.__enter__.return_value
                    client.getsockname.return_value = (link[0], 30002)
                    client.send.return_value = 66
                    response = client.makefile.return_value.__enter__.return_value
                    response.read.return_value = client.recv.return_value = bytes.fromhex('bb' * 64)
                    with self.assertRaises(SystemExit) as result:
                        exec(probe.DIRECT_CLIENT, {})
                    self.assertEqual(result.exception.code, 0)
                    self.assertEqual(create.call_args.args[0], (probe.socket.AF_INET, probe.socket.AF_INET6)[i])
                    client.setsockopt.assert_called_once_with(
                        (probe.socket.IPPROTO_IP, probe.socket.IPPROTO_IPV6)[i], 31,
                        struct.pack(('!I', '=I')[i], 17))
                    client.bind.assert_called_once_with((link[0], 0))
                    client.connect.assert_called_once_with((link[1], runtime.TEST_PORT))
                    send = client.sendall if proto == 'tcp' else client.send
                    send.assert_called_once_with(struct.pack('!H', 30002) + bytes.fromhex('aa' * 64))
                    response.read.return_value = client.recv.return_value = b'stale'
                    with self.assertRaises(SystemExit) as result:
                        exec(probe.DIRECT_CLIENT, {})
                    self.assertEqual(result.exception.code, 3)

    def test_udp_pinned_interface_and_fresh_bidirectional_data_required(self):
        for i, owner_lab in ((0, False), (1, False), (0, True), (1, True)):
            link = probe.LINKS[i]
            for missing in (None, 'initiation', 'response', 'data_sent', 'data_received', 'nonce'):
                lab = Mock(initiation=missing != 'initiation', response=missing != 'response',
                           data_sent=5, data_received=4)
                origin = Mock()
                client = MagicMock()
                origin.recvfrom.return_value = (b'request', (wg.HOSTS[i][2], 30300))
                client.send.return_value = 7
                client.recv.return_value = b'replay' if missing == 'nonce' else b'reply'

                def sendto(reply, source):
                    lab.data_sent += missing != 'data_sent'
                    lab.data_received += missing != 'data_received'
                    return len(reply)

                origin.sendto.side_effect = sendto
                with patch.object(probe, 'check_sender') as sender, patch.object(probe, 'direct_exchange') as direct, \
                        patch.object(probe, 'check_owners'), patch.object(probe.socket, 'socket') as create, \
                        patch.object(probe.secrets, 'token_bytes', side_effect=[b'request', b'reply']):
                    create.return_value.__enter__.return_value = client
                    args = ('core', Mock(), lab, 17, link, 'udp', origin)
                    if missing:
                        with self.subTest(missing=missing), self.assertRaises(RuntimeError):
                            probe.exchange(*args, owner_lab=owner_lab)
                    else:
                        receipt = probe.exchange(*args, owner_lab=owner_lab)
                        expected = dict(flow=('udp4', 'udp6')[i], sent=1, received=1)
                        if i == 0 or owner_lab:
                            sender.assert_called_once_with('udp', link, client.getsockname()[1], Path(sys.executable))
                            direct.assert_called_once_with(*args, client.getsockname()[1])
                            destination = ('192.0.2.2:18080', '[2001:db8:19::2]:18080')[i]
                            expected.update(destination=destination, direct='pythonw.exe', wireguard='python.exe')
                        else:
                            sender.assert_not_called()
                            direct.assert_not_called()
                        self.assertEqual(receipt, expected)
                        client.setsockopt.assert_called_once_with(
                            (probe.socket.IPPROTO_IP, probe.socket.IPPROTO_IPV6)[i], 31,
                            struct.pack(('!I', '=I')[i], 17))
                        client.bind.assert_called_once_with((link[0], 0))
                        client.connect.assert_called_once_with((link[1], runtime.TEST_PORT))

    def test_preflight_hash_and_cleanup_on_failed_exchange(self):
        with tempfile.TemporaryDirectory() as temp, patch.dict(os.environ, RUNNER_TEMP=temp, VELUM_WG_SHA256='bad'), \
                patch.object(probe, 'check_host') as host, patch.object(probe.subprocess, 'check_output') as version, \
                patch.object(runtime, 'snapshot') as snapshot, patch.object(runtime, 'wait_for_baseline') as cleanup, \
                patch.object(probe, 'exercise', side_effect=RuntimeError('test failure')) as exercise:
            core = Path(temp) / 'velum-wg-runtime/sing-box.exe'
            core.parent.mkdir()
            core.write_bytes(b'fake')
            with self.assertRaisesRegex(RuntimeError, 'changed after build'):
                probe.run()
            version.assert_not_called()
            os.environ['VELUM_WG_SHA256'] = hashlib.sha256(b'fake').hexdigest()
            version.return_value = '1.12.12'
            state = dict(routes=['3|0.0.0.0/0|10.0.0.1|20|10'], dns=['3|2|'], source=[], source6=[], adapter=[])
            snapshot.return_value = dict(state, routes=state['routes'] + ['3|2001:db8:19::/64|::|20|10'])
            with self.assertRaisesRegex(RuntimeError, 'IPv6'):
                probe.run()
            exercise.assert_not_called()
            snapshot.return_value = state
            host.reset_mock()
            with self.assertRaisesRegex(RuntimeError, 'test failure'):
                probe.run()
            self.assertEqual(host.call_count, 2)
            cleanup.assert_called_once_with(state)
            self.assertFalse((Path(temp) / 'velum-wg-runtime.json').exists())


if __name__ == '__main__':
    unittest.main()
