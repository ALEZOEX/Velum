#!/usr/bin/env python3
"""Check Android subscription comparison, cancellation and single-fetch approval.

Run python3 -IB scripts/test-android-subscription-review.py --disposable --apk lab.apk
in a fresh isolated VelumLab with the debug-only entry point described in
test-android-subscription-https.py. Discard the lab build and AVD afterwards.
"""
import argparse
from pathlib import Path
import runpy
import subprocess
import zipfile


HTTPS = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-https.py')))
X, LAB, UPGRADE = HTTPS['X'], HTTPS['LAB'], HTTPS['UPGRADE']
require, shell, tap, ui = HTTPS['require'], HTTPS['shell'], HTTPS['tap'], HTTPS['ui']
control, snapshot = X['control'], HTTPS['snapshot']
AGENT, COUNT = HTTPS['CUSTOM_AGENT'], HTTPS['COUNT']
SUMMARY = (
    'Ранее — 2 · Получено — 188',
    'К импорту — 188 · Дубликаты — 0',
    'С SNI — 188',
    'TCP — 94 · XHTTP — 94',
    'Формат — JSON Xray',
)


def consumed(server):
    require(not server.steps and not server.unexpected, 'Unexpected HTTPS request sequence')


def compare(server, full, before, *, save):
    control(HTTPS['TITLE'], 'Серверы · 2')
    tap(control('Проверить ответ подписки'))
    tap(control())
    require(control().get('focused') == 'true', 'Review User-Agent input has no focus')
    shell(f'input text {AGENT}')
    HTTPS['hide_keyboard']()
    check = control('Проверить')
    # Only arm one response per explicit check. Cancellation, approval and
    # restart must not consume a response intended for a later comparison.
    consumed(server)
    server.steps.append(full)
    tap(check)
    x, y = LAB['control_center'](control(*SUMMARY))
    shell(f'input swipe {x} {y} {x} {y // 3} 400')
    control('Новый User-Agent сохранится для следующих обновлений.')
    action = control('Сохранить' if save else 'Отмена')
    consumed(server)
    require(snapshot(1, 2) == before, 'Preview modified saved subscription')
    tap(action)
    control(HTTPS['TITLE'], f'Серверы · {COUNT if save else 2}')
    consumed(server)


def exercise(server, full):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    HTTPS['import_url']()
    snapshot(0, 2)
    X['select_by_sni'](HTTPS['FIRST'], 2)
    before = snapshot(1, 2)
    consumed(server)
    server.agent = AGENT
    tap(ui('Подписки', HTTPS['SECOND'], 'Подключить VPN', unique=True))
    compare(server, full, before, save=False)
    require(snapshot(1, 2) == before, 'Cancellation modified saved subscription')
    print('PASS preview and cancellation retained two profiles, selection and default User-Agent',
          flush=True)

    compare(server, full, before, save=True)
    HTTPS['home'](HTTPS['SECOND'])
    saved = snapshot(1, COUNT, agent=AGENT)
    rows, provider = saved
    require(rows[:2] == before[0] and provider['id'] == before[1]['id']
            and provider['lastUpdated'] != before[1]['lastUpdated'],
            'Approval changed identities or retained stale metadata')
    X['select_by_sni'](HTTPS['SECOND'], COUNT)
    require(snapshot(COUNT - 1, COUNT, agent=AGENT) == saved, 'Selection changed subscription')
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](HTTPS['LAST'])
    require(snapshot(COUNT - 1, COUNT, agent=AGENT) == saved, 'Restart changed subscription')
    UPGRADE['guard'](installed=True)
    consumed(server)


def run(args):
    HTTPS['install_lab'](args)
    first, full, _ = HTTPS['responses']()
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[first]) as server:
        exercise(server, full)
    print('PASS approval without refetch, restart retained 188 profiles, SNI selection and User-Agent',
          flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
