"""Exercise batch refresh and retry in a fresh disposable AOSP 34 lab.

Use the isolated lab_subscription debug build from test-android-subscription-https.py.
Discard the AVD afterwards. No VPN or clipboard.
"""
import argparse
import json
import re
import runpy
import subprocess
import time
import zipfile
from pathlib import Path

MANAGEMENT = runpy.run_path(str(Path(__file__).with_name('test-android-provider-management.py')))
HTTPS, X, LAB, UPGRADE = (MANAGEMENT[key] for key in ('HTTPS', 'X', 'LAB', 'UPGRADE'))
require, shell, tap, ui = (HTTPS[key] for key in ('require', 'shell', 'tap', 'ui'))
screen, consumed = MANAGEMENT['screen'], MANAGEMENT['consumed']
PATHS = ('/velum', '/velum2')
URLS = (HTTPS['URL'], MANAGEMENT['NEXT_URL'])
COUNT = HTTPS['COUNT']
ALL = 'Обновить все (2)'
RETRY = 'Повторить обновление (1)'


class BatchProvider(HTTPS['Fixture']):
    def do_GET(self):
        # The lab HTTPServer handles one request at a time. Match by path
        # independently of the order in which the UI presents the sources.
        steps = self.server.steps
        if self.path not in steps:
            self.server.unexpected = True
            self.send_error(400)
            return
        self.server.steps = [steps.pop(self.path)]
        self.path = '/velum'
        try:
            super().do_GET()
        finally:
            self.server.unexpected |= bool(self.server.steps)
            self.server.steps = steps


def response(*indices):
    rows = json.loads(X['fixture'](max(indices)))
    return 200, json.dumps([rows[i - 1] for i in indices]).encode(), None


def saved(left, right, *, failed=False, selected=0):
    state = X['check_store'](selected, left + right)
    sources = state['subscriptions']
    by_url = {sub['url']: sub for sub in sources}
    require(len(sources) == 2 and set(by_url) == set(URLS)
            and len({sub['id'] for sub in sources if sub['id']}) == 2,
            'Expected two distinct sources')
    result = []
    offset = 0
    for url, count in zip(URLS, (left, right), strict=True):
        sub = by_url[url]
        rows = state['profiles'][offset:offset + count]
        offset += count
        error = HTTPS['ERROR'] if failed and url == URLS[0] else ''
        require(len(rows) == count and all(row['subscriptionId'] == sub['id'] for row in rows)
                and sub['error'] == error and sub['lastUpdated']
                and sub['title'] == HTTPS['TITLE'] and sub['importFormat'] == 'xray'
                and sub['userAgent'] == HTTPS['DEFAULT_AGENT']
                and sub['importSummary'] == f'Импортировано {count} из {count}. Пропущено дублей 0.',
                'Unexpected batch source state')
        result.append((rows, sub))
    return result


def updated(before, after):
    rows, sub = before
    current, source = after
    require(current[:len(rows)] == rows and source['id'] == sub['id']
            and source['lastUpdated'] != sub['lastUpdated'], 'Missing committed refresh')


def second_source_tab(label):
    # The filtered Servers tab has a pinned search field. On short screens
    # the count can be visible before the first profile enters the viewport.
    observed = set()
    scrolled = False
    for nodes in X['app_screens']():
        require(not any(URLS[0] in value for node in nodes for value in node.attrib.values()),
                'Subscription URL exposed in accessibility tree')
        lines = [line for node in nodes for line in X['label_lines'](node)]
        tabs = [node for node in nodes if 'Подписки' in X['label_lines'](node)]
        count = any(' '.join(line.split()) == 'Профилей 2 из 4 · TCP-адресов 1' for line in lines)
        wrong = any(name in lines for name in (HTTPS['FIRST'], HTTPS['SECOND'], f'№1 {HTTPS["TITLE"]}'))
        on_home = 'Подключить VPN' in lines or 'Открыть серверы подписки' in lines
        flags = (on_home, bool(tabs), label in lines, count, 'North003' in lines, wrong)
        observed.add(''.join('1' if flag else '0' for flag in flags))
        if on_home or not tabs or not count:
            continue
        require(not wrong, 'First provider visible in the second source filter')
        require(len(tabs) == 1, 'Ambiguous Subscriptions tab')
        if 'North003' in lines:
            return tabs[0]
        if scrolled or label not in lines:
            continue
        views = [node for node in nodes if node.get('scrollable') == 'true'
                 and node.get('class') != 'android.widget.EditText']
        if len(views) != 1:
            continue
        bounds = re.fullmatch(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]', views[0].get('bounds', ''))
        require(bounds, 'Invalid Servers scroll area')
        left, top, right, bottom = map(int, bounds.groups())
        require(right > left and bottom - top >= 300, 'Empty or small Servers scroll area')
        # A short drag keeps the count and the first result in the same dump.
        x, pad = (left + right) // 2, (bottom - top) // 5
        shell(f'input swipe {x} {bottom - pad} {x} {bottom - 2 * pad} 600')
        scrolled = True
    raise LAB['Failure']('Missing second-source screen (home/tab/source/count/row/foreign): '
                         + (','.join(sorted(observed)) or 'no frames'))


def second_import_button(label):
    action = 'Открыть серверы подписки'
    expected = (action, label, HTTPS['FIRST'], 'Подключить VPN')
    probes = ('Скрыть результат импорта', action, '№2', HTTPS['TITLE'], 'Импортировано')
    observed = set()
    details = set()
    for nodes in X['app_screens']():
        require(not any(url in value for node in nodes for value in node.attrib.values()
                        for url in URLS), 'Subscription URL exposed in accessibility tree')
        lines = {line for node in nodes for line in X['label_lines'](node)}
        if set(expected) <= lines:
            matches = [node for node in nodes if action in X['label_lines'](node)]
            require(len(matches) == 1, 'Ambiguous management control')
            return matches[0]
        exact = ''.join('1' if key in lines else '0' for key in expected)
        observed.add(exact)
        partial = ''.join('1' if any(key in line for line in lines) else '0'
                          for key in probes)
        details.add(f'{exact}/{partial}')
    raise LAB['Failure']('Missing second import exact(open/title2/selected/power): '
                         + (','.join(sorted(observed)) or 'no frames')
                         + ' exact/contains(close/open/number2/title/imported): '
                         + (','.join(sorted(details)) or 'no frames'))


def open_second_source():
    # Both providers use the same display name. The result must refer to the
    # second source while North001 from the first stays selected on Home.
    label = f'№2 {HTTPS["TITLE"]}'
    button = second_import_button(label)
    require(button.get('clickable') == 'true', 'Import result action is not clickable')
    tap(button)
    tab = second_source_tab(label)
    initial = saved(2, 2)
    tap(tab)
    return initial


def home_button(label):
    # The current source comes first, even when it is №2. Keep the two
    # pinned Home controls in view and never guess a button by position.
    previous = None
    swipes = 0
    for nodes in X['app_screens']():
        labels = [LAB['label'](node) for node in nodes]
        require(all(labels.count(key) == 1 for key in ('VPN', f'Все серверы · {COUNT}'))
                and 'Отключить VPN' not in labels, 'Expected disconnected Velum Home')
        require(not any(URLS[0] in value for node in nodes for value in node.attrib.values()),
                'Subscription URL exposed on Home')
        views = [node for node in nodes if node.get('scrollable') == 'true']
        require(len(views) == 1, 'Expected one Home scroll area')
        bounds = re.fullmatch(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]', views[0].get('bounds', ''))
        require(bounds, 'Invalid Home scroll area')
        left, top, right, bottom = map(int, bounds.groups())
        require(right > left and bottom - top >= 300, 'Empty or small Home scroll area')
        require(labels.count(label) <= 1, 'Ambiguous Home action')
        if label in labels:
            button = nodes[labels.index(label)]
            require(button.get('clickable') == 'true', 'Home action is not clickable')
            x, y = LAB['control_center'](button)
            require(left < x < right and top < y < bottom, 'Home action outside feed')
            position = (views[0].get('bounds'), button.get('bounds'))
            if previous == position:
                return button
            previous = position
            continue
        previous = None
        require(swipes < 4, 'Home action did not scroll into view')
        x, pad = (left + right) // 2, (bottom - top) // 5
        shell(f'input swipe {x} {bottom - pad} {x} {top + 2 * pad} 700')
        swipes += 1
    raise LAB['Failure']('No stable Home action')


def refresh_from_home(server, original, selected):
    UPGRADE['guard'](installed=True)
    tap(home_button('Свернуть все'))
    ui('Развернуть все', 'VPN', f'Все серверы · {COUNT}', unique=True,
       absent=('Свернуть все', 'Отключить VPN'))
    require(saved(2, COUNT - 2, selected=COUNT - 1) == [original, selected],
            'Collapsing sources changed selection or subscriptions')
    button = home_button(f'Обновить подписку · №1 {HTTPS["TITLE"]}')
    consumed(server)
    server.steps[PATHS[0]] = response(1, 2)
    tap(button)
    # A consumed request precedes the asynchronous store commit. Poll only
    # the store, never repeat the action if the response or commit is slow.
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        require(not server.unexpected, 'Unexpected Home refresh request')
        if not server.steps:
            current, other = saved(2, COUNT - 2, selected=COUNT - 1)
            require(other == selected, 'Home refresh changed the selected source')
            if current != original:
                updated(original, current)
                consumed(server)
                return
        time.sleep(.5)
    raise LAB['Failure']('Missing committed Home refresh')


def exercise(server):
    first, second = PATHS
    server.RequestHandlerClass = BatchProvider
    server.steps[first] = response(1, 2)
    HTTPS['import_url']()
    consumed(server)
    server.steps[second] = response(3, 4)
    HTTPS['submit_url'](second_source=True)
    original, other = open_second_source()
    consumed(server)
    button = screen(ALL, 'Подписок 2', 'Серверов 4', absent=(RETRY,))
    require(saved(2, 2) == [original, other], 'Switching tabs changed the imported providers or selection')
    # Keep profiles in source order so check_store validates every SNI,
    # transport and ID across both sources, including the last XHTTP entry.
    server.steps.update({first: (503, b'', None), second: response(*range(3, COUNT + 1))})
    tap(button)
    retry = screen(RETRY, ALL, 'Ошибок 1', f'Серверов {COUNT}')
    consumed(server)
    failed, refreshed = saved(2, COUNT - 2, failed=True)
    require(failed == (original[0], {**original[1], 'error': HTTPS['ERROR']}),
            'HTTP 503 changed the last successful snapshot')
    updated(other, refreshed)
    server.steps[first] = response(1, 2)
    tap(retry)
    screen(ALL, f'Серверов {COUNT}', absent=(RETRY, 'Ошибок 1'))
    consumed(server)
    recovered, untouched = saved(2, COUNT - 2)
    updated(original, recovered)
    require(untouched == refreshed, 'Retry changed the healthy source')
    HTTPS['home'](HTTPS['FIRST'])
    X['select_by_sni'](HTTPS['FIRST'], COUNT)
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](HTTPS['LAST'])
    require(saved(2, COUNT - 2, selected=COUNT - 1) == [recovered, untouched],
            'Source data or XHTTP selection changed on restart')
    consumed(server)
    refresh_from_home(server, recovered, untouched)


def run(args):
    HTTPS['install_lab'](args)
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps={}) as server:
        launch = 'am start -W -n app.velum/.MainActivity'
        if args.software_rendering:
            launch += ' --ez enable-software-rendering true --ez enable-impeller false'
        shell(launch, timeout=45)
        exercise(server)
        UPGRADE['guard'](installed=True)
    print(f'PASS two HTTPS sources, 4 to {COUNT} profiles, partial failure, selective retry,'
          ' XHTTP restart and non-selected Home refresh')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--software-rendering', action='store_true')
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, IndexError,
            subprocess.SubprocessError, zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__} in batch lab.\n')
