#!/usr/bin/env python3
"""Verify successful automatic Geo downloads before subscription approval.

Hosted disposable VelumLab only. Use -dns-server 127.0.0.1 and a local
198.51.100.27 route inside the private namespace, the subscription debug
APK with the Geo lab overlay, and the pinned snapshot's geo directory.
Discard the AVD and APK after the run. No system trust changes or VPN.
"""
import argparse
import http.server
from pathlib import Path
import runpy
import socketserver
import ssl
import subprocess
import tempfile
import threading
import zipfile


RETRY = runpy.run_path(str(Path(__file__).with_name('test-android-geo-retry.py')))
PREP, REVIEW, LAB, GEO, HTTPS = (RETRY[k] for k in ('PREP', 'REVIEW', 'LAB', 'GEO', 'HTTPS'))
UPGRADE, FULL = REVIEW['UPGRADE'], REVIEW['FULL']
require, shell, tap, ui = (REVIEW[k] for k in ('require', 'shell', 'tap', 'ui'))
NAME = 'geo.velum.test'
QNAME = b'\x03geo\x05velum\x04test\x00'
MARKER = 'velum-geo-lab.pem'
VERSION = '45a96d80ce08dff8da0a4b8e3832ca5c6ebf0088'
SITE = 'epicgames'


def fixtures(directory):
    catalog = GEO['CATALOG']
    verified = catalog['fixtures'](directory, all_catalog=True)
    paths = {f'/MetaCubeX/meta-rules-dat/{VERSION}/geo/{key.replace(":", "/")}.json':
             catalog['PINS'][key] for key in ('geoip:ru', 'geosite:epicgames')}
    return paths, {digest: verified[digest] for digest in paths.values()}


def install_ca(server):
    UPGRADE['guard'](installed=True)
    with tempfile.TemporaryDirectory() as tmp:
        key, pem = Path(tmp) / 'server.key', Path(tmp) / MARKER
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                        '-keyout', str(key), '-out', str(pem), '-days', '1',
                        '-subj', '/CN=VelumLab', '-addext', f'subjectAltName=DNS:{NAME}',
                        '-addext', 'basicConstraints=critical,CA:TRUE'],
                       timeout=20, check=True, capture_output=True)
        server.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server.context.load_cert_chain(pem, key)
        server.context.sni_callback = server.check_name
        certificate = LAB['lab_ca'](pem.read_text(encoding='ascii'))
    shell(f"run-as app.velum sh -c 'umask 077; mkdir -p no_backup && "
          f"set -C && cat >no_backup/{MARKER}'", data=certificate)


class CatalogServer(HTTPS['FixtureServer']):
    # Bind the fixed IP without HTTPServer's reverse hostname lookup.
    server_bind = socketserver.TCPServer.server_bind
    allow_reuse_address = False
    expected_host = NAME

    def check_name(self, _socket, name, _context):
        if name != self.expected_host:
            self.unexpected = True
            return ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME

    def handle_error(self, request, client_address):
        self.unexpected = True

    def check_downloads(self):
        require(not self.unexpected and not self.remaining, 'Unexpected Geo request sequence')


class Catalog(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_error(self, *args, **kwargs):
        self.server.unexpected = True
        super().send_error(*args, **kwargs)

    def do_GET(self):
        peer = self.server
        # Reject credentials, request bodies, duplicate Host and normalized targets.
        if (peer.provider.steps or self.path not in peer.remaining
                or self.requestline != f'GET {self.path} HTTP/1.1'
                or self.headers.get_all('Host') != [peer.expected_host]
                or any(k.lower() not in ('host', 'user-agent', 'connection') for k in self.headers)
                or self.headers.get_all('Connection') not in (None, ['close'])
                or self.headers.get_all('User-Agent') != ['Go-http-client/1.1']):
            self.send_error(400)
            return
        peer.started.set()
        if not peer.release.wait(timeout=20):
            self.send_error(408)
            return
        data = peer.files[peer.remaining.pop(self.path)]
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        if not peer.remaining:
            peer.finished.set()


def exercise(peer, dns_seen):
    policy = REVIEW['expected_policy'](SITE)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    REVIEW['paste']()
    FULL['consumed'](peer.provider)
    require(peer.started.wait(timeout=45) and dns_seen.is_set(), 'No automatic local Geo request')
    # Hold the first response until we have the original unapproved subscription.
    before = REVIEW['snapshot'](policy)
    GEO['check_store']({})
    peer.release.set()
    require(peer.finished.wait(timeout=45), 'Missing Geo responses')
    accept = REVIEW['review'](SITE, len(policy['rules']))
    GEO['check_store'](peer.files)
    require(REVIEW['snapshot'](policy) == before, 'Geo download changed profiles or settings')
    UPGRADE['guard'](installed=True)
    peer.check_downloads()
    print('PASS automatic HTTPS download of exactly RU and Epic Games before approval', flush=True)

    tap(accept)
    ui(HTTPS['FIRST'], 'Подключить VPN', unique=True, timeout=60)
    rows, sub, settings = before
    expected = rows, dict(sub, approvedRouting=policy), settings
    require(REVIEW['snapshot'](policy, approved=True) == expected, 'Unexpected approval state')
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](HTTPS['FIRST'])
    require(REVIEW['snapshot'](policy, approved=True) == expected, 'Restart changed subscription')
    GEO['check_store'](peer.files)
    UPGRADE['guard'](installed=True)


def run(args):
    require(args.disposable and args.hosted, 'Requires --disposable --hosted')
    PREP['guard'](False)
    with zipfile.ZipFile(args.apk.resolve(strict=True)) as archive:
        require(MARKER.encode() in archive.read('lib/x86_64/libvelum.so'),
                'Expected a separate native Geo lab build')
    paths, files = fixtures(args.catalog)
    with RETRY['private_dns'](QNAME) as dns_seen, CatalogServer((RETRY['DEST'], 443), Catalog) as peer:
        HTTPS['install_lab'](args)
        install_ca(peer)
        peer.remaining, peer.files, peer.unexpected = paths, files, False
        peer.started, peer.release, peer.finished = threading.Event(), threading.Event(), threading.Event()
        with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=list(REVIEW['responses'](SITE))) as provider:
            provider.RequestHandlerClass = FULL['AutomaticProvider']
            peer.provider = provider
            with RETRY['serve'](peer):
                try:
                    exercise(peer, dns_seen)
                finally:
                    peer.release.set()
            peer.check_downloads()
    print('PASS approval, selection, global settings and verified Geo cache survived restart, VPN off',
          flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--hosted', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--catalog', type=Path, required=True)
    try:
        run(parser.parse_args())
    except (LAB['Failure'], GEO['LAB']['Failure'], PREP['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check isolated lab and fixtures.\n')
