#!/usr/bin/env python3
"""Check a shrinking automatic HTTPS refresh and a cancelled Android review.

Run python3 -IB scripts/test-android-subscription-schedule.py --disposable --apk lab.apk
in the fresh isolated VelumLab described in test-android-subscription-https.py.
Use its separate lab debug build. Allow at least one real minute for the timer.
Discard the AVD and APK afterwards.
"""
import argparse
import json
from pathlib import Path
import runpy
import subprocess
import time
import zipfile


REVIEW = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-review.py')))
HTTPS, LAB, UPGRADE, X = (REVIEW[key] for key in ('HTTPS', 'LAB', 'UPGRADE', 'X'))
require, shell, tap, ui = (HTTPS[key] for key in ('require', 'shell', 'tap', 'ui'))
control, consumed = REVIEW['control'], REVIEW['consumed']
COUNT, LAST = HTTPS['COUNT'], HTTPS['LAST']
ERROR = 'Автообновление получило меньше серверов (2 вместо 188). Проверьте ответ подписки.'
NOTICE = ('Серверов в новом ответе меньше (2 вместо 188). Проверьте ответ подписки. '
          'Прежний список сохранён.')
DECLINED = {'received': 2, 'imported': 2, 'format': 'xray'}
DETAILS = ('Отклонённый ответ · JSON Xray', 'Распознано 2 · Дубликаты 0 · К импорту 2')
SUMMARY = (
    'Ранее — 188 · Получено — 2',
    'К импорту — 2 · Дубликаты — 0',
    'С SNI — 2',
    'TCP — 1 · XHTTP — 1',
    'Формат — JSON Xray',
)


def snapshot(selected, count, error=''):
    rows, sub = REVIEW['snapshot'](selected, count, error)
    if error:
        reply = sub.get('declinedReply')
        # Python considers 2.0 equal to 2, but the store requires JSON integers.
        require(reply == DECLINED and type(reply['received']) is int
                and type(reply['imported']) is int, 'Unexpected declined reply')
    else:
        require('declinedReply' not in sub, 'Successful import retained declined reply')
    return rows, sub


def stop():
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || test $? -eq 1').strip(), 'App still running')


def schedule(imported):
    stop()
    state = X['check_store'](COUNT - 1, COUNT)
    rows, sub = imported
    require(state['profiles'] == rows and state['subscriptions'] == [sub]
            and sub['url'] == HTTPS['URL'] and sub['title'] == HTTPS['TITLE']
            and sub['autoUpdate'] is False, 'Refusing to edit unexpected fixture')
    # Dart serializes UTC timestamps with at least millisecond precision.
    due = dict(sub, autoUpdate=True, intervalMinutes=15, lastUpdated='2020-01-01T00:00:00.000Z')
    state['subscriptions'] = [due]
    shell("run-as app.velum sh -c 'umask 077; cd no_backup && set -C && "
          "cat >profiles.schedule && mv profiles.schedule profiles.json'",
          data=json.dumps(state, ensure_ascii=False, separators=(',', ':')).encode())
    require(X['check_store'](COUNT - 1, COUNT) == state, 'Schedule write did not round-trip')
    return rows, dict(due, error=ERROR, declinedReply=DECLINED)


def wait_for_refresh(server, expected):
    # The peer pops a step before sending the body. Wait for the app's
    # asynchronous store commit too, without tapping any refresh button.
    deadline = time.monotonic() + 100
    while time.monotonic() < deadline:
        require(not server.unexpected, 'Unexpected automatic request')
        if not server.steps:
            state = X['check_store'](COUNT - 1, COUNT)
            if state['subscriptions'][0]['error']:
                require(snapshot(COUNT - 1, COUNT, ERROR) == expected,
                        'Automatic refresh changed saved data')
                consumed(server)
                return
        time.sleep(1)
    raise LAB['Failure']('No persisted automatic refresh error before timeout')


def compare(server, small, expected):
    tap(ui('Подписки', LAST, 'Подключить VPN', unique=True))
    HTTPS['wait_subscription'](COUNT)
    control(NOTICE)
    control(*DETAILS)
    tap(control('Проверить ответ подписки'))
    tap(control())
    require(control().get('focused') == 'true', 'Review User-Agent input has no focus')
    # A timer retry with the saved default agent cannot satisfy this check.
    shell(f"input text {HTTPS['CUSTOM_AGENT']}")
    HTTPS['hide_keyboard']()
    check = control('Проверить')
    consumed(server)
    server.agent = HTTPS['CUSTOM_AGENT']
    server.steps.append(small)
    tap(check)
    x, y = LAB['control_center'](control(*SUMMARY))
    shell(f'input swipe {x} {y} {x} {y // 3} 400')
    control('После сохранения серверов станет меньше — 2 вместо 188.')
    consumed(server)
    require(snapshot(COUNT - 1, COUNT, ERROR) == expected, 'Preview modified subscription')
    tap(control('Отмена'))
    control(NOTICE)
    control(*DETAILS)
    HTTPS['home'](LAST)
    require(snapshot(COUNT - 1, COUNT, ERROR) == expected, 'Cancellation modified subscription')
    consumed(server)


def exercise(server, small):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    HTTPS['import_url']()
    imported = snapshot(0, COUNT)
    X['select_by_sni'](HTTPS['FIRST'], COUNT)
    expected = schedule(imported)
    consumed(server)
    server.steps.append(small)
    UPGRADE['launch'](LAST)
    wait_for_refresh(server, expected)
    print('PASS automatic 2/188 response preserved selection, SNI and last success', flush=True)
    stop()
    UPGRADE['launch'](LAST)
    require(snapshot(COUNT - 1, COUNT, ERROR) == expected, 'Restart modified subscription')
    compare(server, small, expected)
    stop()
    consumed(server)


def run(args):
    HTTPS['install_lab'](args)
    small, full, _ = HTTPS['responses']()
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[full]) as server:
        exercise(server, small)
    print('PASS three HTTPS requests (188, 2, 2), restart and cancellation retained 188', flush=True)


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
