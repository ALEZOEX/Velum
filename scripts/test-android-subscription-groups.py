#!/usr/bin/env python3
"""Check that repeated Xray tags keep all 94 groups after Android restart.

Run python3 -IB scripts/test-android-subscription-groups.py --disposable --apk lab.apk
in a fresh isolated VelumLab with the debug-only entry point described in
test-android-subscription-https.py. Discard the lab build and AVD afterwards.
"""
import argparse
import json
from pathlib import Path
import re
import runpy
import subprocess
from urllib.parse import parse_qs, unquote, urlsplit
import zipfile


REVIEW = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-review.py')))
HTTPS, LAB, UPGRADE = REVIEW['HTTPS'], REVIEW['LAB'], REVIEW['UPGRADE']
require, shell, tap, ui = HTTPS['require'], HTTPS['shell'], HTTPS['tap'], HTTPS['ui']
control = REVIEW['control']
GROUPS = 94
COUNT = GROUPS * 2
TRANSPORTS = (
    ('TCP', '192.0.2.1', 'reality', 'tcp.invalid'),
    ('XHTTP', '192.0.2.2', 'tls', 'xhttp.invalid'),
)


def fixture():
    # Reuse the lab's synthetic VLESS credentials and transport settings.
    pair = [row['outbounds'][0] for row in json.loads(HTTPS['X']['fixture']())[:2]]
    for outbound, (tag, address, security, sni) in zip(pair, TRANSPORTS):
        outbound['tag'] = tag
        outbound['settings']['vnext'][0]['address'] = address
        outbound['streamSettings'][security + 'Settings']['serverName'] = sni
    groups = [{'remarks': f'Group{i:03}', 'outbounds': pair} for i in range(1, GROUPS + 1)]
    return json.dumps(groups, separators=(',', ':')).encode()


def snapshot(selected):
    state = json.loads(shell('run-as app.velum cat no_backup/profiles.json'))
    rows = state['profiles']
    require(state['version'] == 2 and type(state['selected']) is int
            and state['selected'] == selected and len(rows) == COUNT,
            'Unexpected group count or selection')
    require(len({row['id'] for row in rows if row['id']}) == COUNT, 'Lost profile identities')
    sub, = state['subscriptions']
    require(sub['id'] and sub['url'] == HTTPS['URL'] and sub['title'] == HTTPS['TITLE']
            and not sub['error'] and sub['importFormat'] == 'xray'
            and sub['importSummary'] == f'Импортировано {COUNT} из {COUNT}. Пропущено дублей 0.',
            'Unexpected subscription or import summary')
    for index, row in enumerate(rows):
        tag, address, security, sni = TRANSPORTS[index % 2]
        group = f'Group{index // 2 + 1:03}'
        uri = urlsplit(row['uri'])
        query = parse_qs(uri.query, keep_blank_values=True)
        require(row['subscriptionId'] == sub['id']
                and re.fullmatch(rf'{group}[\W_]+{tag}', row['name'])
                and unquote(uri.fragment) == row['name']
                and uri.scheme == 'vless' and uri.hostname == address and uri.port == 443
                and query.get('type') == [tag.lower()] and query.get('security') == [security]
                and query.get('sni') == [sni], f'Unexpected profile for {group} {tag}')
    return rows, sub


def import_groups():
    # The standard import helper waits for North001. Here the exact separator
    # in the first label is only known once the app has written the store.
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    ui('Вставить', 'Файл')
    tap(control())
    require(control().get('focused') == 'true', 'Import input has no focus')
    shell(f"input text {HTTPS['URL']}")
    HTTPS['hide_keyboard']()
    ui('HTTPS-подписка')
    x, y = LAB['control_center'](ui('Файл', unique=True))
    shell(f'input swipe {x} {y} {x} {y // 3} 400')
    tap(ui('Добавить провайдера', unique=True))
    ui('Подключить VPN', 'Подписки', timeout=60)


def exercise(server):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    import_groups()
    REVIEW['consumed'](server)
    saved = snapshot(0)
    rows, _ = saved
    target = rows[-1]['name']
    tap(ui(rows[0]['name'], 'Подключить VPN', unique=True))
    ui('Выбор сервера')
    tap(control())
    require(control().get('focused') == 'true', 'Server search has no focus')
    # Android input text decodes %s as a space between the two search terms.
    shell(f'input text Group{GROUPS:03}%sxhttp.invalid && input keyevent ENTER')
    ui(f'Профилей 1 из {COUNT}')
    tap(control(target, 'SNI · xhttp.invalid', 'VLESS · XHTTP · TLS'))
    ui(target, 'Подключить VPN', unique=True)
    require(snapshot(COUNT - 1) == saved, 'Selection changed subscription')
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](target)
    require(snapshot(COUNT - 1) == saved, 'Restart changed subscription')
    UPGRADE['guard'](installed=True)
    REVIEW['consumed'](server)


def run(args):
    HTTPS['install_lab'](args)
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[(200, fixture(), None)]) as server:
        exercise(server)
    print('PASS 94 Xray groups, 188 profiles, selection by group and SNI retained after restart',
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
