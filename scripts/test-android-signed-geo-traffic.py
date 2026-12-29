#!/usr/bin/env python3
"""Exercise the five-game profile on a fresh isolated signed VelumLab.

Use the English AOSP 34 lab of test-android-signed-vpn.py. In that private
loopback-only network namespace also provision a synthetic RU destination
with "ip route add local 2.16.21.17/32 dev lo table local". Do not add an
interface address. Ports 18080 and 19080 must be free. Discard the AVD
and namespaces on exit. No forwarding or external name resolution.

python3 -IB scripts/test-android-signed-geo-traffic.py --disposable
--previous alpha5.apk --apk candidate.apk --ndk "$NDK" --catalog DIR
--bundle FILE [--preview [2]]. Supply trusted APKs, all public catalog
files and the matching geoexport bundle as in test-android-signed-geo.py.
For adjacent published previews in the hosted CI lab, supply --official
--hosted --preview N and use preview N-1 as --previous.
"""
from contextlib import contextmanager
import json
from pathlib import Path
import re
import runpy
import secrets
import socketserver
import subprocess
import tempfile
import threading
import zipfile
import zlib


HERE = Path(__file__).resolve().parent
VPN = runpy.run_path(str(HERE / 'test-android-signed-vpn.py'))
SIGNED, LAB, UPGRADE = VPN['SIGNED'], VPN['LAB'], VPN['UPGRADE']
ROUTES, PREP, PEER = VPN['ROUTES'], VPN['PREP'], VPN['PEER']
CATALOG, ROUTING = SIGNED['CATALOG'], SIGNED['ROUTING']
require, shell, ui, tap = VPN['require'], VPN['shell'], VPN['ui'], VPN['tap']
PROFILE = HERE.parent / 'docs/examples/routing/five-games-proxy-ru-direct.json'
RU, OUTSIDE = PEER['GEOIP'][0]
GAMES = ('store.epicgames.com', 'steamcommunity.com',
         *(ROUTES['game_hosts'](game)[1] for game in ('riot', 'xbox', 'playstation')))
CONTROL = 'fakeepicgames.com'
PORT = 18080


class DirectHandler(socketserver.StreamRequestHandler):
    timeout = 5

    def handle(self):
        if not PEER['peer'].isolated():
            return
        if self.server.accepted is not None:
            self.server.accepted.set()
        try:
            request = bytearray()
            while len(request) < 1024:
                line = self.rfile.readline(1024 - len(request))
                if not line:
                    return
                request.extend(line)
                if line == b'\r\n':
                    self.wfile.write(self.server.marker + request)
                    return
        except OSError:
            return


@contextmanager
def direct_sink(accepted=None, *, address=RU):
    PREP['PEER']['isolation']()
    routes = json.loads(subprocess.check_output(
        ['ip', '-j', 'route', 'get', address], timeout=5, stderr=subprocess.DEVNULL))
    require(len(routes) == 1 and routes[0].get('type') == 'local' and routes[0].get('dev') == 'lo',
            'Expected the synthetic RU local route on isolated lo')
    with ROUTES['DirectServer']((address, PORT), DirectHandler) as server:
        server.marker = secrets.token_hex(16).encode() + b':'
        server.accepted = accepted
        thread = threading.Thread(target=server.serve_forever, args=(0.1,))
        thread.start()
        try:
            yield server.marker
        finally:
            server.shutdown()
            thread.join()


def http(snapshot, address, host, marker=None, *, preflight=False):
    data = (f'GET /{secrets.token_hex(16)} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n').encode()
    keys = {('TCP', address, PORT), ('TCP', host, PORT)}

    mode = 'before VPN' if preflight else 'direct' if marker is not None else 'proxy'

    def probe():
        raw = ROUTES['exchange']('PREFLIGHT' if preflight else 'TCP', address, PORT, data)
        if raw != b'DATA\n' + (marker or b'') + data:
            # Never include arbitrary reply bytes in the CI log.
            outcome = {b'UNREACHABLE\n': 'unreachable', b'EOF\n': 'EOF',
                       b'RESET\n': 'reset'}.get(raw, 'wrong payload')
            raise LAB['Failure'](f'Wrong TCP witness for {host} ({mode}): {outcome}')

    # A direct response needs both the sink's secret prefix and zero SOCKS hits.
    ROUTES['witness'](snapshot, keys, marker is not None, probe)
    print('PASS TCP', address, host, mode, flush=True)


def traffic(snapshot, marker):
    PREP['PEER']['isolation']()
    identity, before = ROUTES['connection']()
    # Hold the destination fixed. Only the HTTP Host changes. DNS is last
    # so cached name mappings cannot explain the routing decisions.
    http(snapshot, OUTSIDE, OUTSIDE)
    http(snapshot, RU, RU, marker)
    for name in GAMES:
        http(snapshot, RU, name)
        http(snapshot, RU, CONTROL, marker)
    http(snapshot, OUTSIDE, OUTSIDE)
    for name in GAMES:
        for kind, qtype, expected in zip(('A', 'AAAA'), (1, 28), PEER['DOMAINS'][name], strict=True):
            query = ROUTES['dns_query'](name, qtype)
            ROUTES['witness'](snapshot, {(kind, name)}, False, lambda: ROUTES['check_dns'](
                query, ROUTES['exchange']('UDP', '172.28.0.2', 53, query), expected))
            print('PASS DNS', kind, name, 'proxy', flush=True)
    current, after = ROUTES['connection']()
    require(current == identity and all(a > b for a, b in zip(after, before, strict=True)),
            'VPN changed or TUN counters did not advance in both directions')


def import_geo(bundle, profile):
    CATALOG['open_catalog']()
    SIGNED['BUNDLE']['import_bundle'](bundle, cancel_first=False)
    ROUTING['restart_editor'](1)
    ROUTING['import_profile'](profile)
    tap(ROUTING['restart_editor'](2))
    example = json.loads(profile)
    name = example['name']
    tap(ui(name, 'Выбор профиля', 'Основной', unique=True))
    CATALOG['control']('Правил в работе — 6. Напрямую — 1. Проверьте правила до подключения.')
    tap(ui('Выбрать профиль', 'Разрешить прямой выход?', 'Отмена', unique=True))
    CATALOG['control'](name, 'Выбор профиля · 2')
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')


def exercise(snapshot, marker):
    name = VPN['NAME']
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    VPN['SUB']['import_file'](data=b'socks5://10.0.2.2:19080#VelumLab', first=name,
                              preview='Ссылки · новых профилей — 1 из 1')
    VPN['configure_dns']()
    UPGRADE['guard'](installed=True)
    tap(ui('Подключить VPN', name, unique=True))
    system, confirm = PREP['system_ui'], PREP['confirm']
    confirm(system('com.android.vpndialogs', 'Connection request', 'CANCEL',
                   resource='android:id/button1'), 'OK')
    confirm(system('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                   resource=':id/permission_allow_button'), 'Allow')
    LAB['active'](name)
    try:
        traffic(snapshot, marker)
    finally:
        tap(ui('Отключить VPN', name, unique=True))
        ui('VPN выключен', 'Подключить VPN')
        LAB['expect_tunnels'](0)
        UPGRADE['guard'](installed=True)


@contextmanager
def guest_probe(ndk):
    clang = ndk / 'toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android34-clang'
    with tempfile.TemporaryDirectory() as tmp:
        probe = Path(tmp) / 'probe'
        subprocess.run([clang, '-std=c17', '-O2', '-Werror', '-Wall', '-Wextra',
                        '-x', 'c', '-', '-o', probe], input=ROUTES['SOURCE'].encode(),
                       check=True, timeout=60)
        path = ROUTES['CLIENT']
        shell(f'umask 077; set -C; : > {path}')
        try:
            shell(f'cat >> {path} && chmod 700 {path}', data=probe.read_bytes())
            yield
        finally:
            LAB['isolation']()
            LAB['emulator']()
            shell(f'rm -f {path} && test ! -e {path}')


def guest_default_ready():
    links = PREP['guest_links']()  # Also rejects any VPN before installation.
    if not {'WIFI', 'MOBILE'}.intersection(links):
        return False
    # A connected local-only network need not carry the guest's default route.
    defaults = re.findall(rb'(?m)^[ \t]*Active default network: (\d+)[ \t\r]*$',
                          shell('dumpsys connectivity'))
    return len(defaults) == 1 and defaults[0].decode() in (links.get('WIFI'), links.get('MOBILE'))


def run(args):
    require(args.disposable, 'Requires --disposable')
    hosted = getattr(args, 'hosted', False)
    require(not hosted or getattr(args, 'official', False), '--hosted requires --official')
    PREP['guard'](disposable_local=not hosted)
    apk, code = SIGNED['candidate'](args)
    profile = SIGNED['verified_profile'](PROFILE)
    require(len(json.loads(profile)['rules']) == 6, 'Expected the five-game example')
    bundle = SIGNED['verified_bundle'](args.bundle, args.catalog)
    PEER['enable_geo']()
    for name in GAMES:
        PEER['DOMAINS'][name] = (RU, '2001:db8::17')
        PEER['TARGETS'].add(name)
    with direct_sink() as marker, PEER['route_peer']() as snapshot, guest_probe(args.ndk):
        if hosted:
            # sys.boot_completed can precede connectivity on a fresh AVD.
            PREP['LOCK']['wait_until'](guest_default_ready, 60, 'Missing default guest network before TCP')
        http(snapshot, RU, RU, marker, preflight=True)
        UPGRADE['install'](apk, code, replace=False)
        import_geo(bundle, profile)
        exercise(snapshot, marker)
    print(f'PASS signed versionCode={code} {CATALOG["TOTAL"]} Geo, five games, '
          'RU direct, proxy DNS, disconnected', flush=True)


def geo_parser():
    parser = SIGNED['SIGNED']['signed_parser'](__doc__, allow_official=True)
    parser.add_argument('--hosted', action='store_true',
                        help='Require the hosted CI lab guard and --official.')
    for option in ('--ndk', '--catalog', '--bundle'):
        parser.add_argument(option, type=Path, required=True)
    return parser


if __name__ == '__main__':
    parser = geo_parser()
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], ROUTES['LAB']['Failure'],
            PREP['LAB']['Failure'], PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, Geo, NDK and APK inputs.\n')
