#!/usr/bin/env python3
"""Check home refresh, TCP ping and automatic selection without starting VPN.

Run python3 -IB scripts/test-android-home-actions.py --disposable --apk lab.apk
in a fresh isolated AOSP 34 VelumLab with the subscription debug entry point
described in test-android-subscription-https.py. Discard the APK and AVD after use.
"""
import argparse
import json
import re
from pathlib import Path
import runpy
import select
import socket
import subprocess
from urllib.parse import urlsplit
import zipfile


HTTPS = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-https.py')))
LAB, UPGRADE, X = HTTPS['LAB'], HTTPS['UPGRADE'], HTTPS['X']
require, shell, ui, tap = HTTPS['require'], HTTPS['shell'], HTTPS['ui'], HTTPS['tap']
FIRST, SECOND = HTTPS['FIRST'], HTTPS['SECOND']
# Guest loopback (closed), then the emulator alias for isolated host loopback.
ENDPOINTS = (('127.0.0.1', 19080), ('10.0.2.2', 19081))
POWER = 'Подключить VPN'
OFF = 'VPN выключен'


def responses():
    rows = json.loads(X['fixture']())[:2]
    for row, (address, port) in zip(rows, ENDPOINTS):
        row['outbounds'][0]['settings']['vnext'][0].update(address=address, port=port)
    return [(200, json.dumps(rows[:count]).encode(), None) for count in (1, 2)]


def snapshot(selected, count):
    require(not LAB['tunnels']() and 'VPN' not in LAB['uplinks'](), 'Unexpected VPN')
    shell("run-as app.velum sh -c 'test ! -e no_backup/vpn-session.json'")
    state = json.loads(shell('run-as app.velum cat no_backup/profiles.json'))
    rows = state['profiles']
    require(state['version'] == 2 and type(state['selected']) is int
            and state['selected'] == selected and len(rows) == count
            and len(state['subscriptions']) == 1, 'Unexpected profile count or selection')
    sub, = state['subscriptions']
    require(sub['url'] == HTTPS['URL'] and sub['title'] == HTTPS['TITLE']
            and sub['id'] and sub['lastUpdated'] and sub['error'] == ''
            and len({row['id'] for row in rows if row['id']}) == count,
            'Unexpected provider or profile identities')
    for row, name, endpoint in zip(rows, (FIRST, SECOND), ENDPOINTS):
        uri = urlsplit(row['uri'])
        require(row['name'] == name and row['subscriptionId'] == sub['id']
                and uri.scheme == 'vless' and (uri.hostname, uri.port) == endpoint,
                'Unexpected saved TCP endpoint')
    return rows, sub


def selected_card(nodes, name):
    # Both servers can be visible in the group. Match the selected tile's
    # title and SNI together, never a title and an unrelated row's subtitle.
    sni = 'SNI · front1.invalid' if name == FIRST else 'SNI · front2.invalid'
    cards = [X['label_lines'](node) for node in nodes if LAB['label'](node) == name]
    return len(cards) == 1 and sni in cards[0]


def action(button, current):
    tap(ui(button, current, OFF, POWER, unique=True, absent=('Отключить VPN',)))


def probe_result(peer, saved, selected, prefix):
    # MobileProbes keeps latency in memory only. Compare the UI with the
    # actual stream, and verify that only the selection can change on disk.
    name = SECOND if selected else FIRST
    result = r'(?:<1|[1-9][0-9]*) мс' if selected else 'нет соединения'
    for nodes in X['app_screens'](timeout=45):
        lines = [line for node in nodes for line in X['label_lines'](node)]
        if selected_card(nodes, name) and {POWER, OFF} <= set(lines) and any(
                re.fullmatch(re.escape(prefix) + result, line) for line in lines):
            break
    else:
        raise LAB['Failure']('Missing or incorrect home TCP result')
    require(snapshot(selected, 2) == saved, 'Probe changed saved subscription data')
    if selected:
        require(select.select([peer], [], [], 3)[0], 'No connection to TCP peer')
        connection, _ = peer.accept()
        with connection:
            connection.settimeout(4)
            require(connection.recv(1) == b'', 'Unexpected payload on TCP probe')
    require(not select.select([peer], [], [], 0)[0], 'Unexpected TCP connection')


def restart_screen():
    for nodes in X['app_screens']():
        lines = [line for node in nodes for line in X['label_lines'](node)]
        if selected_card(nodes, SECOND) and {OFF, POWER, 'Пинг', 'Автоподбор',
                                             'Проверить HTTPS', 'Обновить'} <= set(lines):
            require(not any(line.startswith(('Последний замер TCP', 'Пинг TCP', 'Выбран лучший'))
                            for line in lines), 'Stale TCP result after restart')
            return
    raise LAB['Failure']('Home actions or selection missing after restart')


def exercise(server, peer):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    HTTPS['import_url']()
    initial, provider = snapshot(0, 1)
    require(len(server.steps) == 1 and initial[0]['lastChecked'] is None,
            'Unexpected request or probe before refresh')
    action('Обновить', FIRST)
    ui('Подписка обновлена · новых серверов 1', FIRST, POWER, OFF, timeout=60)
    rows, updated = snapshot(0, 2)
    require(not server.steps and not server.unexpected and rows[:1] == initial
            and updated['id'] == provider['id'] and updated['lastUpdated'] != provider['lastUpdated']
            and rows[1]['lastChecked'] is None, 'Expected one new profile from home refresh')
    print('PASS home HTTPS refresh from 1 to 2 profiles', flush=True)

    saved = rows, updated
    action('Пинг', FIRST)
    probe_result(peer, saved, 0, 'Пинг TCP · ')
    action('Автоподбор', FIRST)
    button = ui('Только TCP', 'Проверить через серверы', unique=True)
    require(snapshot(0, 2) == saved, 'Selection or profiles changed before explicit choice')
    require(not select.select([peer], [], [], 0)[0], 'TCP before explicit choice')
    tap(button)
    probe_result(peer, saved, 1, 'Выбран лучший · TCP · ')
    action('Пинг', SECOND)
    probe_result(peer, saved, 1, 'Пинг TCP · ')
    print('PASS closed port, automatic TCP selection and direct ping of local peer', flush=True)

    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](SECOND)
    restart_screen()
    require(snapshot(1, 2) == saved
            and not select.select([peer], [], [], 0)[0], 'Unexpected state or probe on restart')
    UPGRADE['guard'](installed=True)


def run(args):
    HTTPS['install_lab'](args)
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=responses()) as server:
        with socket.create_server(('127.0.0.1', ENDPOINTS[1][1])) as peer:
            exercise(server, peer)
    print('PASS restart preserved selection and refreshed profiles, VPN remained off', flush=True)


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
