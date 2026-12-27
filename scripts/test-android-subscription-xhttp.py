#!/usr/bin/env python3
"""Verify an explicit full-Xray HTTPS import and a real XHTTP tunnel.

Use the isolated AOSP and XHTTP peer from test-android-signed-xhttp.py
with --observe-sni. This test requires the separate subscription lab APK
and never adds a certificate to Android's trust store. Discard the lab.
"""
import argparse
import json
from pathlib import Path
import runpy
import subprocess
from urllib.parse import parse_qs, urlsplit
import zipfile


HERE = Path(__file__).resolve().parent
FULL = runpy.run_path(str(HERE / 'test-android-full-xray.py'))
HTTPS = FULL['HTTPS']
PEER = runpy.run_path(str(HERE / 'test-android-signed-xhttp.py'))
LAB, PREP = PEER['LAB'], PEER['PREP']
require = LAB['require']


def verify_store(state):
    profile, = state['profiles']
    sub, = state['subscriptions']
    require(state['version'] == 2 and state['selected'] == 0
            and sub['url'] == HTTPS['URL'] and sub.get('fullXray') is True
            and sub['importFormat'] == 'xray' and not sub['error'] and sub['id']
            and profile['subscriptionId'] == sub['id'] and profile['name'] == PEER['VPN']['NAME'],
            'Unexpected stored XHTTP subscription')
    uri = urlsplit(profile['uri'])
    fields = parse_qs(uri.query, strict_parsing=True, keep_blank_values=True)
    expected = {
        'security': 'reality', 'type': 'xhttp', 'sni': 'localhost',
        'packetEncoding': 'xudp', 'tcpKeepAliveIdle': '30', 'tcpKeepAliveInterval': '15',
        'xPaddingBytes': '100-1000', 'xmuxHKeepAlivePeriod': '25',
        'xmuxHMaxReusableSecs': '3600-7200', 'xmuxMaxConnections': '4',
    }
    require(uri.scheme == 'vless' and uri.hostname == '10.0.2.2' and uri.port == 19447
            and all(fields.get(key) == [value] for key, value in expected.items()),
            'Unexpected endpoint or missing XHTTP settings')


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=True)
    data, nonce = PEER['fixture'](args.xhttp, full_xray=True)
    witness = args.xhttp.with_name(args.xhttp.name + '.sni')
    LAB['sni_count'](witness)
    HTTPS['install_lab'](args)
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[(200, data, None)]) as server:
        server.expected_path = '/velum?format=xray'
        server.RequestHandlerClass = FULL['Provider']
        LAB['shell']('am start -W -n app.velum/.MainActivity', timeout=45)
        HTTPS['import_url'](full_xray=True, first=PEER['VPN']['NAME'])
        FULL['consumed'](server)
        verify_store(json.loads(LAB['shell']('run-as app.velum cat no_backup/profiles.json')))
        LAB['expect_tunnels'](0)
        PEER['check_traffic'](witness, nonce)
    print('PASS lab HTTPS full Xray, XHTTP settings, SNI, dual-stack HTTP and disconnect', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--xhttp', type=Path, required=True)
    try:
        run(parser.parse_args())
    except (LAB['Failure'], HTTPS['LAB']['Failure'], PEER['VPN']['ROUTES']['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, peer and APK inputs.\n')
