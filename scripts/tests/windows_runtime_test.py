#!/usr/bin/env python3
"""Offline tests for Windows VM gates, route scopes and fixture configuration."""
from copy import deepcopy
import os
import unittest
from unittest.mock import patch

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

    def test_self_hosted_refused_before_any_system_call(self):
        with patch.dict(os.environ, {
            'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'self-hosted',
            'RUNNER_OS': 'Windows', 'RUNNER_ARCH': 'X64', 'GITHUB_EVENT_NAME': 'push',
            'GITHUB_REF': 'refs/heads/integration/desktop-alpha', 'GITHUB_WORKFLOW': 'Windows runtime',
        }, clear=True), patch.object(runtime.sys, 'platform', 'win32'), patch.object(runtime, 'powershell') as ps:
            with self.assertRaisesRegex(RuntimeError, 'Refusing'):
                runtime.check_vm()
            ps.assert_not_called()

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
