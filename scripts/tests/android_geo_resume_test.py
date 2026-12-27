"""Offline regression checks for resuming a debug Android routing import."""
from argparse import Namespace
import importlib.util
import json
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch


spec = importlib.util.spec_from_file_location(
    'geo_resume', Path(__file__).resolve().parents[1] / 'test-android-geo-resume.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


class GeoResumeTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('builtins.print'))
        self.args = Namespace(disposable=True, apk=Path(__file__), catalog=Path(__file__).parent)
        self.files = {str(n): str(n).encode() for n in range(45)}
        self.enterContext(patch.dict(lab.CATALOG, TOTAL=len(self.files)))
        self.data = lab.MISSING['PROFILE'].read_bytes()
        self.profile = json.loads(self.data)
        self.profile.pop('format')
        default = dict(name='Основной', routeMode='global', rules=[])
        self.inactive = dict(routeProfile='Основной', routeMode='global', rules=[],
                             routeProfiles=[self.profile], routeFeeds={})
        self.active = dict(routeProfile=self.profile['name'], routeMode='rules',
                           rules=self.profile['rules'], routeProfiles=[default], routeFeeds={})
        self.states = [self.inactive, self.inactive, self.active, self.active]
        e = self.events = Mock()
        e.version.return_value = 42
        e.fixtures.return_value = self.files
        e.control.side_effect = lambda name, *labels: name
        e.ui.side_effect = self.observe
        e.shell.side_effect = self.command
        self.isolation = lab.LAB['isolation']
        self.enterContext(patch.dict(lab.LAB, isolation=e.isolation))
        self.enterContext(patch.dict(lab.UPGRADE, version=e.version, install=e.install, guard=e.guard))
        self.enterContext(patch.dict(lab.CATALOG, fixtures=e.fixtures, control=e.control))
        self.enterContext(patch.dict(lab.CATALOG['SUBSCRIPTION'], pick_file=e.pick))
        self.enterContext(patch.dict(lab.GEO, check_store=e.geo))
        # Exercise the actual staging, cleanup, editor and inactive store checks.
        for function in (lab.run, lab.MISSING['open_profile'], lab.GEO['import_bundle'],
                         lab.ROUTING['restart_editor']):
            self.enterContext(patch.dict(function.__globals__, ui=e.ui, tap=e.tap, shell=e.shell))

    def observe(self, target, *labels, **kwargs):
        if target == lab.MISSING['NOTICE']:
            titles = list(lab.MISSING['REQUIRED'].values())
            return {'content-desc': '\n'.join([target, '', *titles, '', 'Details'])}
        return target

    def command(self, cmd, **kwargs):
        if cmd == 'run-as app.velum cat no_backup/profiles.json':
            return json.dumps(dict(profiles=[], subscriptions=[], settings=self.states.pop(0))).encode()
        self.assertNotIn('run-as', cmd)
        self.assertNotIn('vpn', cmd.lower())
        return b''

    def test_only_two_picks_then_save_and_explicitly_activate(self):
        lab.run(self.args)
        e = self.events
        e.fixtures.assert_called_once_with(self.args.catalog, all_catalog=True)
        e.install.assert_called_once_with(self.args.apk.resolve(), 42, replace=False)
        profile, bundle = [item.args[0] for item in e.pick.call_args_list]
        self.assertNotEqual(profile, bundle)
        read = call.shell('run-as app.velum cat no_backup/profiles.json')
        restart = call.shell('am force-stop app.velum')
        timeline = iter(e.mock_calls)
        for expected in [
            call.isolation(), call.version(self.args.apk.resolve()), restart, call.geo({}),
            call.shell(f'cat >> /sdcard/Download/{profile}', data=self.data), call.pick(profile),
            call.shell(f'rm -f /sdcard/Download/{profile} && test ! -e /sdcard/Download/{profile}'),
            call.tap('Открыть геобазы'), call.guard(installed=True),
            call.shell(f'cat >> /sdcard/Download/{bundle}', data=lab.GEO['bundle'](self.files)),
            call.tap('Импорт геобаз из файла'), call.pick(bundle), call.tap('Установить (45)'),
            call.shell(f'rm -f /sdcard/Download/{bundle} && test ! -e /sdcard/Download/{bundle}'),
            call.geo(self.files), call.tap('Продолжить импорт профиля'),
            call.ui('Сохранить', 'Имя нового профиля', 'Отмена', unique=True, timeout=60),
            call.tap('Сохранить'), read, restart, read, call.tap('Основной'),
            call.tap(self.profile['name']),
            call.control('Правил в работе — 6. Напрямую — 1. Проверьте правила до подключения.'),
            call.ui('Выбрать профиль', 'Разрешить прямой выход?', 'Отмена', unique=True),
            call.tap('Выбрать профиль'), read, restart,
            call.control(self.profile['name'], 'Выбор профиля · 2'), read,
            call.geo(self.files), call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)
        self.assertEqual(self.states, [])
        self.assertEqual(e.tap.call_args_list.count(call('Импорт из файла')), 1)

    def test_requires_disposable_before_any_action(self):
        self.args.disposable = False
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(self.args)
        self.assertEqual(self.events.mock_calls, [])

    def test_host_refused_before_apk_or_adb(self):
        env = SimpleNamespace(environ={}, stat=lambda path: SimpleNamespace(st_ino=0xEFFFFFFD))
        self.events.isolation.side_effect = self.isolation
        with patch.dict(self.isolation.__globals__, os=env, sys=SimpleNamespace(platform='linux')), \
                self.assertRaisesRegex(Failure, 'private Linux'):
            lab.run(self.args)
        self.assertEqual(self.events.mock_calls, [call.isolation()])

    def test_reject_other_reviewed_example_and_unverified_catalog_before_install(self):
        with patch.dict(lab.MISSING, PROFILE=lab.ROUTING['EXAMPLE']), \
                self.assertRaisesRegex(Failure, 'five-game'):
            lab.run(self.args)
        self.events.fixtures.side_effect = Failure('Wrong SHA-256')
        with self.assertRaisesRegex(Failure, 'Wrong SHA-256'):
            lab.run(self.args)
        self.events.install.assert_not_called()
        self.events.shell.assert_not_called()

    def test_missing_resume_stops_without_reopening_profile(self):
        def observe(target, *labels, **kwargs):
            if target == 'Продолжить импорт профиля':
                raise Failure('Missing resume')
            return self.observe(target, *labels, **kwargs)

        self.events.ui.side_effect = observe
        with self.assertRaisesRegex(Failure, 'Missing resume'):
            lab.run(self.args)
        self.assertEqual(self.events.pick.call_count, 2)
        self.assertNotIn(call('Сохранить'), self.events.tap.call_args_list)

    def test_bad_geo_store_blocks_resume(self):
        self.events.geo.side_effect = [None, Failure('Wrong Geo bytes')]
        with self.assertRaisesRegex(Failure, 'Wrong Geo bytes'):
            lab.run(self.args)
        self.assertNotIn(call(lab.RESUME), self.events.tap.call_args_list)

    def test_automatic_activation_on_save_fails_before_selection(self):
        self.states[0] = self.active
        with self.assertRaisesRegex(Failure, 'Default routing profile'):
            lab.run(self.args)
        self.assertNotIn(call('Выбрать профиль'), self.events.tap.call_args_list)

    def test_reordered_rules_after_restart_fail(self):
        self.states[-1] = dict(self.active, rules=self.active['rules'][::-1])
        with self.assertRaisesRegex(Failure, 'rule order'):
            lab.run(self.args)

    def test_lost_default_or_feed_after_selection_fails(self):
        for change in (dict(routeProfiles=[]), dict(routeFeeds={'unexpected': {}})):
            with self.subTest(change=change), self.assertRaises(Failure):
                self.states = [dict(self.active, **change)]
                lab.check_active(self.profile)


if __name__ == '__main__':
    unittest.main()
