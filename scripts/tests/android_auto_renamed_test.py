"""Offline checks for the disposable HTTPS Auto refresh scenario."""
import hashlib
import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import patch
from xml.etree.ElementTree import Element


spec = importlib.util.spec_from_file_location(
    'renamed', Path(__file__).resolve().parents[1] / 'test-android-auto-renamed.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


def node(label):
    return Element('node', {'content-desc': label, 'enabled': 'true', 'clickable': 'true'})


class AutoRenameTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No network')))

    def test_only_final_tag_and_explicit_defaults_change(self):
        old, new = [json.loads(lab.response(flag)[1]) for flag in (False, True)]
        pool, = old['routing']['balancers']
        self.assertEqual(pool['strategy'], {'type': 'leastPing'})
        self.assertEqual(pool['selector'], ['node-'])
        self.assertEqual(len(old['outbounds']), 188)
        for i, row in enumerate(old['outbounds']):
            self.assertEqual(row['tag'], f'node-{i}')
            self.assertEqual(row['protocol'], 'vless')
            self.assertEqual(row['settings'], old['outbounds'][0]['settings'])
            stream = row['streamSettings']
            self.assertEqual(stream, dict(network='xhttp', security='tls',
                                          tlsSettings=dict(serverName=f'name{i}.invalid')))
            stream['xhttpSettings'] = {'mode': 'auto', 'path': '/'}
        old['outbounds'][-1]['tag'] = 'node-renamed'
        self.assertEqual(old, new)

    def test_home_requires_matching_sni_on_selected_card_and_vpn_off(self):
        selected = node('node-renamed\nVLESS · XHTTP · TLS\nSNI · name187.invalid')
        other = node('node-0\nVLESS · XHTTP · TLS\nSNI · name0.invalid')
        controls = [node(lab.POWER), node('VPN выключен')]
        for frame in [[other, *controls], [selected, selected, *controls], [selected, node(lab.POWER)],
                      [node('node-renamed\nVLESS · XHTTP · TLS'), node('SNI · name187.invalid'), *controls]]:
            with patch.dict(lab.X, app_screens=lambda **kwargs: [frame]):
                with self.assertRaises(lab.LAB['Failure']):
                    lab.home('node-renamed', 187)
        with patch.dict(lab.X, app_screens=lambda **kwargs: [[selected, *controls]]):
            self.assertIs(lab.home('node-renamed', 187), selected)

    def test_store_rejects_fallback_and_stale_title_or_sni(self):
        rows = [dict(name=row['tag'], subscriptionId='lab',
                     uri=f'vless://edge.invalid:443?sni=name{i}.invalid')
                for i, row in enumerate(json.loads(lab.response(True)[1])['outbounds'])]
        members = [hashlib.sha256(row['uri'].encode()).hexdigest() for row in rows]
        sub = dict(id='lab', url=lab.HTTPS['URL'], autoTransports=members)
        saved = dict(version=2, profiles=rows, selected=187, subscriptions=[sub])
        self.assertEqual(lab.verify(saved, 187, 'node-renamed'), 'node-renamed')
        for change in [dict(selected=0), dict(selected=True),
                       dict(subscriptions=[dict(sub, autoTransports=members[:-1])]),
                       dict(profiles=rows[:-1] + [dict(rows[-1], name='node-187')]),
                       dict(profiles=rows[:-1] + [dict(rows[-1], uri=rows[0]['uri'])])]:
            with self.assertRaises(lab.LAB['Failure']):
                lab.verify(dict(saved, **change), 187, 'node-renamed')


if __name__ == '__main__':
    unittest.main()
