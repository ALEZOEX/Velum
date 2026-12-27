#!/usr/bin/env python3
"""Verify provider rule revisions and revocation on one live XHTTP endpoint.

Use the fresh isolated English AOSP 34 lab and separate lab_subscription
debug APK of test-android-subscription-xhttp.py. Start a fresh loopback
test-android-xhttp.py with --observe-sni --observe-routes and provision
the synthetic 2.16.21.17/32 local route inside that private namespace
as in test-android-signed-geo-traffic.py. No Geo catalog is required.

python3 -IB scripts/test-android-provider-traffic.py --disposable \
    --apk lab.apk --ndk "$NDK" --xhttp "$PROFILES"
Discard the AVD, lab APK and disposable peer after the test.
"""
import argparse
import hashlib
import json
from pathlib import Path
import runpy
import subprocess
import threading
import zipfile


HERE = Path(__file__).resolve().parent
LAB_TEST = runpy.run_path(str(HERE / 'test-android-subscription-xhttp.py'))
MANAGE = runpy.run_path(str(HERE / 'test-android-provider-management.py'))
LAB, PEER, PREP, GAMES, HTTPS, FULL, REVIEW = (
    LAB_TEST[k] for k in ('LAB', 'PEER', 'PREP', 'GAMES', 'HTTPS', 'FULL', 'REVIEW'))
UPGRADE = FULL['UPGRADE']
require, shell, tap, ui = LAB['require'], LAB['shell'], LAB['tap'], LAB['wait_ui']
NAME = PEER['VPN']['NAME']
TARGET = GAMES['RU']
NEW = 'Принять новую версию'
RESET = 'Вернуть общий профиль'


def response(data, action):
    row, = json.loads(data)
    row['outbounds'].extend([{'tag': 'direct', 'protocol': 'freedom'},
                             {'tag': 'block', 'protocol': 'blackhole'}])
    row['routing'] = {'domainStrategy': 'AsIs', 'rules': [
        {'type': 'field', 'outboundTag': action, 'ip': [TARGET]},
        {'type': 'field', 'outboundTag': 'proxy', 'network': 'tcp,udp'},
    ]}
    return 200, json.dumps([row]).encode(), None


def policy(action):
    return dict(name='Xray', routeMode='rules', rules=[
        dict(action=action, type='ip', value=TARGET),
        dict(action='proxy', type='protocol', value='tcp'),
        dict(action='proxy', type='protocol', value='udp'),
    ])


def check_state(state, suggested, approved):
    sub, = state['subscriptions']
    settings = state['settings']
    require(settings['routeMode'] == 'global' and settings['rules'] == []
            and not sub.get('unsupportedRouting') and sub.get('suggestedRouting') == policy(suggested)
            and (sub.get('approvedRouting') == policy(approved) if approved else 'approvedRouting' not in sub),
            'Unexpected proposal, approval or global rules')


def check_session(state):
    profile, = state['profiles']
    sub, = state['subscriptions']
    source = hashlib.sha256(sub['id'].encode()).hexdigest()[:16]
    session = json.loads(shell('run-as app.velum cat no_backup/vpn-session.json'))
    expected = sub.get('approvedRouting', state['settings'])
    require(session['uri'] == profile['uri'] and session.get('profileSource') == source
            and session['exclusions'] == []
            and all(session['settings'][key] == expected[key] for key in ('routeMode', 'rules')),
            'Wrong server, source or policy in the active VPN')


def change(action):
    tap(ui('Подписки', NAME, 'Подключить VPN', unique=True))
    status = 'Доступна новая версия' if action == NEW else 'Сохранены правила подписки'
    tap(MANAGE['screen']('Правила подписки', status, scroll=True))
    ui('Закрыть', 'Правила подписки')
    button = MANAGE['screen'](action, scroll=True)
    require(button.get('enabled') == 'true', 'Routing action unavailable')
    tap(button)
    result = 'Сохранены правила подписки' if action == NEW else 'Выбран общий профиль'
    MANAGE['screen']('Правила подписки', result, absent=('Закрыть', 'Доступна новая версия'))


def restart():
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](NAME)


class Traffic:
    def __init__(self, path, nonce, marker, accepted):
        self.peer = PEER['Handoff'](path, nonce)
        self.marker, self.accepted = marker, accepted

    def probe(self, state, action):
        check_session(state)
        self.peer.check_trace()
        self.accepted.clear()
        if action == 'proxy':
            LAB['http'](TARGET, self.peer.nonce, xhttp=True)
            require(not self.accepted.is_set(), 'Global profile reached the direct sink')
            self.peer.expected += b'H'
        else:
            require(action in ('direct', 'block'), 'Unknown route assertion')
            LAB_TEST['direct'](self.marker, self.accepted, 'velum.test', block=action == 'block')
        self.peer.check_trace()
        print('PASS TCP', TARGET, action, flush=True)

    def reconnect(self, state, action):
        restart()
        require(LAB_TEST['stored']() == state, 'Restart changed subscription or settings')
        previous = LAB['sni_count'](self.peer.sni)
        tap(ui('Подключить VPN', NAME, unique=True))
        LAB['active'](NAME)
        try:
            identity, before = GAMES['ROUTES']['connection']()
            # Bracket a rejection with successful probes through the same VPN.
            for address in (LAB['IPV4'], LAB['IPV6']):
                LAB['http'](address, self.peer.nonce, xhttp=True)
                self.peer.expected += b'H'
                self.peer.check_trace()
                if address == LAB['IPV4']:
                    self.probe(state, action)
            current, after = GAMES['ROUTES']['connection']()
            require(identity == current and all(a > b for a, b in zip(after, before, strict=True))
                    and LAB['sni_count'](self.peer.sni) > previous,
                    'Missing fresh XHTTP handshake or bidirectional VPN traffic')
        finally:
            tap(ui('Отключить VPN', NAME, unique=True))
            ui('VPN выключен', 'Подключить VPN')
            LAB['expect_tunnels'](0)
            UPGRADE['guard'](installed=True)
        self.peer.check_trace()


def exercise(server, data, traffic):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    HTTPS['import_url'](full_xray=True, first=NAME, review_rules=True)
    FULL['consumed'](server)
    initial = LAB_TEST['stored']()
    check_state(initial, 'direct', None)
    tap(REVIEW['review'](None, 3))
    ui(NAME, 'Подключить VPN', unique=True)
    sub, = initial['subscriptions']
    approved = dict(sub, approvedRouting=policy('direct'))
    require(LAB_TEST['stored']() == dict(initial, subscriptions=[approved]),
            'First approval changed unrelated data')

    def first():
        traffic.peer.expected += b'HH'
        traffic.probe(LAB_TEST['stored'](), 'direct')

    # The first connection configures lab DNS and accepts Android's VPN prompt.
    PEER['check_traffic'](traffic.peer.sni, traffic.peer.nonce, routes=first)
    baseline = LAB_TEST['stored']()
    check_state(baseline, 'direct', 'direct')
    require(baseline['profiles'] == initial['profiles'] and baseline['subscriptions'] == [approved],
            'First connection changed the endpoint or provider')
    FULL['consumed'](server)
    server.steps.append(response(data, 'block'))
    tap(ui('Подписки', NAME, 'Подключить VPN', unique=True))
    tap(MANAGE['screen']('Обновить', 'Серверы · 1', scroll=True))
    MANAGE['screen']('Правила подписки', 'Доступна новая версия')
    FULL['consumed'](server)
    updated = LAB_TEST['stored']()
    pending, = updated['subscriptions']
    require(pending['lastUpdated'] != approved['lastUpdated']
            and pending == dict(approved, lastUpdated=pending['lastUpdated'], suggestedRouting=policy('block'))
            and updated == dict(baseline, subscriptions=[pending]),
            'Refresh changed the accepted policy, URI, source or global settings')
    traffic.reconnect(updated, 'direct')
    change(NEW)
    changed = dict(pending, approvedRouting=policy('block'))
    traffic.reconnect(dict(updated, subscriptions=[changed]), 'block')
    change(RESET)
    restored = {key: value for key, value in changed.items() if key != 'approvedRouting'}
    traffic.reconnect(dict(updated, subscriptions=[restored]), 'proxy')
    FULL['consumed'](server)


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=True)
    data, nonce = PEER['fixture'](args.xhttp, full_xray=True)
    accepted = threading.Event()
    with GAMES['direct_sink'](accepted) as marker, GAMES['guest_probe'](args.ndk):
        traffic = Traffic(args.xhttp, nonce, marker, accepted)
        LAB['sni_count'](traffic.peer.sni)
        LAB_TEST['direct'](marker, accepted, 'velum.test', preflight=True)
        HTTPS['install_lab'](args)
        with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[response(data, 'direct')]) as server:
            server.expected_path = '/velum?format=xray'
            server.RequestHandlerClass = FULL['Provider']
            exercise(server, data, traffic)
    print('PASS same XHTTP URI, direct retained pending review, block approved, global proxy restored',
          flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    for option in ('--apk', '--ndk', '--xhttp'):
        parser.add_argument(option, type=Path, required=True)
    try:
        run(parser.parse_args())
    except (LAB['Failure'], HTTPS['LAB']['Failure'], MANAGE['LAB']['Failure'],
            PEER['VPN']['ROUTES']['LAB']['Failure'], GAMES['LAB']['Failure'],
            GAMES['ROUTES']['LAB']['Failure'], GAMES['PREP']['PEER']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, peer and APK inputs.\n')
