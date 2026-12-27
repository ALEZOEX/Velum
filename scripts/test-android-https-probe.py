#!/usr/bin/env python3
"""Exercise manual Android HTTPS verification in an isolated debug lab.

Generate a one-day root and leaf with
python3 -IB scripts/test-android-https-probe.py --generate /private/new-directory
python3 -IB scripts/test-android-https-probe.py --stage-core /private/new-build
    --cert-dir /private/new-directory
Build a debug APK only in /private/new-build/app. Then, inside the
test-android-signed-active-ping.py namespaces with an empty AOSP 34 VelumLab,
run python3 -IB scripts/test-android-https-probe.py --disposable --cert-dir
/private/new-directory --apk debug.apk [--outage]. Discard directory, APK and AVD on exit.
"""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import runpy
import secrets
import ssl
import subprocess
import tempfile
import threading
import time
import zipfile
import zlib


HERE = Path(__file__).resolve().parent
TRANSPORTS = runpy.run_path(str(HERE / 'test-android-transports.py'))


VPN = runpy.run_path(str(HERE / 'test-android-signed-vpn.py'))
LAB, PREP, SUB, UPGRADE = VPN['LAB'], VPN['PREP'], VPN['SUB'], VPN['UPGRADE']
require, shell, ui, tap = VPN['require'], VPN['shell'], VPN['ui'], VPN['tap']
peer = VPN['PEER']['peer']
HOST = PREP['PEER']['ACTIVE_PING_HOST']
BAD, GOOD = 'ProbeRejected', 'ProbeWorking'
POWER, STOP = 'Подключить VPN', 'Отключить VPN'
OFF, ACTIVE, VERIFIED = 'VPN выключен', 'Туннель запущен', 'Соединение проверено'
CHECK, FAILED = 'Проверить HTTPS', 'HTTPS не прошёл'
LAB_MARKER = b'velum-probe-lab.pem'


def stage_overlay(destination, folder):
    # Export committed files only. The untrusted test CA never enters the
    # checkout, system trust store, Gradle properties or a signing command.
    cert = (folder / 'ca.pem').read_text()
    pem = LAB['lab_ca'](cert)
    root = runpy.run_path(str(HERE / 'build-android-hy2-lab.py'))['stage_sources'](destination)
    target = root / 'mobile/proxy_check_target.go'
    code = target.read_text()
    anchor = 'func proxyCheckRoots() *x509.CertPool { return nil }'
    if code.count(anchor) != 1 or 'const proxyCheckHost = "example.com"' not in code:
        raise ValueError('Review the probe lab overlay after trust policy changes')
    # The marker is part of the parsed PEM constant and survives stripping.
    # An empty pool must fail closed instead of selecting public system roots.
    value = json.dumps((LAB_MARKER + b'\n' + pem).decode('ascii'))
    source = root / 'lab-proxy-check.go'
    source.write_text(code.replace(anchor, 'func proxyCheckRoots() *x509.CertPool {\n'
                                   '\tpool := x509.NewCertPool()\n'
                                   f'\tpool.AppendCertsFromPEM([]byte({value}))\n'
                                   '\treturn pool\n}'))
    overlay = root / 'probe-overlay.json'
    overlay.write_text(json.dumps({'Replace': {str(target): str(source)}}))
    return overlay


def generate(folder):
    folder.mkdir(mode=0o700)
    # Reuse the lab issuer and leaf key. Keep the CA key out of the build.
    with tempfile.TemporaryDirectory(dir=folder) as tmp:
        work = Path(tmp)
        _, key = TRANSPORTS['certificates'](work)
        extensions = work / 'server.ext'
        extensions.write_text('basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\n'
                              'subjectAltName=DNS:example.com\n')
        TRANSPORTS['openssl']('x509', '-req', '-in', work / 'server.csr', '-days', '1',
                              '-subj', '/CN=example.com', '-CA', work / 'ca.pem',
                              '-CAkey', work / 'ca.key', '-set_serial', '2',
                              '-extfile', extensions, '-out', folder / 'cert.pem')
        key.rename(folder / 'key.pem')
        (work / 'ca.pem').rename(folder / 'ca.pem')


def tls_context(folder):
    def sni(_, name, context):
        if name != 'example.com':
            return ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME

    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(folder / 'cert.pem', folder / 'key.pem')
    ctx.set_alpn_protocols(['http/1.1'])
    ctx.sni_callback = sni
    return ctx


def valid_head(stream):
    if stream.readline(2048) != b'HEAD / HTTP/1.1\r\n':
        return False
    hosts = []
    remaining = 8192
    while remaining:
        line = stream.readline(remaining)
        if line == b'\r\n':
            return hosts == [b'example.com']
        if not line.endswith(b'\r\n') or b':' not in line:
            return False
        key, value = line[:-2].split(b':', 1)
        if key.lower() == b'host':
            hosts.append(value.strip())
        remaining -= len(line)
    return False


class ProbePeer(peer.Peer):
    """Terminate SOCKS and TLS here. No outbound socket or DNS lookup."""
    timeout = 8

    def handle(self):
        if not peer.isolated() or self.client_address[0] not in (HOST, peer.HOST):
            return
        try:
            self.probe()
        except (OSError, EOFError):
            return

    def probe(self):
        def field():
            return peer.take(self.rfile, peer.take(self.rfile, 1)[0])

        if peer.take(self.rfile, 1) != b'\x05' or 2 not in field():
            self.wfile.write(b'\x05\xff')
            return
        self.wfile.write(b'\x05\x02')
        if peer.take(self.rfile, 1) != b'\x01':
            return
        account = self.server.accounts.get((field(), field()))
        if account is None:
            self.wfile.write(b'\x01\x01')
            return
        self.wfile.write(b'\x01\x00')
        if (peer.take(self.rfile, 4) != b'\x05\x01\x00\x03' or field() != b'example.com'
                or peer.take(self.rfile, 2) != b'\x01\xbb'):
            self.reply(2)
            return
        if account == BAD:
            self.server.record('rejected')
            self.reply(2)
            return
        self.reply(0)
        with self.server.tls.wrap_socket(self.connection, server_side=True) as tls:
            with tls.makefile('rb') as request:
                if valid_head(request):
                    tls.sendall(b'HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n')
                    self.server.record('head204')


class ProbeServer(peer.Server):
    daemon_threads = False

    def __init__(self, folder):
        require(peer.isolated(), 'Expected private loopback')
        self.tls = tls_context(folder)
        self.lock = threading.Lock()
        self.events = Counter()
        self.accounts = {(b'lab', secrets.token_hex(16).encode()): name for name in (BAD, GOOD)}
        super().__init__((HOST, 0), ProbePeer)

    def profiles(self):
        port = self.server_address[1]
        return [{'name': name, 'uri': f'socks5://{user.decode()}:{password.decode()}@{HOST}:{port}#{name}'}
                for (user, password), name in self.accounts.items()]

    def record(self, event):
        with self.lock:
            self.events[event] += 1

    def expect(self, rejected, head204):
        with self.lock:
            require(self.events == Counter(rejected=rejected, head204=head204),
                    f'Unexpected authenticated SOCKS traffic {dict(self.events)}')


def home(name, status, *, detail=None):
    """Require profile, status and power control in one UI frame."""
    power = POWER if status == OFF else STOP
    for nodes in SUB['app_screens'](timeout=45):
        lines = {line for node in nodes for line in SUB['label_lines'](node)}
        require(status == VERIFIED or VERIFIED not in lines, 'Unexpected verified status')
        if {name, power, status} <= lines and (
                detail is None or any(detail in line for line in lines)):
            return
    raise LAB['Failure'](f'Missing {name} home status {status} {detail or ""}')


def selected(rows, index):
    data = json.loads(shell('run-as app.velum cat no_backup/profiles.json'))
    require(type(data['selected']) is int and data['selected'] == index and
            [row['uri'] for row in data['profiles']] == [row['uri'] for row in rows],
            'Unexpected stored profiles or selection')


def session(row):
    saved = json.loads(shell('run-as app.velum cat no_backup/vpn-session.json'))
    require(saved['uri'] == row['uri'], 'Unexpected active VPN profile')
    network, _ = VPN['ROUTES']['connection']()
    return network, saved


def prove_again_after_outage(server, row, before, started):
    """Keep the original VPN, invalidate the old proof before its natural expiry."""
    LAB['emulator']()
    initial = LAB['uplinks']()
    require('WIFI' in initial and initial.get('under') == '[' + initial['WIFI'] + ']',
            'Need an active Wi-Fi uplink for the verified session')
    try:
        if 'MOBILE' in initial:
            shell('svc data disable')
        try:
            shell('svc wifi disable')
            ui('Повторное подключение…', STOP, GOOD, timeout=25)
            require(not {'MOBILE', 'WIFI'}.intersection(LAB['uplinks']()),
                    'Expected both uplinks to be absent')
            require(session(row) == before, 'Lost VPN during isolated outage')
        finally:
            LAB['emulator']()
            shell('svc wifi enable')
        # A stale UI is a failure even if it would expire on its own later.
        home(GOOD, ACTIVE)
        require(time.monotonic() - started < 55, 'Cannot distinguish expiry from invalidation')
        current = LAB['uplinks']()
        require('WIFI' in current and current['WIFI'] != initial['WIFI'] and
                current.get('under') == '[' + current['WIFI'] + ']', 'Missing replacement Wi-Fi')
        require(session(row) == before, 'Expected original VPN after Wi-Fi replacement')
        server.expect(2, 2)
        tap(ui(CHECK, GOOD, STOP, ACTIVE, unique=True))
        home(GOOD, VERIFIED)
        server.expect(2, 3)
        require(session(row) == before, 'Verification changed the recovered VPN')
    finally:
        if 'MOBILE' in initial:
            LAB['emulator']()
            shell('svc data enable')
    print('PASS old proof withdrawn before expiry, fresh 204 over new Wi-Fi on same VPN', flush=True)


def active(server, row, *, consent=False, reconnect=False, outage=False):
    name = row['name']
    tap(ui(POWER, name, OFF, unique=True, timeout=90))
    if consent:
        system, confirm = PREP['system_ui'], PREP['confirm']
        confirm(system('com.android.vpndialogs', 'Connection request', 'CANCEL',
                       resource='android:id/button1'), 'OK')
        confirm(system('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                       resource=':id/permission_allow_button'), 'Allow')
    try:
        home(name, ACTIVE)
        before = session(row)
        if reconnect:
            server.expect(2, 3 if outage else 2)
            return before[0]
        button = ui(CHECK, name, STOP, ACTIVE, unique=True)
        if name == BAD:
            server.expect(0, 0)
            tap(button)
            home(name, ACTIVE, detail=FAILED)
            server.expect(1, 0)
        else:
            server.expect(2, 1)
            started = time.monotonic()
            tap(button)
            home(name, VERIFIED)
            server.expect(2, 2)
            if outage:
                prove_again_after_outage(server, row, before, started)
        require(before == session(row), 'VPN or saved session changed during HTTPS check')
        return before[0]
    finally:
        tap(ui(STOP, name, unique=True))
        ui(OFF, POWER, name)
        LAB['expect_tunnels'](0)
        UPGRADE['guard'](installed=True)


def exercise(server, *, outage=False):
    rows = server.profiles()
    data = json.loads(LAB['profiles'](None)[0])
    data['profiles'] = rows
    shell("run-as app.velum sh -c 'umask 077; mkdir -p no_backup && "
          "test ! -e no_backup/profiles.json && test ! -e no_backup/vpn-session.json && "
          "cat >no_backup/profiles.json'", data=json.dumps(data).encode())
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    active(server, rows[0], consent=True)
    selected(rows, 0)
    print('PASS authenticated SOCKS rejection, unverified VPN stayed connected', flush=True)

    tap(ui('Автоподбор', BAD, POWER, OFF, unique=True))
    button = ui('Проверить через серверы', unique=True)
    server.expect(1, 0)
    tap(button)
    home(GOOD, OFF, detail='Выбран по HTTPS ·')
    server.expect(2, 1)
    selected(rows, 1)
    UPGRADE['guard'](installed=True)
    print('PASS idle HTTPS selection, same TCP endpoint with different credentials', flush=True)

    original = active(server, rows[1], outage=outage)
    require(active(server, rows[1], reconnect=True, outage=outage) != original, 'Expected a new VPN network')
    selected(rows, 1)


def run(args):
    require(args.disposable and args.apk and args.cert_dir, 'Requires --disposable --apk --cert-dir')
    PREP['guard'](disposable_local=True, active_ping=True)
    apk = args.apk.resolve(strict=True)
    code = UPGRADE['version'](apk)
    root = LAB['lab_ca']((args.cert_dir / 'ca.pem').read_text())
    with zipfile.ZipFile(apk) as archive:
        require(LAB_MARKER + b'\n' + root.strip() in archive.read('lib/x86_64/libvelum.so'),
                'Missing ephemeral test CA in debug core')
    with ProbeServer(args.cert_dir) as server:
        UPGRADE['install'](apk, code, replace=False)
        thread = threading.Thread(target=server.serve_forever, args=(.1,))
        thread.start()
        try:
            exercise(server, outage=args.outage)
        finally:
            server.shutdown()
            thread.join()
    server.expect(2, 3 if args.outage else 2)
    print('PASS active HTTPS 204, same VPN, verification reset after reconnect, disconnected')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--generate', type=Path)
    mode.add_argument('--stage-core', type=Path)
    mode.add_argument('--disposable', action='store_true')
    parser.add_argument('--cert-dir', type=Path)
    parser.add_argument('--apk', type=Path)
    parser.add_argument('--outage', action='store_true', help='Require proof invalidation across a Wi-Fi outage')
    args = parser.parse_args()
    try:
        if args.outage and not args.disposable:
            parser.error('--outage requires --disposable')
        if args.generate:
            if args.apk or args.cert_dir:
                parser.error('Use --generate alone')
            generate(args.generate)
        elif args.stage_core:
            if args.apk or not args.cert_dir:
                parser.error('Use --stage-core with --cert-dir')
            overlay = stage_overlay(args.stage_core, args.cert_dir)
            env = dict(os.environ, GOFLAGS=f'-overlay={overlay}', GOPROXY='off', GOWORK='off')
            subprocess.run(['bash', 'scripts/build-android-core.sh'], cwd=overlay.parent, env=env, check=True)
            print(f'Test trust only. Build debug APK in {overlay.parent / "app"}')
        else:
            run(args)
    except (LAB['Failure'], PREP['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
