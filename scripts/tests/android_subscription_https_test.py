"""Verify the Android synthetic HTTPS fixture, guards and evidence offline."""
import argparse
import gzip
import importlib.util
import io
import json
from pathlib import Path
import unittest
from unittest.mock import Mock, patch
import xml.etree.ElementTree as ET
import zipfile


spec = importlib.util.spec_from_file_location(
    'https_lab', Path(__file__).resolve().parents[1] / 'test-android-subscription-https.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class HttpsTests(unittest.TestCase):
    def test_submit_once_after_two_stable_frames(self):
        def action(y):
            return ET.Element('node', text='Добавить провайдера', enabled='true',
                              clickable='true', bounds=f'[50,{y}][650,{y+96}]')
        early, late = action(1070), action(910)
        for frames, valid in (([[early], [late], [late], [late]], True),
                              ([[early], [late]], False),
                              ([[early], [], [early]], False),
                              ([[late, late], [late]], False)):
            with self.subTest(valid=valid), patch.dict(lab.X, app_screens=lambda: frames), \
                    patch.object(lab, 'tap') as tap:
                if valid:
                    lab.submit_once()
                    tap.assert_called_once_with(late)
                else:
                    with self.assertRaises(Failure):
                        lab.submit_once()
                    tap.assert_not_called()

    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No real sockets')))
        self.install = Mock()
        self.isolation = Mock()
        self.enterContext(patch.dict(lab.LAB, isolation=self.isolation))
        self.enterContext(patch.dict(lab.UPGRADE, install=self.install, version=lambda _: 42))
        self.args = argparse.Namespace(disposable=True, custom_agent=False, apk=Path(__file__))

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
            request.server.agent = 'Velum/0.2'
            request.server.steps = lab.responses()
            request.server.unexpected = False
            lab.Fixture.do_GET(request)
            self.assertTrue(request.server.unexpected)
            request.send_error.assert_called_once_with(400)
            self.assertEqual(len(request.server.steps), 3)

    def test_custom_agent_required_for_every_request(self):
        for index in range(3):
            request = Mock(path='/velum', headers={'Host': '10.0.2.2:19443',
                                                   'User-Agent': 'Fixture/1.0'})
            request.server.agent = lab.CUSTOM_AGENT
            request.server.steps = lab.responses()[index:]
            request.server.unexpected = False
            with patch.dict(request.headers, {'User-Agent': 'Velum/0.2'}):
                lab.Fixture.do_GET(request)
            request.send_error.assert_called_once_with(400)
            self.assertTrue(request.server.unexpected)
            self.assertEqual(len(request.server.steps), 3 - index)
            with patch('builtins.print'):
                lab.Fixture.do_GET(request)
            request.send_response.assert_called_once_with((200, 200, 503)[index])
            self.assertEqual(len(request.server.steps), 2 - index)

    def test_subscription_title_and_count_share_one_dump(self):
        title = '<node package="app.velum" content-desc="VelumLab"/>'
        count = '<node package="app.velum" text="Серверы · 188"/>'
        merged = '<node package="app.velum" content-desc="VelumLab&#10;Серверы · 188"/>'
        for valid in (merged, title + count):
            dumps = [title, count, title.replace('VelumLab', 'VelumLab2') + count,
                     title + count.replace('188', '1880'), title + count.replace('app.velum', 'other'),
                     valid]
            shell = Mock(side_effect=[f'<hierarchy>{xml}</hierarchy>'.encode() for xml in dumps])
            with self.subTest(valid=valid), patch.dict(lab.X['app_screens'].__globals__, shell=shell):
                lab.wait_subscription(188)
                self.assertEqual(shell.call_count, len(dumps))

    def test_multiline_warning_must_match_exactly_with_the_saved_count(self):
        merged = '<node package="app.velum" content-desc="VelumLab&#10;Серверы · 188&#10;Уведомление&#10;Дата"/>'
        dumps = [merged.replace('188', '2'), merged.replace('Уведомление', 'Уведомление 2'), merged]
        shell = Mock(side_effect=[f'<hierarchy>{xml}</hierarchy>'.encode() for xml in dumps])
        with patch.dict(lab.X['app_screens'].__globals__, shell=shell):
            lab.wait_subscription(188, notice='Уведомление')
        self.assertEqual(shell.call_count, len(dumps))

    def test_reject_ambiguous_subscription_details(self):
        title = '<node package="app.velum" content-desc="VelumLab"/>'
        count = '<node package="app.velum" text="Серверы · 2"/>'
        for extra in (title, count, count.replace('2', '188')):
            xml = f'<hierarchy>{title}{count}{extra}</hierarchy>'.encode()
            with patch.dict(lab.X['app_screens'].__globals__, shell=Mock(side_effect=[xml])):
                with self.assertRaisesRegex(Failure, 'Ambiguous'):
                    lab.wait_subscription(2)

    def test_mobile_form_only_enters_agent_on_opt_in(self):
        node = {'enabled': 'true', 'bounds': '[0,200][100,300]'}
        form = """<hierarchy>
          <node package="app.velum" class="android.widget.EditText" enabled="true"
                bounds="[0,0][100,100]"/>
          <node package="app.velum" content-desc="Сбросить User-Agent" enabled="true"
                bounds="[0,100][100,200]"/>
          <node package="app.velum" class="android.widget.EditText" enabled="true"
                bounds="[0,200][100,300]" focused="true"/>
        </hierarchy>""".encode()
        for custom in (False, True):
            submit = dict(node, text='Добавить провайдера', clickable='true')
            with patch.object(lab, 'shell', return_value=form) as shell, \
                    patch.object(lab, 'ui', return_value=node) as ui, patch.object(lab, 'tap') as tap, \
                    patch.dict(lab.X, control=lambda: {'focused': 'true'},
                               app_screens=lambda: [[submit], [submit]]):
                lab.import_url(custom)
            self.assertEqual([call.args for call in tap.call_args_list].count((submit,)), 1)
            entered = [c.args[0] for c in shell.call_args_list if c.args[0].startswith('input text')]
            self.assertEqual(entered, ['input text ' + lab.URL] +
                             (['input text Fixture/1.0'] if custom else []))
            self.assertEqual('Указать User-Agent' in [c.args[0] for c in ui.call_args_list], custom)

    def test_wrong_subscription_membership_or_stale_summary_fails(self):
        saved = dict(url=lab.URL, title=lab.TITLE, id='fixture', userAgent='Velum/0.2',
                     error='', lastUpdated=42,
                     importFormat='xray', importSummary='Импортировано 2 из 2. Пропущено дублей 0.')
        rows = [{'subscriptionId': 'fixture'} for _ in range(2)]
        state = {'profiles': rows, 'subscriptions': [saved]}
        with patch.dict(lab.X, check_store=lambda *_: state):
            self.assertEqual(lab.snapshot(1, 2), (rows, saved))
            with self.assertRaises(Failure):
                lab.snapshot(1, 2, agent=lab.CUSTOM_AGENT)
            with patch.dict(saved, userAgent='Fixture/1.0'):
                self.assertEqual(lab.snapshot(1, 2, agent=lab.CUSTOM_AGENT), (rows, saved))
                with self.assertRaises(Failure):
                    lab.snapshot(1, 2)
            for key, value in (('url', 'https://other.invalid'), ('id', 'other'),
                               ('importSummary', '2'), ('lastUpdated', None), ('error', lab.ERROR)):
                with patch.dict(saved, {key: value}), self.assertRaises(Failure):
                    lab.snapshot(1, 2)
            rows[1]['subscriptionId'] = 'another-provider'
            with self.assertRaises(Failure):
                lab.snapshot(1, 2)


if __name__ == '__main__':
    unittest.main()
