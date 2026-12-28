#!/usr/bin/env python3
"""Verify an imported Xray JSON server on the signed Android release.

Use the isolated AOSP 34 lab from test-android-signed-vpn.py. In the same
private network namespace run test-android-xhttp.py --observe-sni with a
fresh --profiles path. Pass that exact file here as --xhttp. The fixture
accepts only synthetic destinations and supplies disposable credentials.
Only the candidate APK is installed. Discard the lab on every exit.
"""
import json
from pathlib import Path
import re
import runpy
import subprocess
import time
from urllib.parse import parse_qs, urlsplit
import zipfile
import zlib


PROBE = runpy.run_path(str(Path(__file__).with_name('test-android-signed-geo-traffic.py')))
VPN = PROBE['VPN']
LAB, SIGNED, PREP = VPN['LAB'], VPN['SIGNED'], VPN['PREP']
require = LAB['require']


def fixture(path, *, full_xray=False):
    require(not path.is_symlink() and path.is_file() and path.stat().st_size <= 4096,
            'Expected the disposable XHTTP fixture')
    # Validate the address, port, path, SNI, key shape and nonce before any
    # synthetic input is put into the disposable device's Downloads folder.
    uri, nonce = LAB['xhttp_fixture'](path)
    endpoint = urlsplit(uri)
    query = parse_qs(endpoint.query, strict_parsing=True)
    outbound = {
        'protocol': 'vless', 'tag': 'proxy',
        'settings': {'vnext': [{
            'address': endpoint.hostname, 'port': endpoint.port,
            'users': [{'id': endpoint.username, 'encryption': 'none'}],
        }]},
        'streamSettings': {
            'network': 'xhttp', 'security': 'reality',
            'realitySettings': {
                'serverName': query['sni'][0], 'fingerprint': query['fp'][0],
                'publicKey': query['pbk'][0], 'shortId': query['sid'][0],
            },
            'xhttpSettings': {'path': query['path'][0], 'mode': query['mode'][0]},
        },
    }
    # Files use the ordinary importer. These extensions are deliberately
    # restricted to the separate, explicitly selected HTTPS Xray format.
    if full_xray:
        outbound['settings']['packetEncoding'] = 'xudp'
        stream = outbound['streamSettings']
        stream['sockopt'] = {'tcpKeepAliveIdle': 30, 'tcpKeepAliveInterval': 15}
        stream['xhttpSettings']['extra'] = {'xPaddingBytes': '100-1000', 'xmux': {
            'hKeepAlivePeriod': 25, 'hMaxReusableSecs': '3600-7200', 'maxConnections': 4,
        }}
    data = json.dumps([{'remarks': VPN['NAME'], 'outbounds': [outbound]}]).encode()
    return data, nonce


def check_traffic(witness, nonce, *, routes=None, **import_options):
    def traffic(before):
        for address in (LAB['IPV4'], LAB['IPV6']):
            LAB['http'](address, nonce, xhttp=True)
        if routes is not None:
            routes()
        require(LAB['sni_count'](witness) > before,
                'No new ClientHello with the expected XHTTP SNI')

    # Ignore server startup probes. A fresh request challenge and the
    # bidirectional TUN counters also have to pass on this connection.
    exercise = VPN['exercise'] if import_options else VPN['exercise_imported']
    exercise(LAB['sni_count'](witness), traffic, **import_options)


def check_home_timer():
    # Keep the active controls visible for the following handoff. Require two
    # readings from the same running Home state without tapping or scrolling.
    previous = None
    for nodes in VPN['SUB']['app_screens'](timeout=30):
        labels = [LAB['label'](node) for node in nodes]
        if any(labels.count(label) != 1 for label in ('Отключить VPN', 'Туннель запущен', VPN['NAME'])):
            continue
        lines = [line for node in nodes for line in VPN['SUB']['label_lines'](node)
                 if line.startswith('Время сеанса ')]
        if not lines:
            continue
        require(len(lines) == 1 and 'Подключить VPN' not in labels, 'Ambiguous active Home state')
        match = re.fullmatch(r'Время сеанса ([0-9]{2,}):([0-5][0-9]):([0-5][0-9])', lines[0])
        require(match, 'Invalid Home session time')
        hours, minutes, seconds = map(int, match.groups())
        elapsed = hours * 3600 + minutes * 60 + seconds
        if previous is not None:
            require(elapsed >= previous, 'Home session timer moved backwards')
            if elapsed > previous:
                print('PASS active Home session timer advanced', flush=True)
                return
        previous = elapsed
    raise LAB['Failure']('No advancing Home session timer')


class Handoff:
    def __init__(self, path, nonce, *, check_timer=False):
        self.check_timer = check_timer
        self.trace = path.with_name(path.name + '.routes')
        self.sni = path.with_name(path.name + '.sni')
        self.expected = b''
        self.nonce = nonce
        self.check_trace()

    def check_trace(self):
        require(self.trace.is_file() and not self.trace.is_symlink(),
                'Start a fresh isolated XHTTP fixture with --observe-routes')
        with self.trace.open('rb') as stream:
            require(stream.read(len(self.expected) + 1) == self.expected,
                    f'Missing, stale or unexpected XHTTP HTTP/DNS request at offset {len(self.expected)}')

    def check_session(self):
        links = LAB['uplinks']()
        require(links.get('VPN') == self.network and LAB['tunnels']() == [self.tun]
                and LAB['shell']('pidof app.velum').strip() == self.pid,
                'VPN, TUN or Velum process changed during handoff')
        return links

    def wait_link(self, transport):
        deadline = time.monotonic() + 35
        while time.monotonic() < deadline:
            links = self.check_session()
            if transport is None:
                if not {'WIFI', 'MOBILE'}.intersection(links) and links.get('under') == '[]':
                    return links
            elif (transport in links and links.get('under') == '[' + links[transport] + ']'
                  and (transport != 'MOBILE' or 'WIFI' not in links)):
                return links
            time.sleep(.5)
        raise LAB['Failure']('No VPN transition to ' + (transport or 'offline'))

    def request(self, interface, marker, operation):
        self.check_trace()
        before = LAB['counters']()
        operation()
        self.expected += marker
        self.check_trace()
        after = LAB['counters']()
        for name in (self.tun.decode('ascii'), interface):
            require(all(a > b for a, b in zip(after[name], before[name], strict=True)),
                    'No bidirectional traffic for individual XHTTP request on ' + name)

    def probe(self, transport, previous):
        interface = {'WIFI': 'wlan0', 'MOBILE': 'eth0'}[transport]
        links = self.wait_link(transport)
        LAB['active'](VPN['NAME'])
        if transport == 'MOBILE':
            LAB['require_hspa']()
        for address in (LAB['IPV4'], LAB['IPV6']):
            self.request(interface, b'H', lambda: LAB['http'](address, self.nonce, xhttp=True))
        routes = VPN['ROUTES']
        for kind, marker, address in zip((1, 28), (b'4', b'6'), VPN['PEER']['DOMAINS']['other.test'],
                                         strict=True):
            query = routes['dns_query']('other.test', kind)
            self.request(interface, marker, lambda: routes['check_dns'](
                query, routes['exchange']('UDP', '172.28.0.2', 53, query), address))
        LAB['expect_xhttp_active'](self.uid, self.baseline, interface=interface)
        current = self.check_session()
        require(current.get('under') == links['under'] and current.get(transport) == links[transport]
                and (transport != 'MOBILE' or 'WIFI' not in current),
                'Android uplink changed during XHTTP traffic')
        require(LAB['sni_count'](self.sni) > previous, 'No fresh XHTTP ClientHello on ' + transport)
        print('PASS signed XHTTP Reality SNI, TCP IPv4/IPv6 and DNS A/AAAA on', transport, flush=True)

    def outage(self):
        LAB['emulator']()
        try:
            LAB['shell']('svc data disable')
            try:
                LAB['shell']('svc wifi disable')
                self.wait_link(None)
                LAB['wait_ui']('Повторное подключение…', 'Отключить VPN')
                LAB['expect_xhttp_idle'](self.uid, self.baseline)
                previous = LAB['sni_count'](self.sni)
                for address in (LAB['IPV4'], LAB['IPV6']):
                    LAB['http'](address, offline_tun=True, xhttp=True)
                    require(self.check_session().get('under') == '[]', 'Unexpected underlying network')
                    self.check_trace()
                require(LAB['sni_count'](self.sni) == previous, 'XHTTP handshake while offline')
            finally:
                LAB['emulator']()
                LAB['shell']('svc wifi enable')
            self.probe('WIFI', previous)
        finally:
            LAB['emulator']()
            LAB['shell']('svc data enable')

    def session(self):
        self.pid = LAB['shell']('pidof app.velum').strip()
        require(self.pid.isdigit(), 'Expected one running Velum process')
        self.network = LAB['uplinks']()['VPN']
        self.tun, = LAB['tunnels']()

    def cycle(self, previous):
        self.session()
        if self.check_timer:
            check_home_timer()
            self.check_session()
        self.probe('WIFI', previous)
        require('MOBILE' in self.check_session(), 'Expected active cellular data before handoff')
        LAB['require_hspa']()
        previous = LAB['sni_count'](self.sni)
        LAB['emulator']()
        try:
            LAB['shell']('svc wifi disable')
            self.probe('MOBILE', previous)
            previous = LAB['sni_count'](self.sni)
        finally:
            LAB['emulator']()
            LAB['shell']('svc wifi enable')
        self.probe('WIFI', previous)
        self.outage()

    def exercise(self, data):
        package = LAB['shell']('pm list packages -U app.velum').strip()
        match = re.fullmatch(rb'package:app\.velum uid:(1[0-9]{4})', package)
        require(match, 'Expected one installed Velum UID')
        self.uid = match[1]
        self.baseline = LAB['expect_xhttp_idle'](self.uid, required=True)
        VPN['exercise'](LAB['sni_count'](self.sni), self.cycle, data=data,
                        preview='JSON Xray · новых профилей — 1 из 1')
        LAB['expect_xhttp_idle'](self.uid, self.baseline)
        old = self.network
        previous = LAB['sni_count'](self.sni)
        LAB['tap'](LAB['wait_ui']('Подключить VPN', VPN['NAME'], unique=True))
        LAB['active'](VPN['NAME'])
        try:
            self.session()
            require(self.network != old, 'Expected a new VPN network after explicit reconnect')
            self.probe('WIFI', previous)
        finally:
            LAB['tap'](LAB['wait_ui']('Отключить VPN', VPN['NAME'], unique=True))
            LAB['wait_ui']('VPN выключен', 'Подключить VPN')
            LAB['expect_tunnels'](0)
            VPN['UPGRADE']['guard'](installed=True)
        LAB['expect_xhttp_idle'](self.uid, self.baseline)
        self.check_trace()
        LAB['sni_count'](self.sni)


def run(args):
    require(args.disposable, 'Requires --disposable')
    handoff = getattr(args, 'handoff', False)
    require(handoff == bool(getattr(args, 'ndk', None)), 'Supply --handoff and --ndk together')
    hosted = getattr(args, 'hosted', False)
    require(not hosted or getattr(args, 'official', False), '--hosted requires --official')
    links = PREP['guard'](disposable_local=not hosted)
    if handoff:
        require({'MOBILE', 'WIFI'} <= links.keys(), 'Prepare both uplinks before the signed handoff')
        LAB['require_hspa']()
    apk, code = SIGNED['candidate'](args)
    data, nonce = fixture(args.xhttp)
    witness = args.xhttp.with_name(args.xhttp.name + '.sni')
    LAB['sni_count'](witness)
    check_timer = code >= 19008 and getattr(args, 'preview', 0) >= 9
    scenario = Handoff(args.xhttp, nonce, check_timer=check_timer) if handoff else None
    VPN['UPGRADE']['install'](apk, code, replace=False)
    if scenario:
        with PROBE['guest_probe'](args.ndk):
            scenario.exercise(data)
        print(f'PASS signed versionCode={code} XHTTP handoff, offline, recovery and reconnect', flush=True)
        return
    check_traffic(witness, nonce, data=data, preview='JSON Xray · новых профилей — 1 из 1')
    print(f'PASS signed versionCode={code} Xray JSON, XHTTP Reality, SNI, '
          'dual-stack HTTP and disconnect', flush=True)


def xhttp_parser():
    parser = SIGNED['SIGNED']['signed_parser'](__doc__, allow_official=True)
    parser.add_argument('--hosted', action='store_true',
                        help='Require the hosted CI lab guard and --official.')
    parser.add_argument('--xhttp', required=True, type=Path)
    parser.add_argument('--handoff', action='store_true',
                        help='Require prepared HSPA, Wi-Fi, --observe-routes and --ndk')
    parser.add_argument('--ndk', type=Path)
    return parser


if __name__ == '__main__':
    parser = xhttp_parser()
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], VPN['ROUTES']['LAB']['Failure'],
            PREP['LAB']['Failure'], PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, peer and APK inputs.\n')
