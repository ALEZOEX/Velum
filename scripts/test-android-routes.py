#!/usr/bin/env python3
"""Check routing on a fresh isolated AOSP 34 VelumLab, with ports 18080, 18081 and 19080 free.

Use the local namespaces and AVD layout of test-android-prepare-ci.py:
python3 -IB scripts/test-android-routes.py --disposable --apk app-debug.apk --ndk "$NDK"
Add --geo-dir /absolute/cache for the pinned geoip:ru and geosite:epicgames
SHA256.json files. Use --import-geo-ui to install both via DocumentsUI on an
English AVD. Alternatively, add --game-geosite riot xbox playstation to exercise extra
pinned lists from the same directory. GeoIP probes use numeric TUN destinations
in the isolated lab only.
IPv4 direct is required. IPv6 direct is reported separately when the AVD
has no working fec0::2 alias to host ::1 before the VPN starts. Add
--require-ipv6-direct on a dual-stack lab to make that an explicit failure.
Discard the AVD on any exit. No existing profile or external resolver is used.
"""
import argparse
from contextlib import contextmanager, ExitStack
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import runpy
import secrets
import signal
import socket
import socketserver
import struct
import subprocess
import tempfile
import threading

HERE = Path(__file__).resolve().parent
PREP = runpy.run_path(str(HERE / 'test-android-prepare-ci.py'))
LAB = PREP['LAB']
shell, require = LAB['shell'], LAB['require']
CLIENT = '/data/local/tmp/velum-routes-' + secrets.token_hex(12)
ALIASES = {'10.0.2.2': '127.0.0.1', 'fec0::2': '::1'}
RULES = [
    {'type': 'domainExact', 'value': 'route.test', 'action': 'proxy'},
    {'type': 'domain', 'value': 'route.test', 'action': 'block'},
    {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
    {'type': 'cidr', 'value': '198.51.100.8/30', 'action': 'block'},
    {'type': 'cidr', 'value': '2001:db8::10/127', 'action': 'block'},
    {'type': 'port', 'value': '18081', 'action': 'block'},
    *({'type': 'ip', 'value': address, 'action': 'direct'} for address in ALIASES),
]

# Current source bytes from daemon/geodata/catalog.go, never a user manifest.
GEO = {
    'geoip:ru': ('96acc395e0631067ffc3e4a98b64698f3fc32388afb18066bcbb21eec51f1536', 732437),
    'geosite:epicgames': ('ad5cd738e35870e0badd74c19d663c8038bf5fe8e5d9bef0cc93558c273fb5e6', 1089),
}


GAME_GEOSITES = {'riot': 'riotgames.com', 'xbox': 'xbox.com', 'playstation': 'playstation.com'}
GAME_FILES = {
    'riot': ('c6c7155702db3a8a64c169c459a9c2b46865d7ed3be28276f113f1c58e07dc0c', 1540),
    'xbox': ('4a5b2f48326453474c8599afd434b0ae8825250bc8bd0490754c6b27164c444e', 1166),
    'playstation': ('a615b3ce1a8ea92b2e02c15d6bf053bf88eb7993b3c885bdcfc9005c81fd5e2f', 232),
}


def game_hosts(game):
    domain = GAME_GEOSITES[game]
    return f'fake{domain}', f'cdn.{domain}', f'allow.{domain}'


def enable_games(peer, games):
    # Use distinct documentation addresses after the existing Epic fixtures.
    names = (name for game in games for name in game_hosts(game))
    for number, name in enumerate(names, 20):
        addresses = (f'198.51.100.{number}', f'2001:db8::{number}')
        peer['DOMAINS'][name] = addresses
        peer['TARGETS'].update((name, *addresses))


def geo_files(directory, games=()):
    require(directory.is_absolute() and directory.is_dir(), 'Expected an absolute local geo cache')
    files = {}
    entries = GEO | {f'geosite:{game}': GAME_FILES[game] for game in games}
    for name, (digest, size) in entries.items():
        path = directory / (digest + '.json')
        try:
            require(path.is_file(), 'Missing or unsafe fixture for ' + name)
            with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
                data = stream.read(size + 1)
        except OSError:
            raise LAB['Failure']('Unreadable or unsafe fixture for ' + name) from None
        require(len(data) == size and hashlib.sha256(data).hexdigest() == digest,
                'Wrong fixture for ' + name)
        files[path.name] = data
    return files


def install_geo(files):
    shell("run-as app.velum sh -c 'umask 077; mkdir -p no_backup && mkdir no_backup/geo'")
    for filename, data in files.items():
        path = 'no_backup/geo/' + filename
        shell(f"run-as app.velum sh -c 'umask 077; cat >{path}'", data=data)
        require(shell(f'run-as app.velum cat {path}') == data, 'Incomplete Android geo cache')


def import_geo_ui(picker, files):
    catalog = picker['CATALOG']
    pins = {name: digest for name, (digest, _) in GEO.items()}
    active = catalog['catalog_pins']()
    require(pins == picker['PINS'] and all(active.get(k) == v for k, v in pins.items()),
            'Stale Geo fixtures')
    ru, epic = pins['geoip:ru'], pins['geosite:epicgames']
    picker['UPGRADE']['guard'](installed=True)
    catalog['open_catalog']()
    picker['check_store']({})
    picker['import_file']('geoip:ru', 'GeoIP · ru', files[ru + '.json'], cancel_first=True)
    picker['check_store']({ru: files[ru + '.json']})
    picker['import_file']('epicgames', 'GeoSite · epicgames', files[epic + '.json'])
    picker['UPGRADE']['guard'](installed=True)
    # Reload the synthetic profile from disk on the first traffic phase.
    shell('am force-stop --user 0 app.velum')
    picker['check_store']({ru: files[ru + '.json'], epic: files[epic + '.json']})


# Keep errno and EOF separate from timeouts and adb failures. The client runs
# as the unprivileged shell UID. Only the Python driver chooses destinations.
SOURCE = r"""
#include <errno.h>
#include <netdb.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

static int rejected(int tcp) {
    if (!tcp || (errno != ECONNRESET && errno != ECONNREFUSED)) return 1;
    return puts("RESET") < 0;
}

int main(int argc, char **argv) {
    if (argc != 5) return 1;
    alarm(9);
    signal(SIGPIPE, SIG_IGN);
    int preflight = !strcmp(argv[1], "PREFLIGHT");
    int tcp = preflight || !strcmp(argv[1], "TCP");
    struct addrinfo hints = {.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV,
                             .ai_socktype = tcp ? SOCK_STREAM : SOCK_DGRAM};
    struct addrinfo *addr;
    unsigned char data[4096];
    size_t len = strtoul(argv[4], NULL, 10);
    if (!len || len > sizeof(data) || fread(data, 1, len, stdin) != len ||
        getaddrinfo(argv[2], argv[3], &hints, &addr)) return 1;
    int fd = socket(addr->ai_family, hints.ai_socktype, 0);
    if (fd < 0) return 1;
    struct timeval limit = {.tv_sec = 3};
    if (preflight && setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, sizeof(limit))) return 1;
    if (connect(fd, addr->ai_addr, addr->ai_addrlen)) {
        if (preflight && (errno == ENETUNREACH || errno == EHOSTUNREACH ||
                          errno == ECONNREFUSED || errno == EINPROGRESS || errno == ETIMEDOUT))
            return puts("UNREACHABLE") < 0;
        return rejected(tcp);
    }
    ssize_t sent = send(fd, data, len, 0);
    if (sent < 0) return rejected(tcp);
    if ((size_t)sent != len) return 1;
    size_t total = 0;
    do {
        ssize_t n = recv(fd, data + total, sizeof(data) - total, 0);
        if (n < 0) return total ? 1 : rejected(tcp);
        if (!n) break;
        total += n;
        if (total == sizeof(data)) return 1;
    } while (tcp);
    if (tcp && !total) return puts("EOF") < 0;
    if (!total || puts("DATA") < 0) return 1;
    return fwrite(data, 1, total, stdout) != total;
}
"""


def exchange(protocol, address, port, data):
    return shell(f'{CLIENT} {protocol} {address} {port} {len(data)}', data=data, timeout=14)


class DirectHandler(socketserver.StreamRequestHandler):
    timeout = 5

    def handle(self):
        if self.client_address[0] != self.server.server_address[0] or not self.server.isolated():
            return
        self.server.accepted.set()
        try:
            data = self.rfile.readline(34)
            if len(data) == 33 and data.endswith(b'\n'):
                self.wfile.write(self.server.marker + data)
        except OSError:
            return


class DirectServer(socketserver.TCPServer):
    allow_reuse_address = True


class IPv6Server(DirectServer):
    address_family = socket.AF_INET6


@contextmanager
def direct_sink(address, isolated, port=18080):
    require(isolated(), 'Direct sink requires an isolated loopback')
    server_type = IPv6Server if ':' in address else DirectServer
    with server_type((ALIASES[address], port), DirectHandler) as server:
        server.accepted = threading.Event()
        server.isolated = isolated
        server.marker = secrets.token_hex(16).encode() + b':'
        thread = threading.Thread(target=server.serve_forever, args=(0.1,))
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join()


def direct_probe(snapshot, address, marker, *, preflight=False, port=18080):
    data = secrets.token_hex(16).encode() + b'\n'
    before = snapshot()
    raw = exchange('PREFLIGHT' if preflight else 'TCP', address, port, data)
    require(before == snapshot(), 'Unexpected SOCKS traffic during direct probe to ' + address)
    if preflight and port == 18080 and address == 'fec0::2' and raw == b'UNREACHABLE\n':
        print('UNVERIFIED direct IPv6: no TCP path to fec0::2 before VPN', flush=True)
        return False
    if raw != b'DATA\n' + marker + data:
        # Report only client outcomes. A mismatched response may be arbitrary
        # binary data and must not go into the shared CI log.
        outcome = {b'UNREACHABLE\n': 'unreachable', b'EOF\n': 'EOF',
                   b'RESET\n': 'reset'}.get(raw, 'wrong payload')
        phase = 'before VPN' if preflight else 'during VPN'
        raise LAB['Failure'](f'Missing direct sink response from {address} port {port} {phase}: {outcome}')
    print('PASS TCP', address, port, 'before VPN' if preflight else 'direct', flush=True)
    return True


def dns_query(name, kind):
    labels = b''.join(bytes([len(label)]) + label.encode('ascii') for label in name.split('.'))
    return (secrets.token_bytes(2) + struct.pack('!5H', 0x0100, 1, 0, 0, 0)
            + labels + b'\0' + struct.pack('!HH', kind, 1))


def check_dns(query, raw, address):
    require(raw.startswith(b'DATA\n') and len(raw) >= 5 + len(query), 'Missing DNS response')
    reply = raw[5:]
    flags, questions, answers, authority, extra = struct.unpack_from('!5H', reply, 2)
    require(reply[:2] == query[:2] and reply[12:len(query)] == query[12:]
            and flags & 0xfa0f == (0x8005 if address is None else 0x8000)
            and (questions, answers, authority, extra) == (1, int(address is not None), 0, 0),
            'Wrong DNS transaction, question, status or record counts')
    record = reply[len(query):]
    if address is None:
        require(not record, 'Unexpected data after DNS REFUSED')
        return
    owner = b'\xc0\x0c' if record.startswith(b'\xc0\x0c') else query[12:-4]
    packed = ipaddress.ip_address(address).packed
    require(record.startswith(owner + query[-4:])
            and record[len(owner)+8:] == struct.pack('!H', len(packed)) + packed,
            'Wrong DNS owner, type or address')


def witness(snapshot, keys, blocked, operation):
    before = snapshot()
    try:
        operation()
    except (LAB['Failure'], subprocess.TimeoutExpired) as error:
        # A timeout before the SOCKS fixture saw the request is different
        # from a missing response. Never include the adb command or payload.
        delta = snapshot() - before
        matched = sum(delta[key] for key in keys)
        kind = next(iter(keys))[0]
        reason = 'adb timeout' if isinstance(error, subprocess.TimeoutExpired) else str(error)
        raise LAB['Failure'](
            f'{kind} probe failed (peer hits={matched}, other={delta.total() - matched}): {reason}'
        ) from None
    delta = snapshot() - before
    require((not delta if blocked else len(delta) == 1 and set(delta) <= keys),
            'Unexpected peer counters for ' + str(sorted(keys)))


def traffic(snapshot, domains, rules, sinks, geo=(), games=()):
    def dns(name, index, *, deny=False):
        blocked = rules and deny
        query = dns_query(name, (1, 28)[index])
        expected = None if blocked else domains[name][index]
        key = (('A', 'AAAA')[index], name)
        witness(snapshot, {key}, blocked, lambda: check_dns(
            query, exchange('UDP', '172.28.0.2', 53, query), expected))
        print('PASS DNS', *key, expected or 'REFUSED', flush=True)

    def echo(address, *, port=18080, host=None, protocol='TCP', deny=False):
        blocked = rules and deny
        nonce = secrets.token_hex(16)
        data = (f'GET /{nonce} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n'
                if host else nonce + '\n').encode()
        keys = {(protocol, address, port)}
        if host:
            keys.add((protocol, host, port))

        def probe():
            raw = exchange(protocol, address, port, data)
            require(raw in (b'RESET\n', b'EOF\n') if blocked else raw == b'DATA\n' + data,
                    f'Unexpected {protocol} result for {host or address} port {port}')

        witness(snapshot, keys, blocked, probe)
        print('PASS', protocol, address, port, host or '', 'block' if blocked else 'proxy', flush=True)

    for index, target in enumerate((LAB['IPV4'], LAB['IPV6'])):
        for name in ('route.test', 'sub.route.test', 'other.test'):
            dns(name, index, deny=name == 'sub.route.test')
        outside = domains['other.test'][index]
        echo(outside)
        echo(target, deny=True)
        # Exact proxy must beat both the suffix and the blocked IP range.
        # Subdomain must be rejected even on an otherwise reachable address.
        echo(target, host='route.test')
        echo(outside, host='sub.route.test', deny=True)
        echo(outside, port=18081, deny=True)
        # UDP proxy must win over the same CIDR that rejected TCP.
        echo(target, protocol='UDP')
        alias = tuple(ALIASES)[index]
        # The earlier port block must still win for a direct destination.
        echo(alias, port=18081, deny=True)
        if not rules:
            echo(alias)
        elif alias in sinks:
            direct_probe(snapshot, alias, sinks[alias])
        echo(outside)
        if geo:
            # Numeric destinations are confined to the guest TUN and the
            # loopback-only lab even if the routing policy is broken.
            match, miss = geo[index]
            for address in (miss, match, miss):
                PREP['PEER']['isolation']()
                require(len(LAB['tunnels']()) == 1, 'Expected one VPN tunnel for GeoIP')
                echo(address, deny=address == match)
            # Hold address and port constant across HTTP Host matches and
            # misses. The SOCKS echo must work both before and after denies.
            control = 'fakeepicgames.com'
            dns(control, index)
            echo(outside, host=control)
            for name in ('store.epicgames.com', 'epicgames-download1.akamaized.net'):
                dns(name, index, deny=True)
                echo(outside, host=name, deny=True)
                echo(outside, host=control)
            for game in games:
                control, match, exception = game_hosts(game)
                # The exact proxy exception must win over the GeoSite block.
                for name in (control, match, exception):
                    dns(name, index, deny=name == match)
                    echo(outside, host=name, deny=name == match)


def profile(rules, geo=False, games=()):
    data = json.loads(LAB['profiles'](None)[0])
    data['profiles'] = data['profiles'][:1]
    data['settings'].update(routeMode='rules' if rules else 'global', rules=RULES.copy() if rules else [])
    if rules and geo:
        for name in GEO:
            kind, value = name.split(':')
            data['settings']['rules'].append({'type': kind, 'value': value, 'action': 'block'})
        for game in games:
            _, _, exception = game_hosts(game)
            data['settings']['rules'].extend([
                {'type': 'domainExact', 'value': exception, 'action': 'proxy'},
                {'type': 'geosite', 'value': game, 'action': 'block'},
            ])
    return data


def connection():
    names = LAB['tunnels']()
    network = LAB['uplinks']().get('VPN')
    require(len(names) == 1 and network, 'Expected one active VPN')
    name = names[0].decode()
    return (network, name), LAB['counters']()[name]


def phase(snapshot, domains, rules, sinks, geo=(), games=()):
    data = profile(rules, geo, games)
    shell("run-as app.velum sh -c 'umask 077; mkdir -p no_backup && cat >no_backup/profiles.json'",
          data=json.dumps(data).encode())
    shell(PREP['START'])
    LAB['tap'](LAB['wait_ui']('Подключить VPN', 'VelumLab', timeout=90))
    if not rules:
        ui, confirm = PREP['system_ui'], PREP['confirm']
        confirm(ui('com.android.vpndialogs', 'Connection request', 'CANCEL',
                   resource='android:id/button1'), 'OK')
        confirm(ui('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                   resource=':id/permission_allow_button'), 'Allow')
    LAB['active']('VelumLab')
    session = json.loads(shell('run-as app.velum cat no_backup/vpn-session.json'))
    require(session['uri'] == data['profiles'][0]['uri'] and session['exclusions'] == []
            and all(session['settings'].get(k) == v for k, v in data['settings'].items()),
            'Unexpected active routing settings')
    identity, initial = connection()
    traffic(snapshot, domains, rules, sinks, geo, games)
    current, final = connection()
    require(current == identity and all(a > b for a, b in zip(final, initial)),
            'VPN changed or TUN traffic did not advance in both directions')
    LAB['tap'](LAB['wait_ui']('Отключить VPN'))
    LAB['wait_ui']('VPN выключен', 'Подключить VPN')
    LAB['expect_tunnels'](0)
    shell('am force-stop --user 0 app.velum')


def run(args):
    require(args.disposable, 'Disposable AVD required')
    PREP['guard'](disposable_local=True)
    PREP['check_apk'](args.apk)
    peer = runpy.run_path(str(HERE / 'test-android-route-peer.py'))
    # route_peer only echoes allowlisted requests. It never dials a destination.
    peer['TARGETS'].update(ALIASES)
    games = tuple(dict.fromkeys(args.game_geosite))
    files = geo_files(args.geo_dir, games) if args.geo_dir is not None else {}
    geo = peer['enable_geo']() if files else ()
    enable_games(peer, games)
    adb = LAB['adb']
    with tempfile.TemporaryDirectory() as tmp, peer['route_peer']() as snapshot:
        client = Path(tmp) / 'probe'
        clang = args.ndk / 'toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android34-clang'
        subprocess.run([clang, '-std=c17', '-O2', '-Werror', '-Wall', '-Wextra',
                        '-x', 'c', '-', '-o', client], input=SOURCE.encode(), check=True, timeout=60)
        result = adb('install', '-t', str(args.apk.resolve(strict=True)), timeout=120)
        require(b'Success' in result.splitlines()
                and shell('pm list packages -3 -u').splitlines() == [b'package:app.velum'],
                'Could not confirm fresh Velum installation')
        try:
            adb('push', str(client), CLIENT)
            shell(f'chmod 700 {CLIENT}')
            shell("input keyevent KEYCODE_WAKEUP && wm dismiss-keyguard")
            if args.import_geo_ui:
                picker = runpy.run_path(str(HERE / 'test-android-geo-import.py'))
                try:
                    import_geo_ui(picker, files)
                except picker['LAB']['Failure'] as error:
                    raise LAB['Failure'](str(error)) from None
            elif files:
                install_geo(files)
            with ExitStack() as stack:
                sinks, blocked = {}, []
                for address in ALIASES:
                    isolated = peer['peer'].isolated
                    sink = stack.enter_context(direct_sink(address, isolated))
                    if direct_probe(snapshot, address, sink.marker, preflight=True):
                        sinks[address] = sink.marker
                        # A closed port could mimic a policy rejection. Verify
                        # reachability and fail on any subsequent direct accept.
                        deny = stack.enter_context(direct_sink(address, isolated, 18081))
                        direct_probe(snapshot, address, deny.marker, preflight=True, port=18081)
                        deny.accepted.clear()
                        blocked.append(deny)
                if args.require_ipv6_direct:
                    require('fec0::2' in sinks, 'This run requires a direct IPv6 control')
                for rules in (False, True):
                    phase(snapshot, peer['DOMAINS'], rules, sinks, geo=geo, games=games)
            require(not any(server.accepted.is_set() for server in blocked),
                    'Direct connection reached blocked port 18081')
        finally:
            LAB['emulator']()
            try:
                shell(f"rm -f {CLIENT} {LAB['UI_FILE']}")
            finally:
                require(b'Success' in adb('uninstall', 'app.velum', timeout=45).splitlines(),
                        'Uninstall not confirmed')
    print('PASS Android route controls and policy, direct TCP verified for', *sinks, flush=True)
    if 'fec0::2' not in sinks:
        print('UNVERIFIED direct IPv6 (missing pre-VPN path)', flush=True)


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--ndk', type=Path, required=True)
    parser.add_argument('--geo-dir', type=Path, help='absolute offline cache for GeoIP and GeoSite packet tests')
    parser.add_argument('--import-geo-ui', action='store_true',
                        help='import both default --geo-dir fixtures through Android DocumentsUI')
    parser.add_argument('--game-geosite', nargs='+', choices=GAME_GEOSITES, default=(),
                        help='extra GeoSite lists from --geo-dir for DNS and HTTP Host probes')
    parser.add_argument('--require-ipv6-direct', action='store_true',
                        help='fail if the pre-VPN IPv6 control fails to reach the isolated TCP sink')
    args = parser.parse_args(argv)
    if args.import_geo_ui and (not args.geo_dir or args.game_geosite):
        parser.error('--import-geo-ui requires --geo-dir and excludes --game-geosite')
    if args.game_geosite and not args.geo_dir:
        parser.error('--game-geosite requires --geo-dir')
    return args


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, LAB['interrupt'])
    try:
        run(parse_args())
    except (LAB['Failure'], PREP['PEER']['Failure']) as error:
        raise SystemExit(str(error)) from None
