"""Offline checks for the chunked Android HTTPS gzip lab."""
from argparse import Namespace
import base64
from contextlib import contextmanager
import gzip
import http.client
import importlib.util
import io
import json
from pathlib import Path
import runpy
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import zlib


spec = importlib.util.spec_from_file_location(
    'members_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-members.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']
store = runpy.run_path(str(Path(__file__).with_name('android_subscription_two_lists_test.py')))['store']


class MembersTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.enterContext(patch('builtins.print'))
        self.enterContext(patch('time.sleep'))
        self.server = SimpleNamespace(steps=[lab.chunks()], agent='Velum/0.2', unexpected=False)

    def request(self, handler=lab.Members, agent='Velum/0.2'):
        stream = Mock()
        stream.makefile.return_value = io.BytesIO(
            f'GET /velum HTTP/1.1\r\nHost: 10.0.2.2:19443\r\nUser-Agent: {agent}\r\n\r\n'.encode())
        handler(stream, ('127.0.0.1', 12345), self.server)
        raw = b''.join(c.args[0] for c in stream.sendall.call_args_list)
        stream.makefile.return_value = io.BytesIO(raw)
        response = http.client.HTTPResponse(stream)
        response.begin()
        return response

    def test_wire_chunks_and_independent_members(self):
        response = self.request()
        self.assertEqual(response.status, 200)
        self.assertTrue(response.chunked)
        self.assertIsNone(response.getheader('Content-Length'))
        self.assertEqual(response.getheader('Content-Encoding'), 'gzip')
        self.assertEqual(response.getheader('profile-title'), 'VelumLab')
        parts = list(iter(response.read1, b''))
        self.assertEqual(len(parts), 3)
        for left, right in zip(parts, parts[1:]):
            self.assertEqual(left[-1:] + right[:1], b'\x1f\x8b')
        a, b, c = parts
        documents = []
        for member in (a[:-1], a[-1:] + b[:-1], b[-1:] + c):
            decoder = zlib.decompressobj(16 + zlib.MAX_WBITS)
            documents.append(decoder.decompress(member))
            self.assertTrue(decoder.eof)
            self.assertFalse(decoder.unused_data)
        empty, first, last = documents
        self.assertEqual(empty, b'')
        self.assertTrue(first.endswith(b'\n'))
        self.assertEqual(gzip.decompress(b''.join(parts)), first + last)
        rows = json.loads(lab.X['fixture']())
        self.assertEqual((json.loads(first), json.loads(last)), (rows[:2], rows[2:]))
        self.assertEqual(len(rows), 188)

    def test_rejects_wrong_agent_and_repeat(self):
        self.assertEqual(self.request(agent='wrong').status, 400)
        self.assertTrue(self.server.unexpected)
        self.assertEqual(self.request().status, 200)
        self.assertEqual(self.request().status, 400)

    def test_folded_base64_documents_keep_a_visible_boundary(self):
        self.server.steps = [lab.chunks(encoded=True)]
        self.server.payload_type = 'text/plain'
        response = self.request()
        self.assertEqual(response.getheader('Content-Type'), 'text/plain')
        sections = gzip.decompress(response.read()).strip().split(b'\n\n')
        self.assertEqual(len(sections), 2)
        self.assertTrue(sections[0].endswith(b'='))
        rows = [json.loads(base64.b64decode(b''.join(part.splitlines()), validate=True))
                for part in sections]
        self.assertEqual(list(map(len, rows)), [2, 186])
        self.assertEqual(rows[0] + rows[1], json.loads(lab.X['fixture']()))

    def test_requires_disposable(self):
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(Namespace(disposable=False, base64_sections=False))

    @contextmanager
    def provider(self, agent, *, steps):
        self.assertEqual((agent, steps), (self.server.agent, self.server.steps))
        self.server.steps = steps
        yield self.server

    def simulate(self, states, *, encoded=False):
        self.server.steps = [lab.chunks(encoded=encoded)]
        def command(cmd, **kwargs):
            if cmd == 'run-as app.velum cat no_backup/profiles.json':
                return json.dumps(states.pop(0))
            return b''

        def import_url():
            self.assertEqual(self.request(self.server.RequestHandlerClass).status, 200)

        shell, launch, ui = Mock(side_effect=command), Mock(), Mock()
        control = Mock(return_value={'focused': 'true'})
        with patch.object(lab, 'shell', shell), \
                patch.dict(lab.X['check_store'].__globals__, shell=shell, ui=ui,
                           tap=Mock(), control=control), \
                patch.dict(lab.UPGRADE, guard=Mock(), launch=launch), \
                patch.dict(lab.HTTPS, install_lab=Mock(), local_provider=self.provider,
                           import_url=import_url):
            lab.run(Namespace(disposable=True, base64_sections=encoded))
        self.assertFalse(states)
        shell.assert_any_call('input text front188.invalid && input keyevent ENTER')
        ui.assert_any_call('Профилей 1 из 188')
        control.assert_called_with('South188', 'SNI · front188.invalid', 'VLESS · XHTTP · TLS')
        shell.assert_any_call('am force-stop app.velum')
        launch.assert_called_once_with('South188')

    def test_select_and_restart(self):
        self.simulate([store(0), store(187), store(187)])

    def test_sections_require_the_encoded_format_after_restart(self):
        def encoded_store(index):
            state = store(index)
            state['subscriptions'][0]['importFormat'] = 'encodedXray'
            return state

        self.simulate([encoded_store(0), encoded_store(187), encoded_store(187)], encoded=True)
        with self.assertRaisesRegex(Failure, 'format'):
            self.simulate([encoded_store(0), encoded_store(187), store(187)], encoded=True)
        with self.assertRaisesRegex(Failure, 'format'):
            self.simulate([encoded_store(0)])

    def test_missing_first_document(self):
        state = store(0)
        del state['profiles'][:2]
        with self.assertRaisesRegex(Failure, 'count'):
            self.simulate([state])

    def test_restart_loses_selection(self):
        with self.assertRaisesRegex(Failure, 'selection'):
            self.simulate([store(0), store(187), store(0)])


if __name__ == '__main__':
    unittest.main()
