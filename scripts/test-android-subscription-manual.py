#!/usr/bin/env python3
"""Check manual HTTPS shrink protection and explicit review on Android.

Run python3 -IB scripts/test-android-subscription-manual.py --disposable --apk lab.apk
in the fresh isolated VelumLab described in test-android-subscription-https.py.
Use its separate debug APK and temporary loopback peer. Discard both the AVD
and APK afterwards. No timer changes, store writes by the harness or VPN.
"""
import argparse
from pathlib import Path
import runpy
import subprocess
import zipfile


SCHEDULE = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-schedule.py')))
HTTPS, LAB, UPGRADE, X = (SCHEDULE[key] for key in ('HTTPS', 'LAB', 'UPGRADE', 'X'))
require, shell, tap, ui = (HTTPS[key] for key in ('require', 'shell', 'tap', 'ui'))
control, snapshot, consumed = (SCHEDULE[key] for key in ('control', 'snapshot', 'consumed'))
COUNT, FIRST, LAST = HTTPS['COUNT'], HTTPS['FIRST'], HTTPS['LAST']
ERROR = 'Обновление получило меньше серверов (2 вместо 188). Проверьте ответ подписки.'


def fetch(server, small, button):
    # Arm one response only after locating the explicit action. Neither
    # restarting nor applying a preview may trigger another request.
    consumed(server)
    server.steps.append(small)
    tap(button)


def confirmation(server, expected):
    tap(control('Сохранить'))
    control('Заменить список серверов?')
    control(f'Было {COUNT}, останется 2.')
    consumed(server)
    require(snapshot(COUNT - 1, COUNT, ERROR) == expected, 'Confirmation modified subscription')


def review(server, small, expected, *, save):
    HTTPS['wait_subscription'](COUNT)
    control(SCHEDULE['NOTICE'])
    control(*SCHEDULE['DETAILS'])
    tap(control('Проверить ответ подписки'))
    fetch(server, small, control('Проверить'))
    x, y = LAB['control_center'](control(*SCHEDULE['SUMMARY']))
    shell(f'input swipe {x} {y} {x} {y // 3} 400')
    control('После сохранения серверов станет меньше — 2 вместо 188.')
    consumed(server)
    require(snapshot(COUNT - 1, COUNT, ERROR) == expected, 'Preview modified subscription')
    if save:
        confirmation(server, expected)
        tap(control('Вернуться'))
        control('После сохранения серверов станет меньше — 2 вместо 188.')
        consumed(server)
        require(snapshot(COUNT - 1, COUNT, ERROR) == expected, 'Return modified subscription')
        confirmation(server, expected)
        tap(control('Заменить список'))
    else:
        tap(control('Отмена'))
    HTTPS['wait_subscription'](2 if save else COUNT)
    if not save:
        control(SCHEDULE['NOTICE'])
        control(*SCHEDULE['DETAILS'])
    HTTPS['home'](FIRST if save else LAST)
    consumed(server)


def exercise(server, small):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    HTTPS['import_url']()
    rows, sub = snapshot(0, COUNT)
    require(sub['autoUpdate'] is False, 'Unexpected automatic refresh')
    X['select_by_sni'](FIRST, COUNT)
    require(snapshot(COUNT - 1, COUNT) == (rows, sub), 'Selection modified subscription')
    expected = rows, dict(sub, error=ERROR, declinedReply=SCHEDULE['DECLINED'])

    tap(ui('Подписки', LAST, 'Подключить VPN', unique=True))
    HTTPS['wait_subscription'](COUNT)
    fetch(server, small, control('Обновить'))
    # The card's warning can share a multiline accessibility node with
    # its title. Require the exact full line and the retained server count.
    HTTPS['wait_subscription'](COUNT, notice=SCHEDULE['NOTICE'])
    control(*SCHEDULE['DETAILS'])
    consumed(server)
    require(snapshot(COUNT - 1, COUNT, ERROR) == expected, 'Manual refresh changed saved data')
    HTTPS['home'](LAST)
    tap(ui('Подписки', LAST, 'Подключить VPN', unique=True))
    review(server, small, expected, save=False)
    require(snapshot(COUNT - 1, COUNT, ERROR) == expected, 'Cancellation modified subscription')
    SCHEDULE['stop']()
    UPGRADE['launch'](LAST)
    require(snapshot(COUNT - 1, COUNT, ERROR) == expected, 'Restart modified subscription')
    consumed(server)
    print('PASS manual shrink warning, cancellation and restart retained 188 and last success',
          flush=True)

    tap(ui('Подписки', LAST, 'Подключить VPN', unique=True))
    review(server, small, expected, save=True)
    saved = snapshot(0, 2)
    remaining, updated = saved
    require(remaining == rows[:2] and updated['id'] == sub['id']
            and updated['autoUpdate'] is False and updated['lastUpdated'] != sub['lastUpdated'],
            'Approval changed identities, schedule or retained stale metadata')
    SCHEDULE['stop']()
    UPGRADE['launch'](FIRST)
    require(snapshot(0, 2) == saved, 'Restart changed approved subscription')
    SCHEDULE['stop']()
    consumed(server)


def run(args):
    HTTPS['install_lab'](args)
    small, full, _ = HTTPS['responses']()
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[full]) as server:
        exercise(server, small)
    print('PASS four HTTPS requests (188, 2, 2, 2), explicit approval persisted two profiles',
          flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, IndexError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
