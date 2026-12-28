#!/usr/bin/env python3
"""Verify an explicit full-Xray HTTPS import and a real XHTTP tunnel.

Use the isolated AOSP and XHTTP peer from test-android-signed-xhttp.py
with --observe-sni. This test requires the separate subscription lab APK
and never adds a certificate to Android's trust store. Discard the lab.
For --catalog and --ndk start the peer with --observe-routes and prepare
the synthetic loopback route from test-android-signed-geo-traffic.py in
the private namespace, never the host.
"""
import argparse
from contextlib import ExitStack
import json
from pathlib import Path
import runpy
import secrets
import subprocess
import threading
from urllib.parse import parse_qs, urlsplit
import zipfile


HERE = Path(__file__).resolve().parent
REVIEW = runpy.run_path(str(HERE / 'test-android-provider-routing.py'))
FULL = REVIEW['FULL']
HTTPS = FULL['HTTPS']
PEER = runpy.run_path(str(HERE / 'test-android-signed-xhttp.py'))
# The XHTTP peer has already loaded the Geo probe. Reuse that instance:
# each fresh load generates a different executable path on the guest.
GAMES = PEER['PROBE']
ROUTES = GAMES['ROUTES']
LAB, PREP = PEER['LAB'], PEER['PREP']
require = LAB['require']
POLICY = dict(name='Xray', routeMode='rules', rules=[
    dict(action='block', type='geosite', value='epicgames'),
    dict(action='direct', type='geoip', value='ru'),
    dict(action='proxy', type='protocol', value='tcp'),
    dict(action='proxy', type='protocol', value='udp'),
])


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


def add_policy(data):
    row, = json.loads(data)
    row['outbounds'].extend([{'tag': 'direct', 'protocol': 'freedom'},
                             {'tag': 'block', 'protocol': 'blackhole'}])
    row['routing'] = {'domainStrategy': 'AsIs', 'rules': [
        {'type': 'field', 'outboundTag': 'block', 'domain': ['geosite:epicgames']},
        {'type': 'field', 'outboundTag': 'direct', 'ip': ['geoip:ru']},
        {'type': 'field', 'outboundTag': 'proxy', 'network': 'tcp,udp'},
    ]}
    return json.dumps([row]).encode()


def stored():
    state = json.loads(LAB['shell']('run-as app.velum cat no_backup/profiles.json'))
    verify_store(state)
    return state


def approve(state):
    sub, = state['subscriptions']
    require(sub.get('suggestedRouting') == POLICY and 'approvedRouting' not in sub
            and state['settings']['routeMode'] == 'global' and not state['settings']['rules'],
            'Unexpected policy or direct access before consent')
    HTTPS['tap'](REVIEW['review']('epicgames', len(POLICY['rules'])))
    HTTPS['ui'](PEER['VPN']['NAME'], 'Подключить VPN', unique=True, timeout=60)
    require(stored() == dict(state, subscriptions=[dict(sub, approvedRouting=POLICY)]),
            'Approving subscription rules changed unrelated settings')


def direct(marker, accepted, host, *, block=False, preflight=False, address=None):
    # This IP exists only inside the isolated loopback namespace. The XHTTP
    # origin and the direct sink return different responses to the same GET.
    accepted.clear()
    request = (f'GET /{secrets.token_hex(16)} HTTP/1.1\r\nHost: {host}\r\n'
               'Connection: close\r\n\r\n').encode()
    raw = ROUTES['exchange']('PREFLIGHT' if preflight else 'TCP',
                             address or GAMES['RU'], GAMES['PORT'], request)
    if block:
        require(raw in (b'RESET\n', b'EOF\n') and not accepted.is_set(),
                'Blocked hostname reached the direct sink or returned data')
    else:
        require(raw == b'DATA\n' + marker + request and accepted.is_set(),
                'Direct destination did not return the fresh local response')


def check_witness(path, expected):
    require(path.is_file() and not path.is_symlink(),
            'Start the isolated XHTTP fixture with --observe-routes')
    with path.open('rb') as trace:
        require(trace.read(len(expected) + 1) == expected, 'Unexpected HTTP or DNS proxy requests')


def traffic(marker, accepted, nonce):
    # The same IP must be reachable on both sides of the negative control.
    domain = 'store.epicgames.com'
    direct(marker, accepted, GAMES['RU'])
    direct(marker, accepted, domain, block=True)
    direct(marker, accepted, GAMES['CONTROL'])
    # Also change only the Host at the regular working proxy destination.
    # EOF alone would be insufficient if the fixture denied all traffic.
    direct(marker, accepted, domain, block=True, address=LAB['IPV4'])
    LAB['http'](LAB['IPV4'], nonce, xhttp=True)
    for kind, address in zip((1, 28), GAMES['PEER']['DOMAINS']['other.test'], strict=True):
        for host, expected in ((domain, None), ('other.test', address)):
            query = ROUTES['dns_query'](host, kind)
            raw = ROUTES['exchange']('UDP', '172.28.0.2', 53, query)
            ROUTES['check_dns'](query, raw, expected)


def run(args):
    require(args.disposable, 'Requires --disposable')
    require(bool(args.catalog) == bool(args.ndk), 'Supply --catalog and --ndk together')
    PREP['guard'](disposable_local=True)
    data, nonce = PEER['fixture'](args.xhttp, full_xray=True)
    witness = args.xhttp.with_name(args.xhttp.name + '.sni')
    LAB['sni_count'](witness)
    with ExitStack() as stack:
        routes = None
        if args.catalog:
            trace = args.xhttp.with_name(args.xhttp.name + '.routes')
            check_witness(trace, b'')
            accepted = threading.Event()
            marker = stack.enter_context(GAMES['direct_sink'](accepted))
            stack.enter_context(GAMES['guest_probe'](args.ndk))
            direct(marker, accepted, GAMES['RU'], preflight=True)
            data = add_policy(data)

            def routes():
                check_witness(trace, b'HH')
                traffic(marker, accepted, nonce)

        HTTPS['install_lab'](args)
        server = stack.enter_context(
            HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[(200, data, None)]))
        server.expected_path = '/velum?format=xray'
        server.RequestHandlerClass = FULL['Provider']
        if args.catalog:
            REVIEW['install_catalog'](args.catalog)
        LAB['shell']('am start -W -n app.velum/.MainActivity', timeout=45)
        HTTPS['import_url'](full_xray=True, first=PEER['VPN']['NAME'], review_rules=bool(args.catalog))
        FULL['consumed'](server)
        state = stored()
        if args.catalog:
            approve(state)
        LAB['expect_tunnels'](0)
        PEER['check_traffic'](witness, nonce, routes=routes)
        if args.catalog:
            check_witness(trace, b'HHH46')
            print('PASS subscription GeoIP direct, GeoSite denied, DNS A/AAAA refused and allowed',
                  flush=True)
    print('PASS lab HTTPS full Xray, XHTTP settings, SNI, dual-stack HTTP and disconnect', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--xhttp', type=Path, required=True)
    parser.add_argument('--catalog', type=Path)
    parser.add_argument('--ndk', type=Path)
    try:
        run(parser.parse_args())
    except (LAB['Failure'], HTTPS['LAB']['Failure'], PEER['VPN']['ROUTES']['LAB']['Failure'],
            GAMES['LAB']['Failure'], ROUTES['LAB']['Failure'], REVIEW['GEO']['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, peer and APK inputs.\n')
