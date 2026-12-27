"""Offline checks for the disposable provider routing lifecycle."""
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import Mock, patch


spec = importlib.util.spec_from_file_location(
    'provider_traffic', Path(__file__).resolve().parents[1] / 'test-android-provider-traffic.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class ProviderTrafficTest(unittest.TestCase):
    def setUp(self):
        for target in ('subprocess.Popen', 'socket.socket'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.data = b'[{"outbounds":[{"protocol":"vless","tag":"proxy"}]}]'
        self.sub = dict(id='one', suggestedRouting=lab.policy('direct'), lastUpdated='t1')
        self.state = dict(subscriptions=[self.sub], profiles=[dict(uri='fixture')],
                          settings=dict(routeMode='global', rules=[]))
        self.approved = dict(self.sub, approvedRouting=lab.policy('direct'))
        self.pending = dict(self.approved, suggestedRouting=lab.policy('block'), lastUpdated='t2')

    def test_only_one_rule_changes_in_the_response(self):
        direct, block = (lab.response(self.data, a) for a in ('direct', 'block'))
        self.assertEqual((direct[0], direct[2]), (200, None))
        row, = json.loads(direct[1])
        self.assertEqual([(o['tag'], o['protocol']) for o in row['outbounds']],
                         [('proxy', 'vless'), ('direct', 'freedom'), ('block', 'blackhole')])
        target, fallback = row['routing']['rules']
        self.assertEqual(target, dict(type='field', outboundTag='direct', ip=['2.16.21.17']))
        self.assertEqual(fallback, dict(type='field', outboundTag='proxy', network='tcp,udp'))
        target['outboundTag'] = 'block'
        self.assertEqual([row], json.loads(block[1]))

    def test_active_session_must_match_owner_uri_and_approved_rules(self):
        state = dict(self.state, subscriptions=[self.pending])
        session = dict(uri='fixture', profileSource=hashlib.sha256(b'one').hexdigest()[:16],
                       exclusions=[], settings=lab.policy('direct'))
        for invalid in ({}, dict(profileSource='local'), dict(uri='other'),
                        dict(exclusions=['example.test']), dict(settings=lab.policy('block')),
                        dict(settings=state['settings'])):
            with patch.object(lab, 'shell', return_value=json.dumps(dict(session, **invalid))):
                if invalid:
                    with self.assertRaises(lab.LAB['Failure']):
                        lab.check_session(state)
                else:
                    lab.check_session(state)

    def simulate(self, pending):
        first = dict(self.state, subscriptions=[self.approved])
        updated = dict(first, subscriptions=[pending])
        server = Mock(steps=[], unexpected=False)
        events = Mock()

        def screen(label, *args, **kwargs):
            if label == 'Правила подписки':
                self.assertEqual(server.steps.pop(), lab.response(self.data, 'block'))

        with patch.object(lab, 'shell'), patch.object(lab, 'ui'), patch.object(lab, 'tap'), \
                patch.object(lab, 'change', events.change), patch.dict(lab.HTTPS, import_url=Mock()), \
                patch.dict(lab.REVIEW, review=Mock()), patch.dict(lab.MANAGE, screen=screen), \
                patch.dict(lab.PEER, check_traffic=lambda *args, routes: routes()), \
                patch.dict(lab.LAB_TEST, stored=Mock(side_effect=[self.state, first, first, first, updated])):
            events.peer.expected = b''
            lab.exercise(server, self.data, events)
        return events

    def test_refresh_waits_for_consent_and_revocation_keeps_proposal(self):
        events = self.simulate(self.pending)
        self.assertEqual([c[0] for c in events.mock_calls],
                         ['probe', 'reconnect', 'change', 'reconnect', 'change', 'reconnect'])
        self.assertEqual([c.args[0] for c in events.change.call_args_list], [lab.NEW, lab.RESET])
        self.assertEqual([c.args[1] for c in events.reconnect.call_args_list],
                         ['direct', 'block', 'proxy'])
        for call, approved in zip(events.reconnect.call_args_list, ['direct', 'block', None], strict=True):
            lab.check_state(call.args[0], 'block', approved)

    def test_reject_automatic_approval_loss_of_consent_or_stale_refresh(self):
        for bad in (dict(self.pending, approvedRouting=lab.policy('block')),
                    dict(self.pending, approvedRouting=None), dict(self.pending, id='other'),
                    dict(self.pending, lastUpdated='t1'), self.approved):
            with self.assertRaises(lab.LAB['Failure']):
                self.simulate(bad)

    def test_block_requires_rejection_without_hits_on_either_path(self):
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'fixture'
        trace = path.with_suffix('.routes')
        trace.write_bytes(b'')
        accepted = threading.Event()
        traffic = lab.Traffic(path, b'nonce', b'marker:', accepted)
        self.enterContext(patch.object(lab, 'check_session'))
        for raw, hit, proxy in [(b'EOF\n', False, b''), (b'RESET\n', True, b''),
                                (b'EOF\n', False, b'H'), (b'DATA\n', False, b'')]:
            trace.write_bytes(b'')

            def exchange(*args):
                if hit:
                    accepted.set()
                trace.write_bytes(proxy)
                return raw

            with patch.dict(lab.GAMES['ROUTES'], exchange=exchange):
                if hit or proxy or raw == b'DATA\n':
                    with self.assertRaises(lab.LAB['Failure']):
                        traffic.probe(self.state, 'block')
                else:
                    traffic.probe(self.state, 'block')

    def test_restored_proxy_requires_fresh_hit_and_no_direct_contact(self):
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'fixture'
        trace = path.with_suffix('.routes')
        trace.write_bytes(b'')
        accepted = threading.Event()
        self.enterContext(patch.object(lab, 'check_session'))
        for direct, proxy in [(True, b'H'), (False, b''), (False, b'H')]:
            trace.write_bytes(b'')
            traffic = lab.Traffic(path, b'nonce', b'marker:', accepted)

            def http(address, nonce, *, xhttp):
                self.assertEqual((address, nonce, xhttp), ('2.16.21.17', b'nonce', True))
                if direct:
                    accepted.set()
                trace.write_bytes(proxy)

            with patch.dict(lab.LAB, http=http):
                if direct or not proxy:
                    with self.assertRaises(lab.LAB['Failure']):
                        traffic.probe(self.state, 'proxy')
                else:
                    traffic.probe(self.state, 'proxy')


if __name__ == '__main__':
    unittest.main()
