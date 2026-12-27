"""Offline checks for the two-source lab. No sockets or Android commands."""
import importlib.util
import io
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location(
    'batch_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-batch.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


def request(server, path, agent=lab.HTTPS['DEFAULT_AGENT']):
    handler = object.__new__(lab.BatchProvider)
    handler.server = server
    handler.path = path
    handler.headers = {'User-Agent': agent, 'Host': '10.0.2.2:19443'}
    handler.send_response = handler.send_error = lambda status: setattr(handler, 'status', status)
    handler.send_header = lambda *args: None
    handler.end_headers = lambda: None
    handler.wfile = io.BytesIO()
    handler.do_GET()
    return handler.status, handler.wfile.getvalue()


def state():
    sources = [dict(id=str(i), url=url, title=lab.HTTPS['TITLE'], error='',
                    lastUpdated='initial', importFormat='xray', userAgent=lab.HTTPS['DEFAULT_AGENT'],
                    importSummary='Импортировано 2 из 2. Пропущено дублей 0.')
               for i, url in enumerate(lab.URLS)]
    rows = [dict(subscriptionId=str(i // 2), id=str(i)) for i in range(4)]
    return dict(subscriptions=sources, profiles=rows)


class BatchTest(unittest.TestCase):
    def test_order_and_extra_requests(self):
        first, second = lab.PATHS
        server = SimpleNamespace(steps={first: (503, b'', None), second: lab.response(3, 4, 5)},
                                 unexpected=False, agent=lab.HTTPS['DEFAULT_AGENT'])
        with patch('builtins.print'):
            status, body = request(server, second)
            self.assertEqual(status, 200)
            self.assertEqual(json.loads(body), json.loads(lab.X['fixture'](5))[2:])
            self.assertEqual(request(server, first), (503, b''))
        lab.consumed(server)
        self.assertEqual(request(server, second)[0], 400)
        with self.assertRaises(lab.LAB['Failure']):
            lab.consumed(server)

    def test_rejects_wrong_agent_and_path(self):
        first, second = lab.PATHS
        for path, agent in [(first, 'wrong'), (second, lab.HTTPS['DEFAULT_AGENT'])]:
            server = SimpleNamespace(steps={first: lab.response(1, 2)}, unexpected=False,
                                     agent=lab.HTTPS['DEFAULT_AGENT'])
            self.assertEqual(request(server, path, agent)[0], 400)
            self.assertTrue(server.unexpected)

    def test_membership_and_error_owner(self):
        store = state()
        with patch.dict(lab.X, check_store=lambda *_: store):
            left, right = lab.saved(2, 2)
            self.assertEqual(len(left[0]), 2)
            store['subscriptions'][1]['error'] = lab.HTTPS['ERROR']
            with self.assertRaises(lab.LAB['Failure']):
                lab.saved(2, 2, failed=True)
            right[1]['error'] = ''
            store['profiles'][0]['subscriptionId'] = '1'
            with self.assertRaises(lab.LAB['Failure']):
                lab.saved(2, 2)


if __name__ == '__main__':
    unittest.main()
