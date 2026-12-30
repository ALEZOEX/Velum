"""Offline checks for the expanded Xray release probe, without an emulator."""
from argparse import Namespace
import importlib.util
import json
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch
from xml.etree.ElementTree import Element


spec = importlib.util.spec_from_file_location(
    'signed_expanded', Path(__file__).resolve().parents[1] / 'test-android-signed-expanded.py')
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
Failure = lab.LAB['Failure']


def node(label, **attrs):
    return Element('node', {'content-desc': label, 'enabled': 'true', **attrs})


def row(number=7, top=500):
    return node(f'№{number} · North{number:03}\nVLESS · TCP · REALITY',
                clickable='true', bounds=f'[20,{top}][580,{top + 80}]')


def home(selected=None, *rows):
    nodes = [node('VPN'), node('Все серверы · 193'),
             node('', scrollable='true', bounds='[0,100][600,1100]'), *rows]
    if selected:
        nodes.extend([node('VPN выключен'), node('Подключить VPN', clickable='true'),
                      node(f"{'North' if selected % 2 else 'South'}{selected:03}\nVLESS · TCP · REALITY\nSNI · front{selected}.invalid")])
    return nodes


class SignedExpandedTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('subprocess.Popen', side_effect=AssertionError('Offline only')))
        self.enterContext(patch('socket.socket', side_effect=AssertionError('No network')))
        self.enterContext(patch('builtins.print'))
        self.args = Namespace(disposable=True, hosted=False, preview=8, previous=Path('old.apk'), apk=Path('new.apk'))
        self.events = e = Mock()
        e.candidate.return_value = (self.args.apk, 19007)
        e.shell.return_value = b''
        self.enterContext(patch.dict(lab.PREP, guard=e.preflight))
        self.enterContext(patch.dict(lab.SECTIONS, empty_imports=e.shortcuts))
        self.enterContext(patch.dict(lab.GEO, candidate=e.candidate))
        self.enterContext(patch.dict(lab.UPGRADE, install=e.install, guard=e.guard, launch=e.launch))
        e.ui.return_value = node('Файл', bounds='[50,320][150,400]')
        self.enterContext(patch.dict(lab.SUB, app_screens=e.screens))
        # run_path returns a copy. Patch the actual UI boundaries of each helper.
        for scope in (vars(lab), lab.SUB['import_file'].__globals__, lab.SIGNED['choose'].__globals__):
            self.enterContext(patch.dict(scope, ui=e.ui, shell=e.shell, tap=e.tap,
                                         control=e.control, pick_file=e.pick))

    def test_official_cli_accepts_numbered_preview(self):
        args = lab.expanded_parser().parse_args([
            '--disposable', '--previous', 'old.apk', '--apk', 'new.apk',
            '--official', '--hosted', '--preview', '9'])
        self.assertTrue(args.hosted)
        self.assertTrue(args.official)
        self.assertEqual(args.preview, 9)

    def test_hosted_shortcuts_require_official_isolated_guest(self):
        self.args.hosted = True
        self.args.official = False
        with self.assertRaisesRegex(Failure, 'official'):
            lab.run(self.args)
        self.assertFalse(self.events.mock_calls)
        self.args.official = True
        self.events.preflight.side_effect = lab.PREP['LAB']['Failure']('No hosted guest')
        with self.assertRaisesRegex(lab.PREP['LAB']['Failure'], 'hosted'):
            lab.run(self.args)
        self.assertEqual(self.events.mock_calls, [call.preflight()])

    def test_requires_disposable_and_verified_candidate_before_install(self):
        self.args.disposable = False
        with self.assertRaisesRegex(Failure, 'disposable'):
            lab.run(self.args)
        self.assertFalse(self.events.mock_calls)
        self.args.disposable = True
        self.events.candidate.side_effect = lab.GEO['LAB']['Failure']('Signing certificate mismatch')
        with self.assertRaisesRegex(lab.GEO['LAB']['Failure'], 'certificate mismatch'):
            lab.run(self.args)
        self.assertEqual(self.events.mock_calls, [call.candidate(self.args)])

    def test_live_process_cannot_pass_as_restart(self):
        self.events.shell.return_value = b'123\n'
        with self.assertRaisesRegex(Failure, 'still running'):
            lab.run(self.args)
        self.events.launch.assert_not_called()

    def test_large_file_preserves_every_transport_and_auto_boundary(self):
        data = lab.fixture()
        self.assertGreater(len(data), 1024 * 1024)
        self.assertLessEqual(len(data), 8 * 1024 * 1024)
        self.assertEqual(data, lab.EXPANDED['responses']()[1][1])
        auto, *rows = json.loads(data)
        self.assertEqual(len(rows), 193)
        self.assertEqual([rows[i - 1]['remarks'] for i in (7, 13)], ['North007', 'North013'])
        members = auto['outbounds']
        self.assertEqual(len(members), 191)
        for number, row in enumerate(rows, 1):
            proxy = row['outbounds'][0]
            stream = proxy['streamSettings']
            self.assertEqual(stream[stream['security'] + 'Settings']['serverName'],
                             f'front{number}.invalid')
            if number <= 191:
                tag = 'own' if number <= 4 else 'partner'
                self.assertEqual(members[number - 1], dict(proxy, tag=f'{tag}-{number:03}'))

    def test_preview_scrolls_after_picker_then_rechecks_selection_after_restart(self):
        self.args.hosted = self.args.official = True
        self.args.preview = 9
        e = self.events
        e.candidate.return_value = (self.args.apk, 19008)
        stable = row()
        e.screens.return_value = iter([home(193), home(None, row(top=940)), home(None, row(top=600)),
                                       home(None, row()), home(None, stable), home(7), home(7)])
        lab.run(self.args)
        self.assertEqual(e.mock_calls[:7], [
            call.preflight(), call.candidate(self.args), call.install(self.args.apk, 19008, replace=False),
            call.shell('am start -W -n app.velum/.MainActivity', timeout=45),
            call.shortcuts(isolated_clipboard=True, deny_camera=True), call.guard(installed=True),
            call.ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90)])
        timeline = e.mock_calls[e.mock_calls.index(call.ui('North193', 'Подключить VPN', unique=True)) + 1:]
        swipe = call.shell('input swipe 300 900 300 500 700')
        self.assertEqual(timeline, [
            call.screens(), swipe, call.screens(), swipe, call.screens(), call.screens(),
            call.screens(), call.tap(stable), call.screens(), call.guard(installed=True),
            call.shell('am force-stop app.velum'), call.shell('pidof app.velum || true'),
            call.launch('North007'), call.screens(), call.guard(installed=True)])

    def test_recent_requires_official_beta_two(self):
        for official, preview in [(False, 14), (True, 13)]:
            self.args.recent = True
            self.args.official = official
            self.args.preview = preview
            with self.assertRaisesRegex(Failure, 'official'):
                lab.run(self.args)
            self.assertFalse(self.events.mock_calls)
        self.args.preview = 14
        self.events.candidate.return_value = (self.args.apk, 29000)
        with self.assertRaisesRegex(Failure, 'beta.1'):
            lab.run(self.args)
        self.events.install.assert_not_called()

    def test_recent_returns_clears_and_restores_picker_selection(self):
        args = Namespace(disposable=True, previous=self.args.previous, apk=self.args.apk,
                         official=True, recent=True, preview=14, hosted=False)
        e = self.events
        e.candidate.return_value = (args.apk, 29001)
        shortcut = node(lab.RECENT, clickable='true')
        clear = node(lab.CLEAR, clickable='true')
        previous = node('South192\nДобавлен вручную', clickable='true')
        returned = node('North193\nДобавлен вручную', clickable='true')
        e.screens.return_value = iter([
            home(193, shortcut), [node(lab.RECENT), clear, previous],
            home(192, shortcut), [node(lab.RECENT), clear, returned],
            home(192, shortcut), home(192), home(192)])
        with patch.object(lab, 'home_selection') as scroll:
            lab.run(args)
        scroll.assert_called_once_with()
        self.assertEqual(e.tap.call_args_list[-7:-3], [
            call(shortcut), call(previous), call(shortcut), call(clear)])
        self.assertEqual(e.launch.call_args_list[-1], call('South192'))
        self.assertEqual(e.ui.call_args_list.count(call('Профилей 1 из 193')), 4)

    def test_recent_rejects_wrong_or_ambiguous_sheet_and_failed_clear(self):
        shortcut = node(lab.RECENT, clickable='true')
        clear = node(lab.CLEAR, clickable='true')
        previous = node('South192\nДобавлен вручную', clickable='true')
        for bad in [[previous, previous], [node('South192')], [node('North193')]]:
            self.events.screens.return_value = iter([home(193, shortcut), [node(lab.RECENT), clear, *bad]])
            with self.assertRaisesRegex(Failure, 'Missing recent'):
                lab.recent_selection()
            self.events.tap.assert_called_once_with(shortcut)
            self.events.tap.reset_mock()
        self.events.screens.return_value = iter([home(192, shortcut)])
        with self.assertRaises(Failure):
            lab.home_screen(192, cleared=True)

    def test_alpha_version_code_does_not_enable_preview_probe(self):
        self.args.preview = 0
        self.events.candidate.return_value = (self.args.apk, 24000)
        lab.run(self.args)
        self.events.screens.assert_not_called()

    def test_same_center_with_changing_bounds_requires_another_dump(self):
        moving = row()
        moving.set('bounds', '[20,490][580,590]')
        stable = row()
        self.events.screens.return_value = iter([home(193), home(None, moving), home(None, row()),
                                                home(None, stable), home(7), home(7)])
        lab.home_selection()
        self.events.tap.assert_called_once_with(stable)

    def test_tall_screen_selects_a_previously_hidden_row(self):
        self.events.screens.return_value = iter([home(193, row()), home(None, row(13)),
                                                home(None, row(13)), home(13), home(13)])
        lab.home_selection()
        self.events.tap.assert_called_once()
        self.events.launch.assert_called_once_with('North013')

    def test_unverified_or_ambiguous_home_never_taps(self):
        for frame in [home(None, row(), row()), home(None, row(top=100)), home(None, row())[1:],
                      home(None, row(), node('', scrollable='true')), home(None, node('№7 · North007')),
                      home(None, node('№7 · North0070\nprivate-marker'))]:
            self.events.screens.return_value = iter([home(193), frame])
            with self.assertRaises(Failure) as raised:
                lab.home_selection()
            self.assertNotIn('private-marker', str(raised.exception))
            self.events.tap.assert_not_called()

    def test_scroll_is_bounded_when_the_profile_is_missing(self):
        self.events.screens.return_value = iter([home(193)] + [home()] * 10)
        with self.assertRaisesRegex(Failure, 'did not scroll'):
            lab.home_selection()
        self.assertEqual(self.events.shell.call_count, 6)
        self.events.tap.assert_not_called()

    def test_wrong_card_sni_or_missing_status_never_retries_tap(self):
        wrong = home(7)
        wrong[-1].set('content-desc', 'North007\nSNI · front193.invalid')
        wrong.append(node('№7 · North007\nSNI · front7.invalid'))
        missing_status = [n for n in home(7) if lab.LAB['label'](n) != 'VPN выключен']
        missing_button = [n for n in home(7) if lab.LAB['label'](n) != 'Подключить VPN']
        disabled = home(7)
        disabled[-2].set('enabled', 'false')
        inert = home(7)
        inert[-2].set('clickable', 'false')
        for after in [[wrong], [missing_button], [disabled], [inert],
                      [home(7), missing_status], [home(7), home(193)]]:
            self.events.tap.reset_mock()
            self.events.screens.return_value = iter([home(193), home(None, row()), home(None, row()), *after])
            with self.assertRaises(Failure):
                lab.home_selection()
            self.events.tap.assert_called_once()

    def test_local_import_selection_and_restart(self):
        lab.run(self.args)
        e = self.events
        e.screens.assert_not_called()
        e.shortcuts.assert_not_called()
        e.install.assert_called_once_with(self.args.apk, 19007, replace=False)
        e.pick.assert_called_once()
        path = '/sdcard/Download/' + e.pick.call_args.args[0]
        timeline = iter(e.mock_calls)
        for expected in [
            call.candidate(self.args), call.install(self.args.apk, 19007, replace=False),
            call.shell(f'cat >> {path}', data=lab.fixture()), call.pick(e.pick.call_args.args[0]),
            call.ui('JSON Xray · новых профилей — 193 из 193', timeout=60),
            call.ui('Добавить только серверы', unique=True),
            call.ui('North001', 'Подключить VPN', unique=True, timeout=60),
            call.shell(f'rm -f {path} && test ! -e {path}'),
            call.ui('Профилей 1 из 193'),
            call.control('South190', 'SNI · front190.invalid', 'VLESS · XHTTP · TLS'),
            call.shell('am force-stop app.velum'), call.shell('pidof app.velum || true'),
            call.launch('South190'), call.ui('Профилей 1 из 193'),
            call.control('South192', 'SNI · front192.invalid', 'VLESS · XHTTP · TLS'),
            call.shell('am force-stop app.velum'), call.shell('pidof app.velum || true'),
            call.launch('South192'), call.ui('Профилей 1 из 193'),
            call.control('North193', 'SNI · front193.invalid', 'VLESS · TCP · REALITY'),
            call.ui('North193', 'Подключить VPN', unique=True), call.guard(installed=True),
        ]:
            self.assertIn(expected, timeline)
        self.assertFalse(any('run-as' in c.args[0] for c in e.shell.call_args_list))


if __name__ == '__main__':
    unittest.main()
