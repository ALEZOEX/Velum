"""Verify the Android synthetic HTTPS fixture, guards and evidence offline."""
import argparse
import gzip
import importlib.util
import io
import json
from pathlib import Path
import unittest
from unittest.mock import Mock, patch
import zipfile


spec = importlib.util.spec_from_file_location(
    'https_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-https.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class HttpsTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.install = Mock()
        self.isolation = Mock()
        self.enterContext(patch.dict(lab.LAB, isolation=self.isolation))
        self.enterContext(patch.dict(lab.UPGRADE, install=self.install, version=lambda _: 42))
        self.args = argparse.Namespace(disposable=True, apk=Path(__file__))

    def test_explicit_opt_in_and_disposable_environment_before_install(self):
        self.args.disposable = False
        with self.assertRaises(Failure):
            lab.run(self.args)
        self.isolation.assert_not_called()
        self.args.disposable = True
        self.isolation.side_effect = Failure('not a lab')
        with self.assertRaisesRegex(Failure, 'not a lab'):
            lab.run(self.args)
        self.install.assert_not_called()

    def test_reject_standard_apk_before_install(self):
        data = io.BytesIO()
        with zipfile.ZipFile(data, 'w') as archive:
            archive.writestr('assets/flutter_assets/kernel_blob.bin', b'production')
        archive = zipfile.ZipFile(data)
        with patch.object(lab.zipfile, 'ZipFile', return_value=archive):
            with self.assertRaisesRegex(Failure, 'subscription lab build'):
                lab.run(self.args)
        self.install.assert_not_called()

    def test_server_returns_two_then_188_then_service_unavailable(self):
        first, full, failed = lab.responses()
        self.assertEqual((first[0], first[2], full[0], full[2]), (200, None, 200, 'gzip'))
        rows = json.loads(gzip.decompress(full[1]))
        self.assertEqual(len(rows), 188)
        self.assertEqual(json.loads(first[1]), rows[:2])
        self.assertEqual(rows[1]['remarks'], lab.SECOND)
        self.assertEqual(rows[-1]['remarks'], lab.LAST)
        self.assertEqual(failed, (503, b'', None))

    def test_wrong_request_cannot_advance_fixture(self):
        for path, host, user_agent in (
            ('/other', '10.0.2.2:19443', 'Velum/0.2'),
            ('/velum', 'wrong.invalid', 'Velum/0.2'),
            ('/velum', '10.0.2.2:19443', 'other'),
        ):
            request = Mock(path=path, headers={'Host': host, 'User-Agent': user_agent})
            request.server.steps = lab.responses()
            request.server.unexpected = False
            lab.Fixture.do_GET(request)
            self.assertTrue(request.server.unexpected)
            request.send_error.assert_called_once_with(400)
            self.assertEqual(len(request.server.steps), 3)

    def test_wrong_subscription_membership_or_stale_summary_fails(self):
        saved = dict(url=lab.URL, title=lab.TITLE, id='fixture', error='', lastUpdated=42,
                     importFormat='xray', importSummary='Импортировано 2 из 2. Пропущено дублей 0.')
        rows = [{'subscriptionId': 'fixture'} for _ in range(2)]
        state = {'profiles': rows, 'subscriptions': [saved]}
        with patch.dict(lab.X, check_store=lambda *_: state):
            self.assertEqual(lab.snapshot(1, 2), (rows, saved))
            for key, value in (('url', 'https://other.invalid'), ('id', 'other'),
                               ('importSummary', '2'), ('lastUpdated', None), ('error', lab.ERROR)):
                with patch.dict(saved, {key: value}), self.assertRaises(Failure):
                    lab.snapshot(1, 2)
            rows[1]['subscriptionId'] = 'another-provider'
            with self.assertRaises(Failure):
                lab.snapshot(1, 2)


if __name__ == '__main__':
    unittest.main()
