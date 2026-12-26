#!/usr/bin/env python3
"""Exercise HTTPS subscription import and refresh in a disposable VelumLab.

Run python3 -IB scripts/test-android-subscription-https.py --disposable --apk lab.apk
in the isolated AOSP 34 lab described in test-android-preserve.py. The lab-only
debug APK must already trust the private HTTPS fixture on 10.0.2.2:19443.
Serve the first two rows of fixture(), then all 188, both with profile-title
VelumLab, then HTTP 503. Discard the AVD and lab build after the run. No VPN,
clipboard, trust changes, store writes via adb or external provider is needed.
"""
import argparse
from pathlib import Path
import runpy
import subprocess
import zipfile


X = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-ui.py')))
LAB, UPGRADE = X['LAB'], X['UPGRADE']
require, shell, ui, tap = X['require'], X['shell'], X['ui'], X['tap']
COUNT, FIRST, LAST = X['COUNT'], X['FIRST'], X['LAST']
SECOND = 'South002'
URL = 'https://10.0.2.2:19443/velum'
TITLE = 'VelumLab'
ERROR = 'Подписка вернула HTTP 503.'


def import_url():
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    ui('Вставить', 'Файл')
    tap(X['control']())
    shell(f'input text {URL}')
    # BACK dismisses the dialog itself on an AVD with a hardware keyboard.
    if b'mInputShown=true' in shell('dumpsys input_method | grep mInputShown || true'):
        shell('input keyevent BACK')
    ui('HTTPS-подписка')
    x, y = LAB['control_center'](ui('Файл', unique=True))
    shell(f'input swipe {x} {y} {x} {y // 3} 400')
    tap(ui('Добавить провайдера', unique=True))
    ui(FIRST, 'Подключить VPN', unique=True, timeout=60)


def snapshot(selected, count, error=''):
    state = X['check_store'](selected, count)
    sub, = state['subscriptions']
    rows = state['profiles']
    require(sub['url'] == URL and sub['title'] == TITLE and sub['id']
            and all(row['subscriptionId'] == sub['id'] for row in rows),
            'Unexpected provider or subscription membership')
    require(sub['error'] == error and sub['lastUpdated'] and sub['importFormat'] == 'xray'
            and sub['importSummary'] == f'Импортировано {count} из {count}. Пропущено дублей 0.',
            'Unexpected subscription status or import summary')
    return rows, sub


def refresh(current, count):
    tap(ui('Подписки', current, 'Подключить VPN', unique=True))
    ui(TITLE, f'Серверы · {count}')
    tap(ui('Обновить', TITLE, unique=True))


def home(current):
    # A refresh SnackBar can temporarily cover the bottom navigation.
    shell('input keyevent BACK')
    ui(current, 'Подключить VPN', unique=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    LAB['isolation']()
    apk = args.apk.resolve(strict=True)
    UPGRADE['install'](apk, UPGRADE['version'](apk), replace=False)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    import_url()
    snapshot(0, 2)
    X['select_by_sni'](FIRST, 2)
    initial, provider = snapshot(1, 2)
    print('PASS HTTPS import of two profiles and selection of server 2', flush=True)

    refresh(SECOND, 2)
    ui(f'Серверы · {COUNT}', TITLE, timeout=60)
    home(SECOND)
    rows, updated = snapshot(1, COUNT)
    require(rows[:2] == initial and provider['id'] == updated['id']
            and provider['lastUpdated'] != updated['lastUpdated'],
            'Refresh lost original profiles or did not update the provider')
    X['select_by_sni'](SECOND, COUNT)
    require(snapshot(COUNT - 1, COUNT) == (rows, updated), 'Selection changed subscription data')
    print('PASS HTTPS refresh to 188 retained server 2, then SNI selected server 188', flush=True)

    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](LAST)
    require(snapshot(COUNT - 1, COUNT) == (rows, updated), 'Stored subscription changed on restart')
    refresh(LAST, COUNT)
    ui('Обновление не удалось. Сервер вернул HTTP 503. Прежний список сохранён.', timeout=60)
    ui(f'Серверы · {COUNT}', TITLE)
    home(LAST)
    require(snapshot(COUNT - 1, COUNT, ERROR) == (rows, dict(updated, error=ERROR)),
            'Failed refresh modified the last successful snapshot')
    UPGRADE['guard'](installed=True)
    print('PASS restart and HTTP 503 retained 188 profiles, selection and last success', flush=True)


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
