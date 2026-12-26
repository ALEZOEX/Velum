#!/usr/bin/env python3
"""Check an interrupted gzip subscription refresh in a disposable VelumLab.

Run python3 -IB scripts/test-android-subscription-truncated.py --disposable --apk lab.apk
in the fresh isolated AVD with the debug-only entry point described in
test-android-subscription-https.py. Discard the lab build and AVD afterwards.
"""
import argparse
from pathlib import Path
import runpy
import subprocess
import zipfile
import zlib


MANUAL = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-manual.py')))
HTTPS, LAB, UPGRADE, X = (MANUAL[key] for key in ('HTTPS', 'LAB', 'UPGRADE', 'X'))
require, shell, tap, ui = (HTTPS[key] for key in ('require', 'shell', 'tap', 'ui'))
COUNT, FIRST, LAST = HTTPS['COUNT'], HTTPS['FIRST'], HTTPS['LAST']
ERROR = 'Сервер вернул неполный ответ подписки.'


def responses():
    rows = []
    for i in range(1, COUNT + 1):
        name, options = (('North', 'type=tcp&security=reality') if i % 2
                         else ('South', 'type=xhttp&security=tls'))
        rows.append(('vless://00000000-0000-4000-8000-000000000001@192.0.2.1:443?'
                     f'{options}&sni=front{i}.invalid#{name}{i:03}\n').encode())
    # Both replies have accurate HTTP lengths. The shorter one ends on a
    # complete URI boundary inside the same unfinished gzip member.
    encoder = zlib.compressobj(wbits=16 + zlib.MAX_WBITS)
    prefix = encoder.compress(b''.join(rows[:2])) + encoder.flush(zlib.Z_SYNC_FLUSH)
    full = prefix + encoder.compress(b''.join(rows[2:])) + encoder.flush()
    return (200, full, 'gzip'), (200, prefix, 'gzip')


def snapshot(selected, error=''):
    state = X['check_store'](selected, COUNT)
    sub, = state['subscriptions']
    rows = state['profiles']
    require(sub['url'] == HTTPS['URL'] and sub['title'] == HTTPS['TITLE'] and sub['id']
            and all(row['subscriptionId'] == sub['id'] for row in rows)
            and sub['userAgent'] == HTTPS['DEFAULT_AGENT'] and sub['autoUpdate'] is False
            and sub['lastUpdated'] and sub['importFormat'] == 'links'
            and sub['importSummary'] == f'Импортировано {COUNT} из {COUNT}. Пропущено дублей 0.'
            and sub['error'] == error, 'Unexpected subscription status or import summary')
    return rows, sub


def refresh(server, step):
    tap(ui('Подписки', LAST, 'Подключить VPN', unique=True))
    HTTPS['wait_subscription'](COUNT)
    MANUAL['fetch'](server, step, MANUAL['control']('Обновить'))


def wait_recovered():
    # A full uiautomator dump can take longer than the success SnackBar.
    # The card must switch from a stale import with an error to a fresh one.
    expected = {HTTPS['TITLE'], f'Серверы · {COUNT}', 'Обновить', 'Формат ответа · Ссылки',
                f'Распознано записей в ответе провайдера · {COUNT}',
                f'Импортировано {COUNT}. Пропущено дублей 0.'}
    for nodes in X['app_screens'](timeout=60):
        labels = [line for node in nodes for line in X['label_lines'](node)]
        if (expected.issubset(labels) and any(line.startswith('Обновлено ') for line in labels)
                and 'Последний успешный импорт' not in labels
                and not any(ERROR in line for line in labels)):
            return
    raise LAB['Failure']('Card did not confirm a complete refresh after the error')


def exercise(server, full, truncated):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    HTTPS['import_url']()
    rows, sub = snapshot(0)
    X['select_by_sni'](FIRST, COUNT)
    require(snapshot(COUNT - 1) == (rows, sub), 'Selection modified subscription')

    refresh(server, truncated)
    HTTPS['wait_subscription'](COUNT, notice=ERROR + ' Прежний список сохранён.')
    MANUAL['consumed'](server)
    expected = rows, dict(sub, error=ERROR)
    require(snapshot(COUNT - 1, ERROR) == expected, 'Truncated refresh changed saved data')
    HTTPS['home'](LAST)
    MANUAL['SCHEDULE']['stop']()
    UPGRADE['launch'](LAST)
    require(snapshot(COUNT - 1, ERROR) == expected, 'Restart modified subscription')
    print('PASS incomplete gzip rejected, restart retained 188 profiles and selection', flush=True)

    refresh(server, full)
    wait_recovered()
    HTTPS['wait_subscription'](COUNT)
    HTTPS['home'](LAST)
    saved, updated = snapshot(COUNT - 1)
    require(saved == rows and updated['lastUpdated'] != sub['lastUpdated']
            and updated == dict(sub, lastUpdated=updated['lastUpdated']),
            'Recovery modified profiles or failed to record a new success')
    MANUAL['SCHEDULE']['stop']()
    MANUAL['consumed'](server)


def run(args):
    HTTPS['install_lab'](args)
    full, truncated = responses()
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[full]) as server:
        exercise(server, full, truncated)
    print('PASS complete gzip refresh cleared the error and retained all profiles', flush=True)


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
