"""Check an Auto member rename and explicit XHTTP defaults on refresh.

Run python3 -IB scripts/test-android-auto-renamed.py --disposable --apk lab.apk
in a fresh isolated English AOSP 34 x86_64 VelumLab as in
test-android-subscription-https.py. Use only its disposable debug entry point
scripts/tests/android-subscription-lab/main.dart.txt. Discard the AVD and APK
afterwards. Only the local HTTPS fixture is used. Do not start VPN or Auto.
"""
import argparse
import hashlib
import json
from pathlib import Path
import runpy
import subprocess
from urllib.parse import parse_qs, urlsplit
import zipfile


HTTPS = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-https.py')))
X, LAB, UPGRADE = (HTTPS[key] for key in ('X', 'LAB', 'UPGRADE'))
require, shell, tap, ui = (HTTPS[key] for key in ('require', 'shell', 'tap', 'ui'))
COUNT = 188
LAST = COUNT - 1
SNI = 'name187.invalid'
TRANSPORT = 'VLESS · XHTTP · TLS'
POWER = 'Подключить VPN'


def response(refreshed=False):
    # Mirror subscription_auto_renamed_defaults_test.dart without a local alias,
    # so the changed provider title remains observable on the selected card.
    outbounds = []
    for i in range(COUNT):
        stream = dict(network='xhttp', security='tls', tlsSettings=dict(serverName=f'name{i}.invalid'))
        if refreshed:
            stream['xhttpSettings'] = dict(mode='auto', path='/')
        outbounds.append(dict(
            tag='node-renamed' if refreshed and i == LAST else f'node-{i}',
            protocol='vless',
            settings=dict(address='edge.invalid', port=443, id='00000000-0000-4000-8000-000000000001'),
            streamSettings=stream))
    pool = dict(tag='pool', selector=['node-'], strategy=dict(type='leastPing'))
    feed = dict(remarks='Provider Auto', routing=dict(balancers=[pool]), outbounds=outbounds)
    return 200, json.dumps(feed).encode(), None


def state():
    return json.loads(shell('run-as app.velum cat no_backup/profiles.json'))


def verify(saved, selected, tag):
    rows = saved['profiles']
    provider, = saved['subscriptions']
    members = {hashlib.sha256(row['uri'].split('#', 1)[0].encode()).hexdigest() for row in rows}
    require(saved['version'] == 2 and type(saved['selected']) is int and saved['selected'] == selected
            and len(rows) == COUNT and len(provider['autoTransports']) == COUNT
            and set(provider['autoTransports']) == members and len(members) == COUNT
            and provider['url'] == HTTPS['URL'] and not provider.get('error')
            and provider['id'] and all(row['subscriptionId'] == provider['id'] for row in rows),
            'Wrong selection, provider or Auto membership')
    return profile_name(rows[selected], selected, tag)


def profile_name(row, number, tag):
    name = row['name']
    require(name.endswith(tag) and parse_qs(urlsplit(row['uri']).query).get('sni')
            == [f'name{number}.invalid'], 'Wrong selected name or SNI')
    return name


def home(name, number):
    for nodes in X['app_screens'](timeout=60):
        labels = [LAB['label'](node) for node in nodes]
        if any(labels.count(label) != 1 for label in (name, POWER, 'VPN выключен')):
            continue
        card = nodes[labels.index(name)]
        power = nodes[labels.index(POWER)]
        if (power.get('clickable') == 'true' and power.get('enabled') == 'true'
                and {TRANSPORT, f'SNI · name{number}.invalid'} <= set(X['label_lines'](card))):
            return card
    raise LAB['Failure']('Missing selected XHTTP card, matching SNI or VPN off state')


def exercise(server, updated):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    HTTPS['submit_url']()
    ui(POWER, 'VPN выключен', unique=True, timeout=90)
    require(not server.steps and not server.unexpected, 'Unexpected import requests')
    initial = state()
    first = verify(initial, 0, 'node-0')
    previous = profile_name(initial['profiles'][LAST], LAST, 'node-187')
    tap(home(first, 0))
    ui('Выбор сервера')
    tap(X['control']())
    require(X['control']().get('focused') == 'true', 'No search focus')
    shell(f'input text {SNI} && input keyevent ENTER')
    ui(f'Профилей 1 из {COUNT}')
    tap(X['control'](previous, f'SNI · {SNI}', TRANSPORT))
    home(previous, LAST)
    verify(state(), LAST, 'node-187')

    # Arm the second response only once the manual refresh button is visible.
    tap(ui('Подписки', previous, POWER, unique=True))
    HTTPS['wait_subscription'](COUNT)
    refresh = ui('Обновить', HTTPS['TITLE'], unique=True)
    require(not server.steps and not server.unexpected, 'Unexpected automatic refresh')
    server.steps.append(updated)
    tap(refresh)
    before, = initial['subscriptions']
    for nodes in X['app_screens'](timeout=60):
        labels = {line for node in nodes for line in X['label_lines'](node)}
        if server.steps or not {HTTPS['TITLE'], f'Серверы · {COUNT}', 'Обновить'} <= labels:
            continue
        saved = state()
        provider, = saved['subscriptions']
        if provider['lastUpdated'] != before['lastUpdated']:
            break
    else:
        raise LAB['Failure']('No committed HTTPS refresh')
    require(provider['id'] == before['id'] and all('node-187' not in row['name'] for row in saved['profiles']),
            'Provider changed or obsolete tag survived')
    renamed = verify(saved, LAST, 'node-renamed')
    HTTPS['home'](renamed)
    home(renamed, LAST)
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](renamed)
    home(renamed, LAST)
    require(verify(state(), LAST, 'node-renamed') == renamed, 'Selection changed on restart')
    UPGRADE['guard'](installed=True)


def run(args):
    HTTPS['install_lab'](args)
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[response()]) as server:
        exercise(server, response(refreshed=True))
    print('PASS 188 Auto members, renamed last XHTTP selection retained on refresh and restart, VPN off')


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
