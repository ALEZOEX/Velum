#!/usr/bin/env python3
"""Exercise ordinary HTTPS discovery and an added XHTTP server before and after refresh.

Use a fresh isolated English AOSP 34 x86_64 VelumLab and lab_subscription
debug APK as in test-android-subscription-https.py. In the same private
loopback namespace start test-android-xhttp.py --profiles "$PROFILES"
--observe-sni --observe-routes with a new file. No Geo catalog or RU route.

python3 -IB scripts/test-android-expanded-live.py --disposable \
    --apk lab.apk --ndk "$NDK" --xhttp "$PROFILES"
Discard the AVD, lab APK and peer on every exit.
"""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import runpy
from urllib.parse import parse_qs, urlsplit


HERE = Path(__file__).resolve().parent
EXPANDED = runpy.run_path(str(HERE / 'test-android-expanded-xray.py'))
TRAFFIC = runpy.run_path(str(HERE / 'test-android-provider-traffic.py'))
LAB, PEER, PREP, GAMES, NAME = (TRAFFIC[k] for k in ('LAB', 'PEER', 'PREP', 'GAMES', 'NAME'))
HTTPS, FULL, COUNT, AUTO = (EXPANDED[k] for k in ('HTTPS', 'FULL', 'COUNT', 'AUTO'))
require, shell, tap, ui = LAB['require'], LAB['shell'], LAB['tap'], LAB['wait_ui']
ROUTES = PEER['VPN']['ROUTES']
INDEX = 189  # partner-190, zero-based position in the standalone list
GROUP = 'VelumLab | Авто'


def responses(data):
    short, full, _ = EXPANDED['responses']()
    auto, *rows = json.loads(full[1])
    auto['remarks'] = GROUP
    live, = json.loads(data)
    proxy, = live['outbounds']
    candidate = auto['outbounds'][INDEX]
    require(candidate['tag'] == 'partner-190', 'Expected a late partner candidate')
    auto['outbounds'][INDEX] = dict(proxy, tag=candidate['tag'])
    rows[INDEX]['remarks'] = live['remarks']
    rows[INDEX]['outbounds'][0] = proxy

    def encode(order):
        body = json.dumps([auto, *order], ensure_ascii=False, indent=2).encode()
        require(1024 * 1024 < len(body) <= 8 * 1024 * 1024, 'Expected a large Xray response')
        return 200, body, None

    return short, encode(rows), encode(reversed(rows))


def stored():
    return json.loads(shell('run-as app.velum cat no_backup/profiles.json'))


def single(state):
    # The existing live subscription and session checks take a one-row store.
    return dict(state, selected=0, profiles=[state['profiles'][state['selected']]])


def discovered(state, short):
    rows = state['profiles']
    sub, = state['subscriptions']
    require(state['version'] == 2 and type(state['selected']) is int and state['selected'] == 0
            and len(rows) == COUNT and len({row['id'] for row in rows if row['id']}) == COUNT
            and sub['title'] == HTTPS['TITLE'] and sub['lastUpdated']
            and sub['userAgent'] == HTTPS['DEFAULT_AGENT']
            and all(row['subscriptionId'] == sub['id'] for row in rows),
            'Wrong initial selection, identities or source')
    fields = FULL['link_fields']
    links = base64.b64decode(short[1], validate=True).decode().splitlines()
    require([fields(row['uri']) for row in rows[:4]] == list(map(fields, links)),
            'Discovery changed the first four profiles')
    for i, row in enumerate(rows):
        if i != INDEX:
            uri = urlsplit(row['uri'])
            require(uri.netloc == urlsplit(links[0]).netloc
                    and parse_qs(uri.query).get('sni') == [f'front{i+1}.invalid'],
                    'Unexpected address or SNI outside the live row')
    TRAFFIC['LAB_TEST']['verify_store'](single(dict(state, selected=INDEX)))
    members = {hashlib.sha256(row['uri'].split('#', 1)[0].encode()).hexdigest()
               for row in rows[:AUTO]}
    require(len(sub['autoTransports']) == len(members) == AUTO
            and set(sub['autoTransports']) == members, 'Wrong provider Auto membership')
    require(sub.get('autoTitle') == GROUP, 'Lost provider Auto label')


def probe(peer, previous, expected):
    identity, before = ROUTES['connection']()
    state = stored()
    require(state['selected'] == expected['selected'] and state['profiles'] == expected['profiles']
            and state['subscriptions'] == expected['subscriptions'], 'Changed selection during VPN')
    TRAFFIC['check_session'](single(state))
    peer.check_trace()
    for address in (LAB['IPV4'], LAB['IPV6']):
        LAB['http'](address, peer.nonce, xhttp=True)
        peer.expected += b'H'
        peer.check_trace()
    for kind, marker, address in zip((1, 28), (b'4', b'6'),
                                     PEER['VPN']['PEER']['DOMAINS']['other.test'], strict=True):
        query = ROUTES['dns_query']('other.test', kind)
        raw = ROUTES['exchange']('UDP', '172.28.0.2', 53, query)
        ROUTES['check_dns'](query, raw, address)
        peer.expected += marker
        peer.check_trace()
    current, after = ROUTES['connection']()
    require(LAB['sni_count'](peer.sni) > previous, 'Missing fresh localhost SNI')
    require(identity == current and all(a > b for a, b in zip(after, before, strict=True)),
            'VPN changed or missing bidirectional TUN traffic')


def exercise(server, short, reordered, peer):
    server.RequestHandlerClass = FULL['AutomaticProvider']
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    HTTPS['import_url']()
    FULL['consumed'](server)
    initial = stored()
    discovered(initial, short)
    EXPANDED['screen'](GROUP, 'Разовый выбор в группе Auto провайдера')
    print('PASS expanded discovery, named provider Auto on Home. Opening server picker', flush=True)
    tap(ui(HTTPS['FIRST'], 'Подключить VPN', unique=True))
    ui('Выбор сервера')
    EXPANDED['screen'](GROUP, 'Профилей 191 · VelumLab')
    print('PASS opened picker through the selected server. Searching by SNI', flush=True)
    control = FULL['control']
    tap(control())
    require(control().get('focused') == 'true', 'Server search has no focus')
    shell('input text localhost && input keyevent ENTER')
    ui(f'Профилей 1 из {COUNT}')
    tap(control(NAME, 'SNI · localhost', 'VLESS · XHTTP · REALITY'))
    ui(NAME, 'Подключить VPN', unique=True)
    selected = dict(initial, selected=INDEX)
    require(stored() == selected, 'SNI search selected the wrong profile')
    print('PASS partner selection. Configuring DNS and starting VPN', flush=True)
    PEER['VPN']['exercise_imported'](LAB['sni_count'](peer.sni),
                                     lambda previous: probe(peer, previous, selected))
    print('PASS ordinary HTTPS 4 to 193, partner-190, XHTTP SNI, HTTP v4/v6 and DNS A/AAAA', flush=True)
    saved = selected['profiles'], selected['subscriptions'][0]
    updated = EXPANDED['refresh'](server, reordered, saved, current=NAME, selected=INDEX)
    print('PASS reordered refresh. Restarting app for second VPN probe', flush=True)
    TRAFFIC['restart']()
    require(stored() == updated, 'Restart changed refreshed profiles or selection')
    previous = LAB['sni_count'](peer.sni)
    tap(ui('Подключить VPN', NAME, unique=True))
    LAB['active'](NAME)
    try:
        probe(peer, previous, updated)
    finally:
        tap(ui('Отключить VPN', NAME, unique=True))
        ui('VPN выключен', 'Подключить VPN')
        LAB['expect_tunnels'](0)
        EXPANDED['UPGRADE']['guard'](installed=True)
    peer.check_trace()
    LAB['sni_count'](peer.sni)
    FULL['consumed'](server)


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=not args.hosted)
    data, nonce = PEER['fixture'](args.xhttp, full_xray=True)
    peer = PEER['Handoff'](args.xhttp, nonce)
    LAB['sni_count'](peer.sni)
    short, full, reordered = responses(data)
    HTTPS['install_lab'](args)
    with GAMES['guest_probe'](args.ndk), \
            HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[short, full]) as server:
        exercise(server, short, reordered, peer)
    print('PASS reordered refresh and restart, retained partner, fresh XHTTP SNI, HTTP v4/v6 and DNS A/AAAA')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--hosted', action='store_true', help='Require the hosted Velum dispatch job')
    for option in ('--apk', '--ndk', '--xhttp'):
        parser.add_argument(option, type=Path, required=True)
    try:
        run(parser.parse_args())
    except (LAB['Failure'], EXPANDED['LAB']['Failure'], ROUTES['LAB']['Failure'],
            PREP['LAB']['Failure'], PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure'],
            GAMES['LAB']['Failure'], GAMES['ROUTES']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except Exception as error:
        # Never dump a URI, probe payload or untrusted parser exception.
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, peer and APK inputs.\n')
