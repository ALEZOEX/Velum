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
    @patch.object(ui, 'desktop_x', return_value='42')
    def test_server_jump_requires_deep_rows_and_preserves_selection(self, command):
        app = Mock(pid=42)
        app.poll.return_value = None
        config = Mock()
        profiles = [{'name': 'North001'}] + [{}] * 98 + [{'name': 'South100'}]

        def rows(*titles):
            return [(1, title, []) for title in titles]

        top = rows('North001', 'South002')
        ready = 'Enter — выбрать сервер'
        search = rows('North001', 'Сбросить фильтры', ready) + [
            (1, 'К выбранному серверу (Ctrl+J) — сбросить фильтры', ['tap'])]
        deep = rows('North099', 'South100', 'North101')
        reset = Mock()
        visible = rows('North001') + [(1, 'К выбранному серверу (Ctrl+J)', ['tap']),
                                      (reset, 'Сбросить фильтры', ['tap'])]

        def run(result, selected=99, connected=False):
            config.read_bytes.side_effect = [
                json.dumps(dict(selected=i, profiles=profiles)) for i in [0, 99, 99, selected, 0]]
            refresh = Mock(side_effect=[top, rows('South100', 'Сбросить фильтры', ready),
                                        search, search, result, search, visible, top])
            idle = Mock(side_effect=[True, True, True, not connected, True])
            with contextlib.redirect_stdout(io.StringIO()):
                ui.check_server_jump(app, refresh, config, idle)

        run(deep)
        self.assertEqual([item.args for item in command.call_args_list].count(('key', 'ctrl+j')), 1)
        reset.do_action.assert_called_once_with(0)
        with self.assertRaisesRegex(ui.Failure, 'changed selection'):
            run(deep, selected=0)
        with self.assertRaisesRegex(ui.Failure, 'connected VPN'):
            run(deep, connected=True)
        # Evaluate each predicate once, with no GUI polling in this offline test.
        def once(app, label, predicate):
            ui.require(predicate(), label)

        with patch.object(ui, 'wait', once):
            with self.assertRaisesRegex(ui.Failure, r'Ctrl\+J'):
                run(top)
            # The penultimate frame for "north00" still includes North001.
            search[2] = (1, 'North003', [])
            with self.assertRaisesRegex(ui.Failure, 'filtered list for North001'):
                run(deep)
            search[2] = (1, ready, [])
            search.pop()
            with self.assertRaisesRegex(ui.Failure, 'no accessible action'):
                run(deep)

    @patch.object(ui.os, 'readlink')
    @patch.object(Path, 'iterdir', autospec=True)
    @patch.object(Path, 'read_text')
    def test_proxy_proof_requires_connected_socket_owned_by_server(self, read, dirs, link):
        source, destination = 54321, 17983
        server = Path('/proc/7654/fd/8')
        row = '0: 0100007F:D431 0100007F:463F 01 0:0 00:0 0 0 0 381'
        dirs.return_value = [server]
        read.return_value = f'header\n{row}\n'
        link.return_value = 'socket:[381]'
        self.assertTrue(ui.owns_tcp(7654, source, destination))
        dirs.assert_called_once_with(server.parent)
        link.assert_called_once_with(server)
        self.assertFalse(ui.owns_tcp(7654, destination, source))
        link.return_value = 'socket:[382]'
        self.assertFalse(ui.owns_tcp(7654, source, destination))
        link.return_value = 'socket:[381]'
        for bad in (row.replace(' 01 ', ' 06 '), row.replace('0100007F', '0200007F'),
                    row + '\n' + row.replace('381', '382')):
            read.return_value = f'header\n{bad}\n'
            self.assertFalse(ui.owns_tcp(7654, source, destination))

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir='/tmp')
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.token = self.root / 'token'
        self.token.write_text('synthetic' * 8)
        self.env = dict(HOME=tmp.name, XDG_RUNTIME_DIR=tmp.name,
                        VELUM_CONFIG_DIR=str(self.root / 'config'),
                        VELUM_TOKEN_FILE=str(self.token))

    def test_console_requires_idle_proxy_without_tun(self):
        idle = dict(serviceMode='console', state='disconnected', connectionPending=False,
                    tunAllowed=False, mode='proxy', engineState='stopped', reconnectAttempts=0)
        ui.console_status(idle)
        for key, bad in dict(serviceMode='systemd', state='connected', connectionPending=True,
                             tunAllowed=True, mode='tun', engineState='starting', reconnectAttempts=1).items():
            with self.subTest(key=key), self.assertRaises(ui.Failure):
                ui.console_status({**idle, key: bad})
            with self.subTest(missing=key), self.assertRaises(ui.Failure):
                ui.console_status({k: v for k, v in idle.items() if k != key})

    @patch.object(ui, 'bundled_daemons')
    @patch.object(ui, 'listeners')
    def test_local_listener_must_be_only_loopback_api(self, listeners, daemons):
        api = ('tcp', '0100007F:6CC1', '123')
        for other in [('tcp', '00000000:6CC1', '123'), ('tcp6', '::1:6CC1', '123'),
                      ('tcp', '0100007F:0820', '124'), ('udp', '0100007F:6CC1', '123')]:
            for listeners.return_value in ([other], [api, other]):
                with self.assertRaises(ui.Failure):
                    ui.local_child(Mock(), Mock())
        daemons.assert_not_called()
        listeners.return_value = [api]
        daemons.return_value = []
        self.assertIsNone(ui.local_child(Mock(), Mock()))

    @patch.object(ui, 'window')
    @patch.object(ui, 'listeners')
    @patch.object(ui, 'bundled_daemons', return_value=[])
    @patch.object(Path, 'exists', return_value=False)
    def test_refuse_autostart_before_click(self, exists, daemons, listeners, window):
        listeners.side_effect = [[], [('tcp', '0100007F:6CC1', '123')]]
        press = Mock()
        refresh = Mock(return_value=[(Mock(), 'Запустить без службы', ['click'])])
        app = Mock()
        app.poll.return_value = None
        window.return_value.__enter__.return_value = (app, refresh, Mock(), press)
        with self.assertRaisesRegex(ui.Failure, 'before consent'):
            ui.first_launch(None, None, Path('/bundle/velum'), False, Mock())
        press.assert_not_called()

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

    def test_child_diagnostics_do_not_repeat_paths_or_tokens(self):
        private = b' /not/a/real/path?secret=synthetic'
        for error, kind in (
                (b'could not load libGLESv2.so.2', 'GLESv2 library'),
                (b'GLIBCXX_3.4.32 not found', 'C++ runtime version'),
                (b'cannot open shared object file', 'missing shared library'),
                (b'cannot open display', 'display unavailable'),
                (b'unknown crash', 'unclassified')):
            self.assertEqual(ui.startup_diagnostic(private + error + private), kind)

    def test_diagnostics_do_not_query_stale_nodes_after_a_failure(self):
        stale = Mock()
        stale.get_role.side_effect = RuntimeError('window already closed')
        with contextlib.redirect_stdout(io.StringIO()) as output:
            ui.diagnose([(stale, 'Параметры сервера private', ['tap', 'secret'])])
        self.assertIn('Параметры сервера', output.getvalue())
        self.assertNotIn('private', output.getvalue())
        self.assertNotIn('secret', output.getvalue())
        self.assertFalse(stale.method_calls)

    @patch.object(Path, 'exists', return_value=False)
    def test_discard_inherited_bus_display_and_loader(self, exists):
        env = ui.private_env(dict(self.env, WAYLAND_DISPLAY='host', DISPLAY='host',
                                  DBUS_SESSION_BUS_ADDRESS='host', LD_PRELOAD='host'))
        self.assertNotIn('host', env.values())
        self.assertEqual(env['DISPLAY'], ':77')
        self.assertEqual(env['LP_NUM_THREADS'], '2')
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

    def test_dialog_transition_requires_stable_target_and_never_replays_action(self):
        class TransportError(Exception):
            code = 42

        glib = Mock(Error=TransportError)
        glib.MainContext.default.return_value.iteration.return_value = False
        stale, current = Mock(), Mock()
        current.do_action.side_effect = TransportError('private field')
        server = (Mock(), 'South002', [])
        prompt = (Mock(), 'delete prompt', [])
        old = (stale, 'settings', ['tap'])
        new = (current, 'settings', ['press'])
        screens = [[server, prompt, old], [old], [server, old], [server, new], [server, new]]
        with (
            patch.object(ui, 'process') as process,
            patch.object(ui, 'snapshot', side_effect=screens) as snapshot,
            patch.object(ui.time, 'sleep'),
            self.assertRaisesRegex(ui.Failure, '^AT-SPI action after dialog code 42$'),
        ):
            process.return_value.__enter__.return_value.poll.return_value = None
            with ui.window(Mock(), glib, 'velum', False) as (_, _, _, press):
                press('settings', closed='delete prompt', visible='South002')
        stale.do_action.assert_not_called()
        current.do_action.assert_called_once_with(0)
        self.assertEqual(snapshot.call_count, len(screens))

    def test_ambiguous_or_partial_action_is_not_clicked(self):
        button = Mock()
        rows = [(button, ui.SAVE, ['tap']), (button, ui.ADD, ['focus'])]
        self.assertIsNone(ui.find(rows, ui.ADD, True))
        self.assertEqual(ui.find(rows, ui.SAVE, True), (button, 0))
        with self.assertRaises(ui.Failure):
            ui.find(rows * 2, ui.SAVE, True)
        button.do_action.assert_not_called()

    def test_application_editor_requires_exact_unique_title(self):
        app, node = Mock(), Mock()
        app.poll.return_value = None
        rows = [(node, f'Other\n{ui.APPLICATIONS}', ['tap']),
                (node, ui.APPLICATIONS + '?', ['tap']),
                (node, ui.APPLICATIONS + '\nОбход · по одобренным правилам', ['focus', 'tap'])]
        ui.press_titled_row(app, lambda: rows, ui.APPLICATIONS)
        node.do_action.assert_called_once_with(1)
        with self.assertRaises(ui.Failure):
            ui.press_titled_row(app, lambda: rows + rows, ui.APPLICATIONS)
        node.do_action.assert_called_once()

    @patch.object(ui.subprocess, 'run')
    def test_native_chooser_refuses_host_or_ambiguous_window(self, run):
        with patch.dict(ui.os.environ, DISPLAY=':0'), self.assertRaises(ui.Failure):
            ui.pick_probe(Mock(), Mock())
        run.assert_not_called()
        app = Mock(pid=19)
        app.poll.return_value = None
        with patch.dict(ui.os.environ, DISPLAY=':77'), patch.object(ui.os, 'getpid', return_value=1), \
                patch.object(Path, 'is_socket', return_value=True):
            run.return_value = Mock(returncode=0, stdout='120\n122\n')
            with self.assertRaises(ui.Failure):
                ui.pick_probe(app, Mock())
            self.assertEqual(run.call_count, 1)
            run.reset_mock()
            run.side_effect = [Mock(returncode=0, stdout=value) for value in ('120', '234')]
            with self.assertRaises(ui.Failure):
                ui.pick_probe(app, Mock())
            self.assertEqual([call.args[0][1] for call in run.call_args_list], ['search', 'getwindowpid'])

    def test_saved_application_policy_has_exact_local_scope(self):
        path = self.root / 'profiles.json'

        def save(data):
            path.write_text(json.dumps({'subscriptions': [data]}))

        save({})
        self.assertTrue(ui.app_mode(path, 'provider'))
        self.assertFalse(ui.app_mode(path, 'direct'))
        save({'sourceApps': dict(mode='direct', processes=[ui.PROBE])})
        self.assertTrue(ui.app_mode(path, 'direct'))
        self.assertFalse(ui.app_mode(path, 'provider'))
        self.assertFalse(ui.app_mode(path, 'only'))
        save({'sourceApps': dict(mode='direct', processes=[ui.PROBE, '/usr/bin/other'])})
        self.assertFalse(ui.app_mode(path, 'direct'))

    def test_tun_traffic_needs_an_explicit_catalog_before_any_fixture_can_start(self):
        argv = ['lab', '--bundle', '/tmp/bundle', '--subscription-traffic']
        with patch.object(ui.sys, 'argv', argv), patch.object(ui, 'check_isolation') as guard, \
                patch.object(ui, 'process') as child, self.assertRaisesRegex(ui.Failure, 'catalog'):
            ui.main()
        guard.assert_called_once_with()
        child.assert_not_called()

    def test_auto_requires_the_isolated_traffic_case(self):
        argv = ['lab', '--bundle', '/tmp/bundle', '--subscription-auto']
        with patch.object(ui.sys, 'argv', argv), patch.object(ui, 'process') as child, \
                self.assertRaisesRegex(ui.Failure, 'traffic lab'):
            ui.main()
        child.assert_not_called()

    def test_alias_refresh_requires_normal_full_xray_traffic_lab(self):
        for variant in ('alias', 'renamed'):
            argv = ['lab', '--bundle', '/tmp/bundle', f'--subscription-{variant}-refresh']
            for extra in ([], ['--subscription-traffic', '--subscription-auto'],
                          ['--subscription-traffic', '--subscription-original-json']):
                with self.subTest(variant=variant, extra=extra), patch.object(ui.sys, 'argv', argv + extra), \
                        patch.object(ui, 'check_isolation') as guard, self.assertRaisesRegex(ui.Failure, variant):
                    ui.main()
                guard.assert_not_called()

    def test_gui_route_probe_needs_selected_profile_and_active_tun(self):
        path = self.root / 'profiles.json'
        store = dict(selected=0, profiles=[{}, dict(name='South002')], subscriptions=[{}])
        path.write_text(json.dumps(store))
        peer, app, press = Mock(), Mock(), Mock()
        status = dict(state='running', mode='tun', engine='sing-box+xray')
        api = dict(idle=lambda: True, get=lambda _: status)

        def verify():
            ui.check_app_traffic(peer, 'provider', app, Mock(), press, path, api)

        with self.assertRaisesRegex(ui.Failure, 'profile'):
            verify()
        press.assert_not_called()
        path.write_text(json.dumps(dict(store, selected=1)))
        for key, wrong in [('state', 'connecting'), ('mode', 'proxy'), ('engine', 'sing-box')]:
            with self.subTest(key=key), patch.dict(status, {key: wrong}), \
                    self.assertRaisesRegex(ui.Failure, 'engine'):
                verify()
        peer.check.assert_not_called()
        events = []
        press.side_effect = events.append
        peer.check.side_effect = events.append
        peer.clean.side_effect = lambda: events.append('clean')
        app.poll.return_value = None
        with contextlib.redirect_stdout(io.StringIO()):
            verify()
        self.assertEqual(events, ['Подключить', 'provider', 'Отключить', 'clean'])

    def test_diagnostic_never_echoes_arbitrary_text_or_action(self):
        node = Mock()
        node.get_role.return_value.value_nick = 'button'
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            ui.diagnose([(node, ui.NAME + ' private-content', ['tap', 'private-action'])])
        self.assertIn(ui.NAME, output.getvalue())
        self.assertNotIn('private', output.getvalue())


    def test_unlabelled_actions_do_not_match_profile_controls(self):
        rows = [(Mock(), '', ['tap']), (Mock(), ui.DELETE + '?', ['tap'])]
        self.assertIsNone(ui.find(rows, ui.DELETE, True))
        self.assertIsNone(ui.find(rows, ui.DETAILS, True))

    @patch.object(ui.os, 'access')
    @patch.object(Path, 'is_file', return_value=True)
    def test_launcher_uses_only_known_executable_paths(self, is_file, access):
        for directory in ('/usr/libexec', '/usr/lib/at-spi2-core', '/usr/lib'):
            expected = Path(directory) / 'at-spi-bus-launcher'
            access.side_effect = lambda path, mode: path == expected and mode == ui.os.X_OK
            self.assertEqual(ui.launcher_path(), expected)
        access.side_effect = None
        access.return_value = False
        with self.assertRaisesRegex(ui.Failure, 'at-spi-bus-launcher'):
            ui.launcher_path()

    def test_profile_selection_needs_idle_screen_and_exact_unique_row(self):
        target = Mock()
        action = (target, ui.SECOND + '\nVLESS\n· TCP', ['focus', 'tap'])
        idle = (Mock(), ui.IDLE, [])
        selected = (Mock(), ui.FIRST + '\nVLESS', [])
        rows = [idle, selected, action]
        self.assertEqual(ui.profile_action(rows, ui.SECOND, ui.FIRST), (target, 1))
        for bad in ([selected, action], [idle, action],
                    rows + [(Mock(), ui.SOURCE, [])], rows + [selected],
                    [idle, (Mock(), 'Tooltip\n' + ui.FIRST, []), action],
                    [idle, selected, (target, ui.SECOND + '0', ['tap'])],
                    [idle, (Mock(), ui.FIRST, ['tap']), action]):
            self.assertIsNone(ui.profile_action(bad, ui.SECOND, ui.FIRST))
        with self.assertRaisesRegex(ui.Failure, 'ambiguous'):
            ui.profile_action(rows + [action], ui.SECOND, ui.FIRST)
        target.do_action.assert_not_called()

    @patch.object(ui, 'accessible_text', return_value='')
    def test_private_inspector_rejects_leaked_data_and_missing_sni(self, _read):
        inspector = (Mock(), ui.INSPECTOR, ['tap'])
        sni = (Mock(), 'ui.invalid', [])
        ui.check_private_inspector([inspector, sni])
        for rows in ([inspector], [sni], [inspector, sni, (Mock(), ui.COPY_JSON, [])],
                     [inspector, sni, (Mock(), ui.HIDE_ACCESS, [])],
                     [inspector, sni, (Mock(), ui.URI, [])]):
            with self.assertRaises(ui.Failure):
                ui.check_private_inspector(rows)

    def test_selectable_value_can_have_an_empty_accessible_name(self):
        inspector = (Mock(), ui.INSPECTOR, ['tap'])
        node = Mock()
        rows = [inspector, (node, '', [])]
        with patch.object(ui, 'accessible_text', side_effect=['', 'ui.invalid', '', ui.URI]):
            ui.check_private_inspector(rows)
            with self.assertRaisesRegex(ui.Failure, 'unexpected credential disclosure'):
                ui.check_private_inspector(rows)

    def test_round_trip_then_library_selection_across_restarts(self):
        config = Path(self.env['VELUM_CONFIG_DIR'])
        config.mkdir()
        state = ['home']
        events = []
        selected = []
        store = config / 'profiles.json'

        def seed(path):
            self.assertEqual(path, store)
            self.assertTrue(ui.stored(path, False))
            events.append('seed')
            selected.append(ui.SOURCE)

        checks = []

        def matches(path, name):
            checks.append(name)
            return path == store and selected == [name]

        library = Mock(seed=seed, matches=matches, xray_feed=lambda: 'fixture-json')
        profile = dict(uri=ui.URI, name=ui.NAME, subscriptionId=None)

        def save(rows):
            (config / 'profiles.json').write_text(json.dumps(
                dict(profiles=rows, subscriptions=[])))

        @contextlib.contextmanager
        def fake_process(binary, env=None):
            self.assertIsNone(env)
            events.append('launch')
            if events.count('launch') == 2:
                self.assertEqual(state[0], 'saved')
                state[0] = 'reopened'
            if events.count('launch') >= 3:
                state[0] = 'atlas'
            yield Mock(pid=len(events), poll=lambda: None)

        def transition(label, new):
            events.append(label)
            state[0] = new
            if label in (ui.FIRST, ui.SECOND):
                selected[:] = [label]
            if new == 'saved':
                save([profile])
            if new == 'empty':
                save([])
            return True

        def button(label, new):
            return Mock(do_action=lambda i: transition(label, new)), label, ['tap']

        def screen(desktop, pid):
            if state[0] == 'atlas':
                return [(Mock(), ui.SOURCE, []), button(ui.PROVIDER, 'boreal')]
            if state[0] == 'boreal':
                return [(Mock(), ui.IDLE, [])] + [
                    (button(label, 'boreal')[0], label + '\nVLESS', [] if label in selected else ['tap'])
                    for label in (ui.FIRST, ui.SECOND)]
            field = Mock()
            name = (Mock(), ui.NAME, [])
            return {
                'home': [button(ui.ADD, 'editing')],
                'editing': [(field, ui.FIELD, []), button(ui.PASTE, 'bulk')],
                'bulk': [(Mock(), ui.XRAY_PREVIEW, []), button(ui.PASTE, 'preview')],
                'preview': [(Mock(), ui.PREVIEW, []), button(ui.SAVE, 'saved')],
                'saved': [name],
                'reopened': [name, button(ui.DETAILS, 'inspector')],
                'inspector': [name, button(ui.DELETE, 'confirm'), button(ui.INSPECTOR, 'json'),
                              (Mock(), 'ui.invalid', []), button(ui.COPY_SNI, 'copied')],
                'copied': [(Mock(), ui.SNI_COPIED, []), button(ui.INSPECTOR, 'json')],
                'json': [(Mock(), ui.COPY_JSON, []), button(ui.HIDE_ACCESS, 'inspector')],
                'confirm': [name, (Mock(), ui.PROMPT, []), button(ui.CONFIRM, 'empty')],
                'empty': [(Mock(), ui.SAVE, [])],
            }[state[0]]

        clipboard = Mock(set_text=lambda text, size: events.append(text))
        clipboard.wait_for_text.return_value = 'ui.invalid'
        glib = Mock()
        glib.MainContext.default.return_value.iteration.return_value = False
        with (
            patch.object(ui, 'load_library', return_value=library),
            patch.object(ui, 'isolated_clipboard', return_value=clipboard),
            patch.dict(ui.os.environ, self.env),
            patch.object(ui, 'process', fake_process),
            patch.object(ui, 'snapshot', screen),
            patch.object(ui, 'accessible_text', return_value=''),
            patch.object(ui.time, 'sleep', side_effect=AssertionError('unexpected wait')),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            ui.exercise(Mock(), glib, 'velum', False)
        self.assertEqual(clipboard.clear.call_count, 3)
        self.assertEqual(events, ['launch', ui.ADD, 'fixture-json', ui.PASTE,
                                  ui.URI, ui.PASTE, ui.SAVE,
                                  'launch', ui.DETAILS, ui.COPY_SNI, ui.INSPECTOR, ui.HIDE_ACCESS,
                                  ui.DELETE, ui.CONFIRM,
                                  'seed', 'launch', ui.PROVIDER, ui.FIRST,
                                  'launch', ui.PROVIDER, ui.SECOND])
        self.assertEqual(selected, [ui.SECOND])
        self.assertEqual(checks, [ui.SOURCE, ui.SOURCE, ui.FIRST, ui.FIRST, ui.SECOND])


if __name__ == '__main__':
    unittest.main()
