"""Offline checks for the expanded home feed using synthetic UI dumps."""
from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock, patch


probe = runpy.run_path(str(Path(__file__).with_name('test-android-signed-expanded.py')))
home_screen = probe['home_screen']
home_selection = probe['home_selection']
Failure = probe['LAB']['Failure']


def node(label, bounds='[30,400][470,460]'):
    return {'content-desc': label, 'enabled': 'true', 'clickable': 'true', 'bounds': bounds}


def home(number):
    return [node('VPN'), node('Все серверы · 193'), node('VPN выключен'), node('Подключить VPN'),
            node(f'North{number:03}\nSNI · front{number}.invalid'),
            {'scrollable': 'true', 'bounds': '[10,100][490,900]'}]


class ExpandedHomeTest(unittest.TestCase):
    def test_selection_requires_one_card_and_actionable_off_state(self):
        for card in ('№193 · North193\nSNI · front193.invalid', 'North193\nSNI · front19.invalid'):
            with self.subTest(card=card):
                nodes = home(193)
                nodes[4] = node(card)
                nodes.append(node('SNI · front193.invalid'))
                with patch.dict(probe['SUB'], app_screens=lambda: [nodes]):
                    with self.assertRaises(Failure):
                        home_screen(193)
        disabled = home(193)
        disabled[3]['enabled'] = 'false'
        ready = home(193)
        with patch.dict(probe['SUB'], app_screens=lambda: [disabled, ready]):
            self.assertIs(home_screen(193), ready)

    def test_scroll_waits_for_stable_bounds_and_rechecks_after_restart(self):
        initial = home(193) + [node('№7 · North007'), node('№9 · North009')]
        moving = node('№11 · North011', '[30,390][470,470]')
        settled = node('№11 · North011')
        snapshots = iter([initial, home(193) + [moving], home(193) + [settled],
                          home(193) + [settled], home(11), home(11)])
        shell, tap, restart = Mock(), Mock(), Mock()
        with patch.dict(probe['SUB'], app_screens=lambda: [next(snapshots)]), patch.dict(
                home_selection.__globals__, shell=shell, tap=tap, restart=restart):
            home_selection()
        shell.assert_called_once()
        self.assertTrue(shell.call_args.args[0].startswith('input swipe '))
        tap.assert_called_once_with(settled)
        restart.assert_called_once_with('North011')
        self.assertIsNone(next(snapshots, None))


if __name__ == '__main__':
    unittest.main()
