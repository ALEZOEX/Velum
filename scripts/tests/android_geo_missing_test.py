"""Offline regression checks for signed Android missing Geo preselection."""
from argparse import Namespace
from types import SimpleNamespace
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'missing_geo', Path(__file__).resolve().parents[1] / 'test-android-geo-missing.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class MissingGeoTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.args = Namespace(disposable=True)
        self.titles = ['GeoIP · ru', 'GeoSite · epicgames', 'GeoSite · playstation',
                       'GeoSite · riot', 'GeoSite · steam', 'GeoSite · xbox']
        self.unchecked = None
        e = self.events = Mock()
        e.candidate.return_value = ('signed.apk', 24000)
        e.control.return_value = 'search'
        e.ui.side_effect = self.observe
        self.isolation = lab.LAB['isolation']
        self.enterContext(patch.dict(lab.LAB, isolation=e.isolation))
        self.enterContext(patch.dict(lab.SIGNED, candidate=e.candidate))
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.guard))
        self.enterContext(patch.dict(lab.ROUTING, restart_editor=e.editor))
        self.enterContext(patch.dict(lab.CATALOG, control=e.control, select_status=e.status))
        self.enterContext(patch.dict(lab.CATALOG['SUBSCRIPTION'], pick_file=e.pick))
        self.enterContext(patch.dict(vars(lab), ui=e.ui, tap=e.tap, shell=e.shell))

    def observe(self, target, *labels, **kwargs):
        if target == lab.NOTICE:
            return {'content-desc': '\n'.join([target, '', *self.titles, '', 'Details'])}
        if target in self.titles:
            return {'checkable': 'true', 'checked': 'false' if target == self.unchecked else 'true'}
        return target

    def test_exact_selection_without_download_or_save(self):
        lab.run(self.args)
        e = self.events
        name, = e.pick.call_args.args
        path = '/sdcard/Download/' + name
        timeline = iter(e.mock_calls)
        for expected in [
            call.isolation(), call.candidate(self.args), call.install('signed.apk', 24000, replace=False),
            call.editor(1), call.guard(installed=True),
            call.shell(f'cat >> {path}', data=lab.PROFILE.read_bytes()), call.pick(name),
            call.guard(installed=True), call.shell(f'rm -f {path} && test ! -e {path}'),
            call.tap('Открыть геобазы'), call.tap('Выбрать для импорта (6)'),
            call.tap('Отменить выбор'), call.status('Не скачаны'),
            call.ui('Не скачаны · найдено 45 из 45', lab.SELECT),
            call.editor(1), call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)
        self.assertEqual(e.tap.call_args_list, [
            call('Действия с профилем'), call('Импорт из файла'), call('Открыть геобазы'),
            call(lab.SELECT), *([call('search'), call('Очистить поиск')] * 6), call(lab.CANCEL)])
        for title in self.titles:
            e.ui.assert_any_call(title, 'Все наборы · найдено 1 из 45',
                                 'Скачать выбранные (6)', 'Отменить выбор', unique=True)
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))

    def test_refuses_unisolated_run_before_candidate_or_adb(self):
        env = SimpleNamespace(environ={}, stat=lambda path: SimpleNamespace(st_ino=42))
        links = b'[{"ifname":"lo","flags":["UP"]},{"ifname":"eth0","flags":["UP"]}]'
        self.events.isolation.side_effect = self.isolation
        with patch.dict(self.isolation.__globals__, os=env, sys=SimpleNamespace(platform='linux')), \
                patch('subprocess.check_output', return_value=links), \
                self.assertRaisesRegex(Failure, 'isolated network'):
            lab.run(self.args)
        self.assertEqual(self.events.mock_calls, [call.isolation()])

    def test_loss_of_isolation_stops_search(self):
        self.events.isolation.side_effect = [None, Failure('unexpected interface')]
        with self.assertRaisesRegex(Failure, 'unexpected interface'):
            lab.run(self.args)
        self.events.control.assert_not_called()

    def test_rejects_other_pinned_example_before_install(self):
        with patch.object(lab, 'PROFILE', lab.ROUTING['EXAMPLE']):
            with self.assertRaisesRegex(Failure, 'five-game'):
                lab.run(self.args)
        self.events.install.assert_not_called()

    def test_wrong_dialog_list_stops_and_removes_file(self):
        self.titles[-1] = 'GeoIP · by'
        with self.assertRaisesRegex(Failure, 'Unexpected missing'):
            lab.run(self.args)
        name, = self.events.pick.call_args.args
        path = '/sdcard/Download/' + name
        self.events.shell.assert_called_with(f'rm -f {path} && test ! -e {path}')
        self.assertNotIn(call('Открыть геобазы'), self.events.tap.call_args_list)

    def test_six_selected_with_wrong_membership_fails(self):
        self.unchecked = 'GeoSite · riot'
        with self.assertRaisesRegex(Failure, 'geosite:riot'):
            lab.run(self.args)
        self.events.status.assert_not_called()


if __name__ == '__main__':
    unittest.main()
