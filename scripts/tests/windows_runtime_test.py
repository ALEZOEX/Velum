#!/usr/bin/env python3
"""Offline tests for Windows VM gates, route scopes and fixture configuration."""
from copy import deepcopy
import hashlib
import os
from pathlib import Path
import tempfile
import warnings
import zipfile
import unittest
from unittest.mock import Mock, patch

import windows_runtime as runtime


class WindowsRuntimeTest(unittest.TestCase):
    def setUp(self):
        self.before = {
            'routes': ['3|0.0.0.0/0|10.0.0.1|20|10', '3|10.0.0.0/24|0.0.0.0|20|10'],
            'dns': ['3|2|10.0.0.2'], 'adapter': [], 'source': [],
        }
        self.active = deepcopy(self.before)
        self.active['adapter'] = [17]
        self.active['source'] = [17]
        self.active['routes'].extend(['17|192.0.2.0/30|0.0.0.0|256|15', '17|fe80::/64|::|256|15'])
        self.active['dns'].append('17|2|')

    def test_main_push_guard_for_native_and_packaged_probes(self):
        for workflow, packaged in [('Windows runtime', False), ('Build', True)]:
            env = {
                'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted',
                'RUNNER_OS': 'Windows', 'RUNNER_ARCH': 'X64', 'GITHUB_EVENT_NAME': 'push',
                'GITHUB_REF': 'refs/heads/main', 'GITHUB_WORKFLOW': workflow,
            }
            with self.subTest(workflow=workflow), patch.dict(os.environ, env, clear=True), \
                    patch.object(runtime.sys, 'platform', 'win32'), \
                    patch.object(runtime.ctypes, 'windll', create=True) as win, \
                    patch.object(runtime, 'powershell', return_value=True) as ps:
                win.shell32.IsUserAnAdmin.return_value = True
                runtime.check_vm(from_package=packaged)
                ps.assert_called_once()
                for change in ({'GITHUB_REF': 'refs/heads/topic'},
                               {'GITHUB_REF': 'refs/tags/v1.0.0-alpha'},
                               {'GITHUB_EVENT_NAME': 'workflow_dispatch'},
                               {'GITHUB_EVENT_NAME': 'pull_request'}):
                    ps.reset_mock()
                    win.reset_mock()
                    with self.subTest(change=change), patch.dict(os.environ, change), \
                            self.assertRaisesRegex(RuntimeError, 'Refusing'):
                        runtime.check_vm(from_package=packaged)
                    win.shell32.IsUserAnAdmin.assert_not_called()
                    ps.assert_not_called()

    def test_self_hosted_refused_before_any_system_call(self):
        with patch.dict(os.environ, {
            'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'self-hosted',
            'RUNNER_OS': 'Windows', 'RUNNER_ARCH': 'X64', 'GITHUB_EVENT_NAME': 'push',
            'GITHUB_REF': 'refs/heads/main', 'GITHUB_WORKFLOW': 'Windows runtime',
        }, clear=True), patch.object(runtime.sys, 'platform', 'win32'), patch.object(runtime, 'powershell') as ps:
            with self.assertRaisesRegex(RuntimeError, 'Refusing'):
                runtime.check_vm()
            ps.assert_not_called()

    def test_packaged_probe_rejects_other_workflow_before_windows_calls(self):
        with patch.dict(os.environ, {
            'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted',
            'RUNNER_OS': 'Windows', 'RUNNER_ARCH': 'X64', 'GITHUB_EVENT_NAME': 'push',
            'GITHUB_REF': 'refs/heads/main', 'GITHUB_WORKFLOW': 'Windows runtime',
        }, clear=True), patch.object(runtime.sys, 'platform', 'win32'):
            with self.assertRaisesRegex(RuntimeError, 'Refusing'):
                runtime.check_vm(from_package=True)

    def test_stages_only_the_two_engines_after_verifying_archive(self):
        with tempfile.TemporaryDirectory() as directory:
            temp = Path(directory)
            archive = temp / 'velum-package/velum-windows-x64.zip'
            archive.parent.mkdir()
            with zipfile.ZipFile(archive, 'w') as package:
                package.writestr('bin/velumd.exe', b'daemon')
                package.writestr('bin/sing-box.exe', b'core')
                package.writestr('bin/other.dll', b'excluded')
                package.writestr('../outside.exe', b'excluded')
            check = archive.with_suffix('.zip.sha256')
            check.write_text('0' * 64 + '  ' + archive.name)
            with self.assertRaisesRegex(RuntimeError, 'checksum'):
                runtime.stage_packaged_engines(temp)
            dest = temp / 'velum-windows-runtime'
            self.assertFalse(dest.exists())
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            check.write_text(digest + '  ' + archive.name)
            self.assertEqual(runtime.stage_packaged_engines(temp), digest)
            self.assertEqual({p.name: p.read_bytes() for p in dest.iterdir()},
                             {'velumd.exe': b'daemon', 'sing-box.exe': b'core'})
            self.assertFalse((temp / 'outside.exe').exists())
            with self.assertRaises(FileExistsError):
                runtime.stage_packaged_engines(temp)

    def test_xhttp_only_accepts_a_verified_package_with_one_xray(self):
        with patch.object(runtime, 'check_vm') as check:
            with self.assertRaisesRegex(RuntimeError, 'packaged'):
                runtime.run('xhttp')
            check.assert_not_called()
        for count in (0, 1, 2):
            with self.subTest(count=count), tempfile.TemporaryDirectory() as directory:
                temp = Path(directory)
                archive = temp / 'velum-package/velum-windows-x64.zip'
                archive.parent.mkdir()
                with zipfile.ZipFile(archive, 'w') as package, warnings.catch_warnings():
                    warnings.filterwarnings('ignore', 'Duplicate name', UserWarning)
                    package.writestr('bin/velumd.exe', b'daemon')
                    package.writestr('bin/sing-box.exe', b'core')
                    for _ in range(count):
                        package.writestr('bin/xray.exe', b'xray')
                    package.writestr('xray.exe', b'wrong location')
                digest = hashlib.sha256(archive.read_bytes()).hexdigest()
                archive.with_suffix('.zip.sha256').write_text(digest + '  ' + archive.name)
                dest = temp / 'velum-windows-runtime'
                if count == 1:
                    self.assertEqual(runtime.stage_packaged_engines(temp, include_xray=True), digest)
                    self.assertEqual((dest / 'xray.exe').read_bytes(), b'xray')
                else:
                    with self.assertRaisesRegex(RuntimeError, 'Missing or duplicate'):
                        runtime.stage_packaged_engines(temp, include_xray=True)
                    self.assertFalse(dest.exists())

    def test_xhttp_server_only_forwards_to_the_loopback_origin(self):
        config = runtime.xhttp_config(45133, 45134, 'user')
        inbound, = config['inbounds']
        self.assertEqual((inbound['listen'], inbound['port']), ('127.0.0.1', 45133))
        self.assertEqual(inbound['streamSettings']['network'], 'xhttp')
        self.assertEqual(inbound['settings']['clients'], [{'id': 'user'}])
        deny, origin = config['outbounds']
        self.assertEqual(deny['protocol'], 'blackhole')
        self.assertEqual(origin['protocol'], 'freedom')
        rule, = config['routing']['rules']
        self.assertEqual(rule, {'type': 'field', 'network': 'tcp', 'ip': ['127.0.0.1/32'],
                                'port': '45134', 'outboundTag': origin['tag']})
        self.assertEqual(origin['settings']['finalRules'], [
            {'action': 'allow', 'network': 'tcp', 'ip': ['127.0.0.1/32'], 'port': '45134'}])

    def test_xhttp_proof_rejects_a_bypass_and_an_exited_server(self):
        server = Mock(pid=4096, poll=lambda: None)
        with patch.object(runtime, 'powershell', side_effect=[4096, 4097, 4096]):
            runtime.verify_xhttp_peer(server, 45133, 45134)
            with self.assertRaisesRegex(RuntimeError, 'origin'):
                runtime.verify_xhttp_peer(server, 45133, 45134)
            server.poll = lambda: 0
            with self.assertRaisesRegex(RuntimeError, 'origin'):
                runtime.verify_xhttp_peer(server, 45133, 45134)

    def test_xhttp_rejects_missing_children_and_port_conflicts(self):
        core = {'name': 'sing-box.exe', 'ports': [30100, 30101], 'addresses': [runtime.LOOPBACK] * 2}
        bridge = {'name': 'xray.exe', 'ports': [30102], 'addresses': [runtime.LOOPBACK]}
        runtime.check_engine_ports([core], 30100, False)
        runtime.check_engine_ports([bridge, core], 30100, True)
        for children in (
            [core], [bridge, bridge], [bridge, core, core],
            [core, dict(bridge, ports=[30100])], [core, dict(bridge, ports=[30101])],
            [dict(core, ports=[30100, 30100]), bridge], [dict(core, ports=[30101, 30103]), bridge],
            [core, dict(bridge, addresses=['0.0.0.0'])],
        ):
            with self.subTest(children=children), self.assertRaises(RuntimeError):
                runtime.check_engine_ports(children, 30100, True)

    def test_both_pinned_children_must_exit_and_the_handles_are_closed(self):
        with tempfile.TemporaryDirectory() as folder:
            core = Path(folder) / 'sing-box.exe'
            xray = Path(folder) / 'xray.exe'
            core.touch()
            xray.touch()
            children = [
                {'name': core.name, 'path': str(core), 'pid': 31, 'addresses': [runtime.LOOPBACK] * 2,
                 'ports': [30100, 30101]},
                {'name': xray.name, 'path': str(xray), 'pid': 32, 'addresses': [runtime.LOOPBACK],
                 'ports': [30102]},
            ]
            for stuck in (31, 32):
                with self.subTest(stuck=stuck), patch.object(runtime, 'powershell', return_value=children), \
                        patch.object(runtime.ctypes, 'windll', create=True) as dll:
                    kernel = dll.kernel32
                    kernel.OpenProcess.side_effect = lambda access, inherit, pid: pid
                    kernel.WaitForSingleObject.side_effect = lambda h, ms: 258 if ms == 0 or h.value == stuck else 0
                    with self.assertRaisesRegex(RuntimeError, 'survived shutdown'):
                        with runtime.proxy_process(Mock(pid=30), core, 30100, xray) as check_alive:
                            check_alive()
                    self.assertEqual({call.args[0].value for call in kernel.CloseHandle.call_args_list}, {31, 32})

    def test_clean_baseline_and_new_on_link_route(self):
        runtime.check_baseline(self.before)
        self.assertEqual(runtime.check_active(self.before, self.active), 17)

    def test_overlapping_routes_are_rejected(self):
        for subnet in ('192.0.2.0/24', '192.0.2.2/32'):
            with self.subTest(subnet=subnet), self.assertRaisesRegex(RuntimeError, 'overlaps'):
                state = deepcopy(self.before)
                state['routes'].append(f'3|{subnet}|10.0.0.1|10|10')
                runtime.check_baseline(state)

    def test_default_routes_or_external_changes_fail_before_probing(self):
        for field, value in (
            ('routes', '17|0.0.0.0/0|192.0.2.2|10|10'),
            ('routes', '17|::/0|::|10|10'),
            ('routes', '17|128.0.0.0/1|192.0.2.2|10|10'),
            ('routes', '3|192.0.2.2/32|10.0.0.1|10|10'),
            ('dns', '3|2|10.0.0.4'),
        ):
            with self.subTest(field=field, value=value), self.assertRaises(RuntimeError):
                state = deepcopy(self.active)
                state[field].append(value)
                runtime.check_active(self.before, state)

    def test_no_fallback_to_default_interface(self):
        self.active['routes'].pop(-2)
        with self.assertRaisesRegex(RuntimeError, 'on-link'):
            runtime.check_active(self.before, self.active)

    def test_address_can_precede_connected_route_in_a_snapshot(self):
        partial = deepcopy(self.active)
        partial['routes'].pop(-2)
        with patch.object(runtime, 'snapshot', side_effect=[partial, self.active]), \
                patch.object(runtime.time, 'sleep') as delay:
            self.assertEqual(runtime.wait_for_adapter(Mock(poll=lambda: None), self.before), 17)
            delay.assert_called_once_with(0.5)

    def test_missing_route_times_out_but_wrong_scope_fails_immediately(self):
        partial = deepcopy(self.active)
        partial['routes'].pop(-2)
        child = Mock(poll=lambda: None)
        with patch.object(runtime, 'snapshot', return_value=partial), \
                patch.object(runtime.time, 'sleep') as delay:
            with patch.object(runtime.time, 'monotonic', side_effect=[0, 51]), \
                    self.assertRaisesRegex(RuntimeError, 'Missing on-link'):
                runtime.wait_for_adapter(child, self.before)
            partial['routes'].append('17|0.0.0.0/0|0.0.0.0|0|1')
            with self.assertRaisesRegex(RuntimeError, 'unexpected route'):
                runtime.wait_for_adapter(child, self.before)
            partial['routes'].pop()
            partial['dns'].append('3|2|192.0.2.2')
            with self.assertRaisesRegex(RuntimeError, 'Existing dns changed'):
                runtime.wait_for_adapter(child, self.before)
            delay.assert_not_called()

    def test_fixture_redirects_only_to_loopback_then_rejects(self):
        config = runtime.tun_config(45239)
        inbound, = config['inbounds']
        self.assertEqual(inbound['address'], ['192.0.2.1/30'])
        self.assertIs(inbound['auto_route'], False)
        self.assertIs(inbound['strict_route'], False)
        redirect, deny = config['route']['rules']
        self.assertEqual(redirect['override_address'], '127.0.0.1')
        self.assertEqual(redirect['override_port'], 45239)
        self.assertEqual(deny, {'action': 'reject'})


if __name__ == '__main__':
    unittest.main()
