#!/usr/bin/env python3
"""Import a synthetic Xray list through Velum's Android text file picker.

Run python3 -IB scripts/test-android-subscription-ui.py --disposable --apk debug.apk
in the same fresh isolated VelumLab as test-android-preserve.py (English AOSP
34, unlocked, no third-party packages). Discard the AVD afterwards. The two
provider groups share one endpoint. This tests local import, not HTTPS fetch,
VPN connectivity or refresh. No clipboard, trust changes or store seeding.
"""
import argparse
import base64
import json
from pathlib import Path
import runpy
import secrets
import subprocess
import time
from urllib.parse import parse_qs, urlsplit
import xml.etree.ElementTree as ET
import zipfile


UPGRADE = runpy.run_path(str(Path(__file__).with_name('test-android-preserve.py')))
LAB = UPGRADE['LAB']
require, shell = LAB['require'], LAB['shell']
ui, tap = LAB['wait_ui'], LAB['tap']
COUNT = 188
FIRST, LAST, SNI = 'North001', 'South188', 'front188.invalid'


def fixture(count=COUNT):
    rows = []
    for i in range(1, count + 1):
        north = i % 2 == 1
        settings = {'serverName': f'front{i}.invalid'}
        if north:
            settings.update(publicKey=base64.urlsafe_b64encode(bytes(range(32))).decode().rstrip('='),
                            shortId='abcd', fingerprint='chrome')
        security = 'reality' if north else 'tls'
        stream = {'network': 'tcp' if north else 'xhttp', 'security': security,
                  security + 'Settings': settings}
        if not north:
            stream['xhttpSettings'] = {'path': '/stream', 'host': 'edge.invalid', 'mode': 'stream-up'}
        rows.append({
            'remarks': ('North' if north else 'South') + f'{i:03}',
            'outbounds': [{
                'tag': 'proxy', 'protocol': 'vless',
                'settings': {'vnext': [{'address': '192.0.2.1', 'port': 443, 'users': [
                    {'id': '00000000-0000-4000-8000-000000000001', 'encryption': 'none'}]}]},
                'streamSettings': stream,
            }],
        })
    return json.dumps(rows, separators=(',', ':')).encode()


def pick_file(name):
    picker = dict(system=True, package='com.android.documentsui')
    root = ui('Downloads', alternative_targets=('Recent',), **picker)
    if LAB['label'](root) == 'Recent':
        tap(ui('Show roots', 'Recent', unique=True, **picker))
        tap(ui('Downloads', unique=True, **picker))
    target = ui(name, 'Downloads', 'Files in Downloads', unique=True, timeout=45, **picker)
    require(target.get('resource-id', '').endswith(':id/title'), 'Not a Downloads file')
    tap(target)


def import_file(*, data=None, first=FIRST, preview='JSON Xray · новых профилей — 188 из 188',
                submit='Добавить сервер'):
    # Downloads is shared storage. Only publish generated, non-sensitive bytes
    # to the isolated, empty lab. Never overwrite an existing guest file.
    name = f'vl-{secrets.token_hex(6)}.txt'
    path = '/sdcard/Download/' + name
    shell(f'umask 077; set -C; : > {path}')
    try:
        shell(f'cat >> {path}', data=fixture() if data is None else data)
        shell('am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE '
              f'-d file://{path} >/dev/null')
        tap(ui('Файл', 'Вставить', unique=True))
        pick_file(name)
        ui(preview, timeout=60)
        # Reveal the submit button even on a 360 x 640 dp display.
        x, y = LAB['control_center'](ui('Файл', unique=True))
        shell(f'input swipe {x} {y} {x} {y // 2} 400')
        tap(ui(submit, unique=True))
        ui(first, 'Подключить VPN', unique=True, timeout=60)
    finally:
        UPGRADE['guard'](installed=True)
        shell(f'rm -f {path} && test ! -e {path}')


def app_screens(*, timeout=30):
    deadline = time.monotonic() + timeout
    path = LAB['UI_FILE']
    while time.monotonic() < deadline:
        xml = shell(f'uiautomator dump {path} >/dev/null && cat {path}; rm -f {path}')
        try:
            root = ET.fromstring(xml)
        except ET.ParseError:
            time.sleep(.3)
            continue
        yield [node for node in root.iter('node') if node.get('package') == LAB['PACKAGE']]


def label_lines(node):
    return (node.get('content-desc') or node.get('text') or '').splitlines()


def control(*lines):
    # Flutter merges ListTile text into a multiline accessibility description.
    # The search hint itself isn't exposed on every Android build.
    for nodes in app_screens():
        matches = [node for node in nodes
                   if (set(lines) <= set(label_lines(node)) if lines
                       else node.get('class') == 'android.widget.EditText')]
        if matches:
            require(len(matches) == 1, 'Ambiguous server control')
            return matches[0]
    raise LAB['Failure']('Missing search field or expected server details')


def check_store(selected, count=COUNT):
    state = json.loads(shell('run-as app.velum cat no_backup/profiles.json'))
    rows = state['profiles']
    require(state['version'] == 2 and type(state['selected']) is int
            and state['selected'] == selected and len(rows) == count,
            'Unexpected stored count or selection')
    require(len({row['id'] for row in rows if row['id']}) == count, 'Lost profile identities')
    for i, row in enumerate(rows, 1):
        uri = urlsplit(row['uri'])
        query = parse_qs(uri.query, keep_blank_values=True)
        north = i % 2 == 1
        require(row['name'] == ('North' if north else 'South') + f'{i:03}'
                and uri.scheme == 'vless' and uri.hostname == '192.0.2.1' and uri.port == 443
                and query.get('sni') == [f'front{i}.invalid']
                and query.get('security') == ['reality' if north else 'tls']
                and query.get('type') == ['tcp' if north else 'xhttp'],
                f'Unexpected stored profile {i}')
    return state


def select_by_sni(current, count):
    require(count in (2, 4, COUNT), 'Unexpected fixture size')
    target, sni = (LAST, SNI) if count == COUNT else ('South002', 'front2.invalid')
    tap(ui(current, 'Подключить VPN', unique=True))
    ui('Выбор сервера')
    tap(control())
    require(control().get('focused') == 'true', 'Server search has no focus')
    shell(f'input text {sni} && input keyevent ENTER')
    ui(f'Профилей 1 из {count}')
    tap(control(target, 'SNI · ' + sni, 'VLESS · XHTTP · TLS'))
    ui(target, 'Подключить VPN', unique=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    apk = args.apk.resolve(strict=True)
    UPGRADE['install'](apk, UPGRADE['version'](apk), replace=False)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    import_file()
    check_store(0)
    print('PASS JSON Xray: 188 profiles on one endpoint, TCP Reality and XHTTP TLS', flush=True)
    select_by_sni(FIRST, COUNT)
    check_store(COUNT - 1)
    UPGRADE['guard'](installed=True)
    print('PASS SNI search selected and saved server 188', flush=True)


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
