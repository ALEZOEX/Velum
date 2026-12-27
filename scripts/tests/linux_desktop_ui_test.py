"""Offline-only checks. Do not initialize GTK, AT-SPI or a desktop session."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location(
    'linux_desktop_ui', Path(__file__).resolve().parents[1] / 'test-linux-desktop-ui.py')
ui = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ui)

VISIBLE = {'/tmp': '3', '/run': '4', '/proc': '2'}
MOUNTS = """1 0 0:1 / / rw - ext4 root rw
2 1 0:2 / /proc rw - proc proc rw
3 1 0:3 / /tmp rw - tmpfs tmpfs rw
4 1 0:4 / /run rw - tmpfs tmpfs rw"""


class DesktopUITest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir='/tmp')
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.token = self.root / 'token'
        self.token.write_text('synthetic' * 8)
        self.env = dict(HOME=tmp.name, XDG_RUNTIME_DIR=tmp.name,
                        VELUM_CONFIG_DIR=str(self.root / 'config'),
                        VELUM_TOKEN_FILE=str(self.token))

    @patch.object(ui.subprocess, 'Popen')
    @patch.object(ui.sys, 'argv', ['test', '--bundle', '/bundle'])
    @patch.object(Path, 'read_text', return_value='0 0 4294967295')
    @patch.object(ui.os, 'getuid', return_value=0)
    def test_refuse_initial_user_namespace_before_spawn(self, uid, read, spawn):
        with self.assertRaisesRegex(ui.Failure, 'map-root-user'):
            ui.main()
        spawn.assert_not_called()

    def test_hidden_mounts_do_not_mask_visible_nested_mounts(self):
        overlaid = MOUNTS + """
5 4 0:5 / /run/old rw - tmpfs tmpfs rw
6 3 0:6 / /tmp/old rw - tmpfs tmpfs rw
7 3 0:7 / /tmp rw - tmpfs tmpfs rw
8 4 0:8 / /run rw - tmpfs tmpfs rw
9 2 0:9 / /proc rw - proc proc rw"""
        visible = {'/tmp': '7', '/run': '8', '/proc': '9'}
        ui.check_mounts(overlaid, visible)
        for bad in (overlaid.replace('5 4 ', '5 8 '), overlaid.replace('6 3 ', '6 7 '),
                    overlaid.replace('/ /run rw - tmpfs', '/sub /run rw - tmpfs')):
            with self.assertRaises(ui.Failure):
                ui.check_mounts(bad, visible)

    def test_require_private_mounts(self):
        ui.check_mounts(MOUNTS, VISIBLE)
        for unsafe in (MOUNTS.replace('/run', '/other'), MOUNTS.replace('/tmp', '/var'),
                       MOUNTS.replace('tmpfs', 'ext4'), MOUNTS.replace('/tmp rw', '/tmp rw shared:2'),
                       MOUNTS + '\n5 4 0:5 / /run/user rw - tmpfs tmpfs rw'):
            with self.subTest(unsafe=unsafe), self.assertRaises(ui.Failure):
                ui.check_mounts(unsafe, VISIBLE)

    @patch.object(Path, 'exists', return_value=False)
    def test_discard_inherited_bus_display_and_loader(self, exists):
        env = ui.private_env(dict(self.env, WAYLAND_DISPLAY='host', DISPLAY='host',
                                  DBUS_SESSION_BUS_ADDRESS='host', LD_PRELOAD='host'))
        self.assertNotIn('host', env.values())
        self.assertEqual(env['DISPLAY'], ':77')
        self.assertEqual(env['DBUS_SESSION_BUS_ADDRESS'], f'unix:path={self.root}/ui-bus')

    def test_refuse_reused_config_or_external_path(self):
        for key in self.env:
            with self.subTest(key=key), self.assertRaises(ui.Failure):
                ui.private_env({**self.env, key: '/home/user'})
        config = Path(self.env['VELUM_CONFIG_DIR'])
        config.mkdir()
        (config / 'profiles.json').write_text('{}')
        with self.assertRaises(ui.Failure):
            ui.private_env(self.env)

    def test_only_exact_profile_and_explicit_empty_document_pass(self):
        path = self.root / 'profiles.json'
        row = dict(name=ui.NAME, uri=ui.URI)
        self.assertFalse(ui.stored(path, False))
        for profiles, subscriptions, present, empty in (
                ([row], [], True, False), ([], [], False, True),
                ([dict(row, uri='unexpected')], [], False, False),
                ([dict(row, subscriptionId='id')], [], False, False),
                ([row, row], [], False, False), ([], [{}], False, False)):
            with self.subTest(profiles=profiles):
                path.write_text(json.dumps(dict(profiles=profiles, subscriptions=subscriptions)))
                self.assertEqual(ui.stored(path, True), present)
                self.assertEqual(ui.stored(path, False), empty)

    def test_only_inspect_own_process(self):
        other = Mock(get_process_id=lambda: 42)
        own = Mock(get_process_id=lambda: 7, get_child_count=lambda: 0,
                   get_name=lambda: ui.ADD, get_n_actions=lambda: 1,
                   get_action_name=lambda index: 'Tap')
        desktop = Mock(get_child_count=lambda: 2, get_child_at_index=[other, own].__getitem__)
        self.assertEqual(ui.snapshot(desktop, 7), [(own, ui.ADD, ['tap'])])
        other.get_name.assert_not_called()

    def test_ambiguous_or_partial_action_is_not_clicked(self):
        button = Mock()
        rows = [(button, ui.SAVE, ['tap']), (button, ui.ADD, ['focus'])]
        self.assertIsNone(ui.find(rows, ui.ADD, True))
        self.assertEqual(ui.find(rows, ui.SAVE, True), (button, 0))
        with self.assertRaises(ui.Failure):
            ui.find(rows * 2, ui.SAVE, True)
        button.do_action.assert_not_called()

    def test_diagnostic_never_echoes_arbitrary_text_or_action(self):
        node = Mock()
        node.get_role.return_value.value_nick = 'button'
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            ui.diagnose([(node, ui.NAME + ' private-content', ['tap', 'private-action'])])
        self.assertIn(ui.NAME, output.getvalue())
        self.assertNotIn('private', output.getvalue())


    def test_unlabelled_icon_groups_require_exact_context(self):
        profile = (Mock(), ui.NAME + ' VLESS', [])
        title = (Mock(), ui.NAME, [])
        add = (Mock(), ui.ADD, ['tap'])
        icons = [(Mock(), '', ['tap']) for _ in range(3)]
        for node, _, _ in icons:
            node.get_role.return_value.value_nick = 'button'
        tabs = [(Mock(), ui.TABS, ['tap']), (Mock(), ui.INSPECTOR, ['tap'])]
        self.assertEqual(ui.icon_action([profile, icons[0], add], ui.DETAILS), (icons[0][0], 0))
        self.assertEqual(ui.icon_action([title, *icons, *tabs], ui.DELETE), (icons[1][0], 0))
        for unsafe in ([profile, *icons, add], [title, icons[0], icons[1], *tabs],
                       [title, title, *icons, *tabs], [*icons, *tabs], [profile, *icons]):
            self.assertIsNone(ui.icon_action(unsafe, ui.DELETE))
            self.assertIsNone(ui.icon_action(unsafe, ui.DETAILS))

    def test_round_trip_requires_two_processes_and_confirmation(self):
        config = Path(self.env['VELUM_CONFIG_DIR'])
        config.mkdir()
        state = ['home']
        events = []
        profile = dict(uri=ui.URI, name=ui.NAME, subscriptionId=None)

        def save(rows):
            (config / 'profiles.json').write_text(json.dumps(
                dict(profiles=rows, subscriptions=[])))

        @contextlib.contextmanager
        def fake_process(binary):
            events.append('launch')
            if events.count('launch') == 2:
                self.assertEqual(state[0], 'saved')
                state[0] = 'reopened'
            yield Mock(pid=len(events), poll=lambda: None)

        def transition(label, new):
            events.append(label)
            state[0] = new
            if new == 'saved':
                save([profile])
            if new == 'empty':
                save([])
            return True

        def button(label, new):
            return Mock(do_action=lambda i: transition(label, new)), label, ['tap']

        def screen(desktop, pid):
            field = Mock()
            name = (Mock(), ui.NAME, [])
            return {
                'home': [button(ui.ADD, 'editing')],
                'editing': [(field, ui.FIELD, []), button(ui.PASTE, 'preview')],
                'preview': [(Mock(), ui.PREVIEW, []), button(ui.SAVE, 'saved')],
                'saved': [name],
                'reopened': [name, button(ui.DETAILS, 'inspector')],
                'inspector': [name, button(ui.DELETE, 'confirm'), (Mock(), ui.INSPECTOR, [])],
                'confirm': [name, (Mock(), ui.PROMPT, []), button(ui.CONFIRM, 'empty')],
                'empty': [(Mock(), ui.SAVE, [])],
            }[state[0]]

        clipboard = Mock(set_text=lambda text, size: events.append(text))
        glib = Mock()
        glib.MainContext.default.return_value.iteration.return_value = False
        with (
            patch.object(ui, 'isolated_clipboard', return_value=clipboard),
            patch.dict(ui.os.environ, self.env),
            patch.object(ui, 'process', fake_process),
            patch.object(ui, 'snapshot', screen),
            patch.object(ui.time, 'sleep', side_effect=AssertionError('unexpected wait')),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            ui.exercise(Mock(), glib, 'velum', False)
        clipboard.clear.assert_called_once_with()
        self.assertEqual(events, ['launch', ui.ADD, ui.URI, ui.PASTE, ui.SAVE,
                                  'launch', ui.DETAILS, ui.DELETE, ui.CONFIRM])


if __name__ == '__main__':
    unittest.main()
