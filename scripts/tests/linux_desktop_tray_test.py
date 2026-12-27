"""Offline checks only. No GI imports, Xlib calls, D-Bus or child processes."""
from contextlib import nullcontext, redirect_stdout
import importlib.util
import io
from pathlib import Path
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location(
    'tray', Path(__file__).resolve().parents[1] / 'test-linux-desktop-tray.py')
tray = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tray)
NAME = tray.ITEM + '-42-1'


class TrayTest(unittest.TestCase):
    @patch.object(tray.ui.subprocess, 'Popen')
    @patch.object(tray.sys, 'argv', ['test', '--bundle', '/bundle'])
    @patch.object(Path, 'read_text', return_value='0 0 4294967295')
    @patch.object(tray.os, 'getuid', return_value=0)
    def test_isolation_precedes_launch(self, uid, read, spawn):
        with self.assertRaisesRegex(tray.ui.Failure, 'map-root-user'):
            tray.main()
        spawn.assert_not_called()

    def test_registration_matches_bus_credentials(self):
        for sender_pid, owner_pid, name in [(42, 7, NAME), (7, 42, NAME),
                                             (42, 42, tray.ITEM + '-420-1')]:
            with self.assertRaises(tray.ui.Failure):
                tray.registration(42, ':1.2', name, Mock(side_effect=[sender_pid, owner_pid]))
        self.assertEqual(tray.registration(42, ':1.2', NAME, Mock(return_value=42)),
                         (NAME, '/StatusNotifierItem'))
        self.assertEqual(tray.registration(42, ':1.2', '/item',
                         Mock(side_effect=[42, [NAME], ':1.2', 42])), (NAME, '/item'))
        with self.assertRaises(tray.ui.Failure):
            tray.registration(42, ':1.2', '/item', Mock(side_effect=[42, [NAME], ':1.3']))

    def test_verify_live_item_by_unique_owner(self):
        panel = Mock(app=Mock(pid=42), item=(NAME, '/item'))
        panel.lookup.side_effect = [':1.2', 8, ':1.2', 42, ':1.2', 42]
        with self.assertRaisesRegex(tray.ui.Failure, 'owner changed'):
            tray.Panel.verify_item(panel)
        panel.call.assert_not_called()
        panel.call.side_effect = ['Passive', 'Active']
        with self.assertRaisesRegex(tray.ui.Failure, 'inactive'):
            tray.Panel.verify_item(panel)
        tray.Panel.verify_item(panel)
        panel.call.assert_called_with(':1.2', '/item', tray.BUS + '.Properties', 'Get',
                                      '(ss)', (tray.ITEM, 'Status'))

    def test_no_close_on_foreign_window_or_missing_protocol(self):
        x = object.__new__(tray.XServer)
        x.lib = Mock()
        x.display = None
        x.atom = Mock(return_value=5)
        x.property = Mock(return_value=[7])
        with self.assertRaisesRegex(tray.ui.Failure, 'lost Velum'):
            x.delete(100, 42)
        x.mapped = Mock(return_value=True)
        with self.assertRaisesRegex(tray.ui.Failure, 'WM_DELETE_WINDOW unavailable'):
            x.delete(100, 42)
        x.lib.XSendEvent.assert_not_called()
        x.property.return_value = [5]
        x.delete(100, 42)
        args = x.lib.XSendEvent.call_args.args
        self.assertEqual(args[1:4], (100, False, 0))
        msg = args[4]._obj.client
        self.assertEqual((msg.window, msg.type, msg.format, msg.data[0]), (100, 33, 32, 5))

    def simulate(self, fault=None):
        panels = []
        app = Mock(pid=42, poll=lambda: None)
        x = Mock(find=lambda pid: 100)
        x.visible = True
        x.mapped = lambda window, pid: x.visible

        def create_panel():
            panel = Mock(item=None, reads=0, failed=False)
            panels.append(panel)
            panel.close.side_effect = lambda: setattr(x, 'visible', fault != 'stuck')
            return panel

        def dispatch(block):
            panel = panels[-1]
            if not panel.close.called:
                panel.item = NAME
                if not x.visible:
                    panel.reads += 1
                    if fault == 'flash':
                        x.visible = True
            return False

        def delete(window, pid):
            self.assertEqual((window, pid), (100, 42))
            x.visible = False
            if fault == 'crash':
                app.poll = lambda: 1

        x.delete.side_effect = delete
        with patch.object(tray.time, 'sleep'), patch.object(tray.time, 'monotonic',
                side_effect=range(100)), redirect_stdout(io.StringIO()):
            tray.exercise(lambda: nullcontext(app), x, Mock(iteration=dispatch), create_panel)
        self.assertEqual(x.delete.call_count, 2)
        self.assertEqual([p.verify_item.call_count for p in panels], [2, 1])
        for panel in panels:
            panel.close.assert_called_once()

    def test_two_host_lifetimes(self):
        self.simulate()

    def test_missing_recovery_transient_hide_and_exit_fail(self):
        for fault, reason in [('stuck', 'automatic recovery'), ('flash', 'hide to tray'),
                              ('crash', 'exited')]:
            with self.subTest(fault=fault), self.assertRaisesRegex(tray.ui.Failure, reason):
                self.simulate(fault)


if __name__ == '__main__':
    unittest.main()
