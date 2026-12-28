#!/usr/bin/env python3
"""Manage a synthetic HTTPS source in the disposable Android subscription lab.

Run python3 -IB scripts/test-android-provider-management.py --disposable --apk lab.apk
with the isolated AOSP emulator and lab_subscription debug build described in
test-android-subscription-https.py. On hosts where the emulator GPU crashes on
Back, add --software-rendering to exercise the same UI with the debug software
renderer. Discard both afterwards. No VPN or clipboard.
"""
import argparse
import json
from pathlib import Path
import re
import runpy
import subprocess
import time
import zipfile


FULL = runpy.run_path(str(Path(__file__).with_name('test-android-full-xray.py')))
HTTPS, X, LAB, UPGRADE = (FULL[key] for key in ('HTTPS', 'X', 'LAB', 'UPGRADE'))
require, shell, tap, ui = (FULL[key] for key in ('require', 'shell', 'tap', 'ui'))
control, consumed = FULL['control'], FULL['consumed']
TITLE, URL = HTTPS['TITLE'], HTTPS['URL']
NEXT_URL = URL + '2'
RESTORE = 'Вернуть все при следующем обновлении'
HIDDEN = 'Скрыто серверов · 1'
REFRESH_NOTICE = 'Подписка обновлена. JSON Xray'
RESTORE_NOTICE = 'При следующем обновлении вернутся все серверы, которые ещё есть у провайдера.'
SUMMARY = 'Импортировано 4 из 4. Пропущено дублей 0.'
FILTERED = 'Импортировано 3 из 4. Пропущено дублей 0. Скрыто 1.'


def server_menu(nodes, row):
    # Some Android versions omit Flutter's tooltip in UIAutomator. After
    # filtering to one result, accept only its unique trailing button.
    menu = [node for node in nodes if 'Действия с сервером' in X['label_lines'](node)]
    if not menu:
        bounds = re.fullmatch(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]', row.get('bounds', ''))
        require(bounds, 'Missing filtered row bounds')
        left, top, right, bottom = map(int, bounds.groups())
        for node in nodes:
            if (node is row or node.get('class') != 'android.widget.Button'
                    or node.get('clickable') != 'true' or node.get('enabled') != 'true'
                    or X['label_lines'](node)):
                continue
            x, y = LAB['control_center'](node)
            if top < y < bottom and x > (left + right) // 2:
                menu.append(node)
    require(len(menu) == 1, 'Expected one server menu')
    return menu[0]


def screen(*labels, absent=(), menu=False, scroll=False):
    """Require one unambiguous target and its context in the same app window."""
    swipes = 0
    observed = set()
    for nodes in X['app_screens']():
        lines = [line for node in nodes for line in X['label_lines'](node)]
        # A text or hint can leak a link even when content-desc says it is hidden.
        require(not any(URL in value for node in nodes for value in node.attrib.values()),
                'Subscription URL exposed in accessibility tree')
        if not set(labels).issubset(lines) or any(label in lines for label in absent):
            # Keep each frame separate. Do not retain accessible text or URLs.
            observed.add(''.join('1' if key in lines else '0' for key in (*labels, *absent)))
            if scroll and swipes < 4:
                regions = [list(map(int, re.findall(r'\d+', node.get('bounds', ''))))
                           for node in nodes if node.get('scrollable') == 'true']
                for left, top, right, bottom in regions:
                    if bottom - top < 300:
                        continue
                    x = (left + right) // 2
                    pad = (bottom - top) // 5
                    shell(f'input swipe {x} {bottom - pad} {x} {top + pad} 500')
                    swipes += 1
                    break
            continue
        matches = [node for node in nodes if labels[0] in X['label_lines'](node)]
        require(len(matches) == 1, 'Ambiguous management control')
        return server_menu(nodes, matches[0]) if menu else matches[0]
    raise LAB['Failure']('Missing management control or context (required, then excluded): '
                         + (','.join(sorted(observed)) or 'no frames'))


def saved(count, *, hidden=False, summary=SUMMARY):
    state = X['check_store'](0, count)
    rows, sources = state['profiles'], state['subscriptions']
    require(len(sources) == 1, 'Expected one source')
    sub = sources[0]
    require(sub['url'] == NEXT_URL and sub['title'] == TITLE and sub['id']
            and all(row['subscriptionId'] == sub['id'] for row in rows)
            and sub['importFormat'] == 'xray' and sub['userAgent'] == HTTPS['DEFAULT_AGENT']
            and not sub['error'] and sub['lastUpdated'] and sub['importSummary'] == summary,
            'Unexpected replacement source or import status')
    hashes = sub.get('hiddenServers', [])
    require(isinstance(hashes, list) and len(hashes) == int(hidden)
            and all(isinstance(item, str) and item for item in hashes),
            'Unexpected hidden server list')
    return rows, sub


def replace(server, response):
    original = FULL['snapshot'](0, 2)
    tap(ui('Подписки', HTTPS['FIRST'], 'Подключить VPN', unique=True))
    tap(screen('Изменить', TITLE, 'Серверы · 2', 'Название и интервал обновления'))
    screen('Настройки подписки', 'Интервал действует при включённом автообновлении в приложении.')
    shell('input keyevent BACK')
    tap(screen('Ссылка подписки', TITLE, 'Серверы · 2'))
    tap(screen('Изменить ссылку', 'Ссылка скрыта', 'Показать', 'Копировать ссылку'))
    control('Проверьте адрес перед отправкой запроса.')
    tap(control())
    require(control().get('focused') == 'true', 'Replacement field has no focus')
    shell(f'input text {NEXT_URL}')
    HTTPS['hide_keyboard']()
    check = screen('Проверить', 'Новый адрес — 10.0.2.2:19443')
    consumed(server)
    server.expected_path = '/velum2'
    server.steps.append(response)
    tap(check)
    approve = screen('Заменить', 'Серверов сейчас — 2, после замены — 4.')
    consumed(server)
    require(FULL['snapshot'](0, 2) == original, 'Preview modified the original subscription')
    tap(approve)
    HTTPS['wait_subscription'](4)
    consumed(server)
    rows, sub = saved(4)
    require(sub['id'] != original[1]['id'], 'Replacement retained the old source ID')
    return rows, sub


def hide(server, rows, sub):
    tap(screen('Серверы · 4', TITLE))
    control('Профилей 4 из 4  ·  TCP-адресов 1')
    tap(control())
    require(control().get('focused') == 'true', 'Server search has no focus')
    shell('input text front4.invalid && input keyevent ENTER')
    tap(screen('South004', 'SNI · front4.invalid',
               'Профилей 1 из 4  ·  TCP-адресов 1', 'Все серверы этой подписки', menu=True))
    tap(screen('Удалить', 'Параметры сервера'))
    tap(screen('Скрыть при обновлениях', 'Удалить сервер «South004»?', 'Удалить один раз'))
    control('Ничего не найдено')
    shell('input keyevent BACK')
    screen('Обновить', TITLE, 'Серверы · 3', HIDDEN, RESTORE)
    remaining, hidden = saved(3, hidden=True)
    require(remaining == rows[:3] and hidden == dict(sub, hiddenServers=hidden['hiddenServers']),
            'Hiding changed unrelated data')
    consumed(server)
    return hidden


def refresh(server, response, rows, before, *, hidden):
    count = 3 if hidden else 4
    expected = (HIDDEN, RESTORE) if hidden else ()
    absent = () if hidden else (HIDDEN, RESTORE, RESTORE_NOTICE)
    button = screen('Обновить', TITLE, 'Серверы · 3', *expected, absent=absent)
    consumed(server)
    server.steps.append(response)
    tap(button)
    # The count stays at three for the first refresh. Wait for a committed
    # timestamp as well as an idle card before accepting the unchanged list.
    for nodes in X['app_screens'](timeout=60):
        labels = {line for node in nodes for line in X['label_lines'](node)}
        if not {TITLE, 'Обновить', f'Серверы · {count}', *expected} <= labels:
            continue
        if not server.steps and not labels.intersection(absent):
            state = X['check_store'](0, count)
            if state['subscriptions'][0]['lastUpdated'] != before['lastUpdated']:
                break
    else:
        raise LAB['Failure']('No committed provider refresh')
    consumed(server)
    summary = FILTERED if hidden else SUMMARY
    current, sub = saved(count, hidden=hidden, summary=summary)
    require(current == rows[:count] and sub == dict(
        before, lastUpdated=sub['lastUpdated'], importSummary=summary),
        'Refresh changed the source, selection or expected servers')
    # _refresh shows an eight-second multiline SnackBar above the lower
    # controls. UIAutomator can omit it while still reporting buttons behind
    # it. Allow for both animations, then locate the next target afresh.
    time.sleep(9)
    return sub


def remove(server, rows, sub):
    question = f'Удалить подписку «{TITLE}» и все её серверы?'
    screen(TITLE, 'Серверы · 4', absent=(REFRESH_NOTICE,))
    for action in ('Отмена', 'Удалить'):
        tap(screen('Удалить подписку', 'Скопировать сводку без личных данных', scroll=True))
        button = screen(action, 'Подтвердите удаление', question)
        require(saved(4) == (rows, sub), 'Subscription changed before confirmation')
        tap(button)
    screen('Нет подписок', 'Добавить', 'Вставить ссылку', 'Сканировать QR-код', absent=(TITLE,))
    state = json.loads(shell('run-as app.velum cat no_backup/profiles.json'))
    require(state['subscriptions'] == [] and state['profiles'] == [],
            'Removal left a source or server behind')
    consumed(server)


def run(args):
    HTTPS['install_lab'](args)
    response = FULL['responses']()[0]
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[HTTPS['responses']()[0]]) as server:
        server.expected_path = '/velum'
        server.RequestHandlerClass = FULL['Provider']
        launch = 'am start -W -n app.velum/.MainActivity'
        if args.software_rendering:
            launch += ' --ez enable-software-rendering true --ez enable-impeller false'
        shell(launch, timeout=45)
        HTTPS['import_url']()
        consumed(server)
        rows, sub = replace(server, response)
        print('PASS masked source replaced after review', flush=True)
        hidden = hide(server, rows, sub)
        filtered = refresh(server, response, rows, hidden, hidden=True)
        print('PASS single hidden server survived refresh', flush=True)
        tap(screen(RESTORE, TITLE, HIDDEN, 'Серверы · 3', absent=(REFRESH_NOTICE,)))
        screen('Обновить', TITLE, 'Серверы · 3', absent=(HIDDEN, RESTORE))
        remaining, reset = saved(3, summary=FILTERED)
        require(remaining == rows[:3] and dict(reset, hiddenServers=filtered['hiddenServers']) == filtered,
                'Restore changed servers before refresh')
        # _restore uses the shorter default SnackBar before the next tap.
        time.sleep(5)
        restored = refresh(server, response, rows, reset, hidden=False)
        print('PASS restored server after explicit reset and refresh', flush=True)
        remove(server, rows, restored)
        UPGRADE['guard'](installed=True)
    print('PASS masked link, approved replacement, hide, refresh, restore and confirmed removal',
          flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--software-rendering', action='store_true',
                        help='Use software rendering in the disposable Flutter debug lab only')
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, IndexError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
