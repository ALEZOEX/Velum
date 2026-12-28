"""Verify the offline Geo recovery harness without an emulator or networking."""
import importlib.util
from pathlib import Path
import struct
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


spec = importlib.util.spec_from_file_location(
    'geo_retry', Path(__file__).resolve().parents[1] / 'test-android-geo-retry.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class GeoRetryTest(unittest.TestCase):
    def setUp(self):
        for target in ('socket.socket', 'subprocess.Popen'):
            self.enterContext(patch(target, side_effect=AssertionError('Offline only')))

    def test_hosted_mode_must_still_pass_preparation_before_install(self):
        for hosted in (True, False):
            guard = Mock(side_effect=lab.PREP['LAB']['Failure']('not a fresh AVD'))
            with self.subTest(hosted=hosted), patch.dict(lab.PREP, guard=guard):
                with self.assertRaisesRegex(lab.PREP['LAB']['Failure'], 'fresh AVD'):
                    lab.run(SimpleNamespace(disposable=True, hosted=hosted))
                guard.assert_called_once_with(disposable_local=not hosted)

    def test_dns_replies_only_to_the_fixture_name_and_address_types(self):
        prefix = struct.pack('!6H', 23, 0x0100, 1, 0, 0, 0)
        name = b'\x03raw\x11githubusercontent\x03com\x00'
        q = prefix + name + struct.pack('!HH', 1, 1)
        reply = lab.answer(q)
        self.assertEqual(struct.unpack_from('!6H', reply), (23, 0x8580, 1, 1, 0, 0))
        self.assertEqual(reply[12:len(q)], q[12:])
        self.assertEqual(reply[len(q):], struct.pack('!HHHIH4B', 0xc00c, 1, 1, 0, 4, 198, 51, 100, 27))
        q6 = prefix + name + struct.pack('!HH', 28, 1)
        self.assertEqual(lab.answer(q6), struct.pack('!6H', 23, 0x8580, 1, 0, 0, 0) + q6[12:])
        for invalid in [q[:11], q[:-1], q.replace(b'raw', b'bad'), reply,
                        q[:-4] + struct.pack('!HH', 16, 1), q[:-2] + b'\x00\x02']:
            self.assertIsNone(lab.answer(invalid))

    def test_refuses_foreign_route_before_binding(self):
        with patch.dict(lab.PREP['PEER'], isolation=Mock()), \
                patch('subprocess.check_output', return_value=b'[{"dev":"eth0","type":"unicast"}]'), \
                self.assertRaisesRegex(lab.LAB['Failure'], 'private Geo'):
            with lab.failed_download():
                self.fail('External destination accepted')

    def test_retry_requires_a_new_clienthello(self):
        hello = Mock()
        hello.wait.return_value = False
        with self.assertRaisesRegex(lab.LAB['Failure'], 'ClientHello'):
            lab.wait_failure(hello, (2, 1))

    def test_catalog_navigation_preserves_context_with_pending_rules(self):
        open_catalog = lab.GEO['CATALOG']['open_catalog']
        for home, neighbor in [(None, 'Приложения VPN'), ('First', 'Правила подписки')]:
            with self.subTest(home=home):
                ui = Mock(return_value={'bounds': '[100,500][300,620]', 'enabled': 'true'})
                with patch.dict(open_catalog.__globals__, ui=ui, tap=Mock(), shell=Mock()):
                    open_catalog(pending_subscription_home=home)
                self.assertEqual(ui.call_args_list[0].args, ('Настройки', home or 'Добавить сервер'))
                self.assertEqual(ui.call_args_list[1].args, ('Профили маршрутизации', neighbor))
                self.assertEqual(ui.call_args_list[-1].args, ('Наборы GeoIP и GeoSite', 'Фильтр по состоянию'))

    def test_pending_rules_push_profiles_below_settings_viewport(self):
        self.check_settings_scroll('Подключение')

    def test_routing_section_above_fold(self):
        self.check_settings_scroll('Маршрутизация VPN')

    def check_settings_scroll(self, heading):
        def screen(*labels):
            return '<hierarchy>' + ''.join(
                f'<node package="app.velum" content-desc="{label}" '
                'bounds="[50,550][150,650]" enabled="true"/>' for label in labels
            ) + '</hierarchy>'

        open_catalog = lab.GEO['CATALOG']['open_catalog']
        wait = open_catalog.__globals__['ui']
        home = screen('First', 'Настройки', 'VPN', 'Правила подписки')
        top = screen('Серверы', 'VPN', 'Настройки', heading, 'Правила подписки')
        dumps = Mock(side_effect=[
            home, home, top, top, screen('Профили маршрутизации'),
            screen('Профили маршрутизации', 'Правила подписки'),
            screen('Готовые режимы'), screen('Геобазы'),
            screen('Наборы GeoIP и GeoSite', 'Фильтр по состоянию'),
        ])
        actions = []

        def capture(command, **kwargs):
            if command.startswith('input swipe'):
                actions.append((dumps.call_count, 'swipe'))

        def tap(node):
            actions.append((dumps.call_count, node.get('content-desc')))

        with patch.dict(wait.__globals__, shell=dumps, time=Mock(monotonic=lambda: 0)), \
                patch.dict(open_catalog.__globals__, shell=capture, tap=tap):
            open_catalog(pending_subscription_home='First')
        self.assertEqual(actions, [(1, 'Настройки'), (3, 'swipe'), (6, 'Профили маршрутизации'),
                                   (7, 'swipe'), (8, 'Геобазы')])

    def test_error_and_retry_require_unavailable_acceptance_and_empty_cache(self):
        hello = threading.Event()
        hello.set()
        box = {'enabled': 'true', 'bounds': '[1,1][3,4]'}
        labels = [[lab.FAILURE], [lab.RETRY], [lab.REVIEW['ACCEPT']]]
        check = Mock()
        with patch.dict(lab.REVIEW['X'], app_screens=lambda: iter([labels]), label_lines=lambda x: x), \
                patch.dict(lab.GEO, check_store=check):
            with patch.object(lab, 'ui', return_value=box), \
                    self.assertRaisesRegex(lab.LAB['Failure'], 'Direct policy'):
                lab.wait_failure(hello, (2, 1))
            check.assert_not_called()
            with patch.object(lab, 'ui', side_effect=[box, {'enabled': 'false'}, box]) as ui:
                self.assertIs(lab.wait_failure(hello, (2, 1)), box)
                self.assertEqual([c.args[0] for c in ui.call_args_list],
                                 ['Закрыть', lab.REVIEW['ACCEPT'], lab.RETRY])
            check.assert_called_once_with({})


if __name__ == '__main__':
    unittest.main()
