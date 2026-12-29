#!/usr/bin/env python3
"""Check ordinary HTTPS discovery, Auto membership and source navigation.

Run python3 -IB scripts/test-android-expanded-xray.py --disposable --apk lab.apk
in the fresh isolated AOSP subscription lab from test-android-subscription-https.py.
Only the local HTTPS fixture is contacted. Do not start Auto or the VPN.
Discard the AVD and debug build afterwards.
"""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import runpy
import subprocess
from urllib.parse import urlsplit
import zipfile


MANAGEMENT = runpy.run_path(str(Path(__file__).with_name('test-android-provider-management.py')))
FULL, screen = MANAGEMENT['FULL'], MANAGEMENT['screen']
HTTPS, X, LAB, UPGRADE = (FULL[key] for key in ('HTTPS', 'X', 'LAB', 'UPGRADE'))
require, shell, tap, ui = (FULL[key] for key in ('require', 'shell', 'tap', 'ui'))
control, consumed = FULL['control'], FULL['consumed']
COUNT, AUTO = 193, 191
SUMMARY = (
    'Ранее — 193 · Получено — 193',
    'К импорту — 193 · Дубликаты — 0',
    'С SNI — 193',
    'TCP — 97 · XHTTP — 96',
    'Формат — JSON Xray',
)


def responses():
    first, full = FULL['responses'](count=COUNT, auto_count=AUTO)
    links = FULL['initial_links'](first)
    short = (200, base64.b64encode('\n'.join(links).encode()), None)
    # Reverse standalone rows only. Auto still selects the same transports
    # in the same order, including both own- and partner- tags.
    auto, *rows = json.loads(full[1])
    reordered = (200, json.dumps([auto, *reversed(rows)], ensure_ascii=False, indent=2).encode(), None)
    return short, full, reordered


def compact_aliases(short):
    # Change only the wire form. Verify the result against the unmodified
    # fixture, including all four TLS names, credentials, labels and flows.
    code, body, header = short
    links = base64.b64decode(body, validate=True).decode().splitlines()
    require(len(links) == 4, 'Expected exactly four baseline transports')
    for index, key in enumerate(('serverName', 'peer', 'SNI', 'server_name')):
        require(links[index].count('&sni=') == 1, 'Expected one explicit TLS name')
        param = '&flow=' if index == 1 else ''
        links[index] = links[index].replace('&sni=', f'{param}&{key}=')
    return code, base64.b64encode('\n'.join(links).encode()), header


def verify_profiles(rows, sub, short):
    links = base64.b64decode(short[1], validate=True).decode().splitlines()
    fields = FULL['link_fields']
    require([fields(row['uri']) for row in rows[:4]] == list(map(fields, links)),
            'Discovery changed the four original servers or lost full Xray')
    require(all(urlsplit(row['uri']).netloc == urlsplit(links[0]).netloc for row in rows),
            'Expanded profiles changed the shared credentials or endpoint')
    members = {hashlib.sha256(row['uri'].split('#', 1)[0].encode()).hexdigest()
               for row in rows[:AUTO]}
    saved = sub.get('autoTransports', [])
    require(len(saved) == len(members) == AUTO and set(saved) == members,
            'Wrong provider-defined Auto group')


def discovered(short):
    rows, sub = HTTPS['snapshot'](0, COUNT)
    require(sub.get('fullXray') is True, 'Discovery lost full Xray')
    verify_profiles(rows, sub, short)
    return rows, sub


def search(number):
    tap(control())
    require(control().get('focused') == 'true', 'Server search has no focus')
    shell(f'input text front{number}.invalid && input keyevent ENTER')


def linked_source(server, full, saved):
    tap(ui('Серверы', 'South190', 'Подключить VPN', unique=True))
    screen('Авто', 'Профилей 191 · VelumLab', 'Профилей 193  ·  TCP-адресов 1')
    search(192)
    labels = ('South192', 'SNI · front192.invalid', 'VLESS · XHTTP · TLS',
              'Профилей 1 из 193  ·  TCP-адресов 1')
    tap(screen(*labels, menu=True))
    tap(screen('Открыть подписку', 'Параметры сервера'))
    screen('Подписка', HTTPS['TITLE'], 'Серверы · 193')
    tap(screen('Проверить ответ подписки', scroll=True))
    check = screen('Проверить', scroll=True)
    consumed(server)
    server.steps.append(full)
    tap(check)
    control(*SUMMARY)
    consumed(server)
    require(HTTPS['snapshot'](189, COUNT) == saved, 'Review changed the selected server')
    shell('input keyevent BACK')
    screen('Подписка')
    shell('input keyevent BACK')
    # The caller should still show the exact filtered result, outside Auto.
    screen(*labels)
    tap(control(*labels[:3]))
    ui('South192', 'Подключить VPN', unique=True)
    require(HTTPS['snapshot'](191, COUNT) == saved, 'Selection changed subscription')


def refresh(server, reordered, saved, *, current='South192', selected=191):
    rows, before = saved
    consumed(server)
    server.steps.append(reordered)
    HTTPS['refresh'](current, COUNT)
    for nodes in X['app_screens'](timeout=60):
        labels = {line for node in nodes for line in X['label_lines'](node)}
        if server.steps or not {HTTPS['TITLE'], 'Серверы · 193', 'Обновить'} <= labels:
            continue
        state = json.loads(shell('run-as app.velum cat no_backup/profiles.json'))
        sub, = state['subscriptions']
        if sub['lastUpdated'] == before['lastUpdated']:
            continue
        require(state['version'] == 2 and type(state['selected']) is int
                and state['selected'] == COUNT - 1 - selected and state['profiles'] == rows[::-1]
                and sub == dict(before, lastUpdated=sub['lastUpdated']),
                'Reordering lost the selected SNI, identities or Auto membership')
        consumed(server)
        HTTPS['home'](current)
        return state
    raise LAB['Failure']('No committed full Xray refresh')


def exercise(server, short, full, reordered):
    server.RequestHandlerClass = FULL['AutomaticProvider']
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    HTTPS['import_url']()
    consumed(server)
    saved = discovered(short)
    print('PASS ordinary HTTPS discovery, 4 to 193 profiles, 191 provider Auto members', flush=True)
    tap(ui(HTTPS['FIRST'], 'Подключить VPN', unique=True))
    ui('Выбор сервера')
    search(190)
    ui('Профилей 1 из 193')
    tap(control('South190', 'SNI · front190.invalid', 'VLESS · XHTTP · TLS'))
    ui('South190', 'Подключить VPN', unique=True)
    require(HTTPS['snapshot'](189, COUNT) == saved, 'Selection changed discovered servers')
    linked_source(server, full, saved)
    print('PASS 193 explicit SNI, linked subscription and back, selection inside and outside Auto',
          flush=True)
    updated = refresh(server, reordered, saved)
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch']('South192')
    require(json.loads(shell('run-as app.velum cat no_backup/profiles.json')) == updated,
            'Restart changed refreshed state')
    tap(ui('Серверы', 'South192', 'Подключить VPN', unique=True))
    screen('Авто', 'Профилей 191 · VelumLab', 'Профилей 193  ·  TCP-адресов 1')
    consumed(server)
    UPGRADE['guard'](installed=True)


class SignedProvider(FULL['Provider']):
    def send_header(self, keyword, value):
        if keyword.lower() != 'profile-title':
            super().send_header(keyword, value)


def signed_body(full, title):
    # A provider may encode selector as a Go StringList. Keep the same
    # candidate set and independent entries as the ordinary fixture.
    auto, *rows = json.loads(full[1])
    auto['remarks'] = title
    routing = auto['routing']
    pool, = routing['balancers']
    pool['selector'] = ','.join(pool['selector'])
    pool['strategy'] = {'type': 'leastping', 'settings': {}}
    terminal, = routing['rules']
    routing['rules'] = [dict(terminal, ruleTag=network, network=[network])
                        for network in ('UDP', 'tcp')]
    return json.dumps([auto, *rows], ensure_ascii=False, indent=2).encode()


def clear_lab():
    # Only the disposable lab package installed by install_lab is reset.
    UPGRADE['guard'](installed=True)
    require(shell('pm clear app.velum', timeout=45).strip() == b'Success', 'Lab reset failed')


ANNOUNCEMENT = 'Тестовое сообщение'


def preamble_response(short):
    # No HTTP title. Without the body fields the client stops at four nodes.
    lines = [
        b'#profile-title: base64:' + base64.b64encode(HTTPS['TITLE'].encode()),
        b'#profile-update-interval: 12',
        b'#subscription-userinfo: upload=1; download=2; total=100',
        b'#announce: base64:' + base64.b64encode(ANNOUNCEMENT.encode()),
        base64.b64decode(short[1], validate=True),
    ]
    return 200, base64.b64encode(b'\r\n'.join(lines)), None


class PreambleProvider(FULL['AutomaticProvider']):
    def send_header(self, keyword, value):
        if keyword.lower() != 'profile-title':
            super().send_header(keyword, value)


def preamble_import(short, full):
    clear_lab()
    steps = [preamble_response(short), full]
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=steps) as server:
        server.RequestHandlerClass = PreambleProvider
        shell('am start -W -n app.velum/.MainActivity', timeout=45)
        HTTPS['import_url']()
        consumed(server)
        _, sub = discovered(short)
        require((sub['upload'], sub['download'], sub['total']) == (1, 2, 100)
                and sub['intervalMinutes'] == 720 and sub['autoUpdate'] is False,
                'Wrong account, interval or update preference')
        tap(ui('Подписки', HTTPS['FIRST'], 'Подключить VPN', unique=True))
        HTTPS['wait_subscription'](COUNT)
        label = 'Сообщение провайдера'
        tap(screen(label, absent=(ANNOUNCEMENT,), scroll=True))
        tap(screen(label, ANNOUNCEMENT))
        screen(label, absent=(ANNOUNCEMENT,))
        consumed(server)
        UPGRADE['guard'](installed=True)


def direct_import(short, full):
    clear_lab()
    target = '/velum?sig=lab-fixture&expires=2000000000'
    source = HTTPS['URL'] + target[len('/velum'):]
    group = 'VelumLab | Авто'
    body = signed_body(full, group)
    require(1024 ** 2 < len(body) < 8 * 1024 ** 2, 'Expected a large JSON response')
    # Reinstall the local CA after clearing the previous import.
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[(200, body, None)]) as server:
        server.expected_path = target
        server.RequestHandlerClass = SignedProvider
        shell('am start -W -n app.velum/.MainActivity', timeout=45)
        HTTPS['import_url'](url=source)
        consumed(server)
        profiles, sub = HTTPS['snapshot'](0, COUNT, url=source, title=urlsplit(source).hostname)
        require(not sub.get('fullXray') and not sub.get('originalOnly'), 'Changed provider URL policy')
        verify_profiles(profiles, sub, short)
        require(sub.get('autoTitle') == group, 'Lost original leastPing name')
        tap(ui('Серверы', HTTPS['FIRST'], 'Подключить VPN', unique=True))
        screen(group, 'Профилей 191 · 10.0.2.2', 'Профилей 193  ·  TCP-адресов 1')
        consumed(server)
        UPGRADE['guard'](installed=True)


def run(args):
    HTTPS['install_lab'](args)
    short, full, reordered = responses()
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[compact_aliases(short), full]) as server:
        exercise(server, short, full, reordered)
    print('PASS compact SNI aliases, reversed Xray refresh and restart retained South192 and Auto, VPN off', flush=True)
    preamble_import(short, full)
    print('PASS 4 to 193 with body fields only, 191 Auto members, usage, 12h hint and private announcement',
          flush=True)
    direct_import(short, full)
    print('PASS signed URL without profile-title, one fetch, 193 ordered profiles and named Auto with string selectors',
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
