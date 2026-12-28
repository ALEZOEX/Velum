#!/usr/bin/env python3
"""Verify automatic Geo download attempts, failure, retry and offline recovery.

Use the fresh isolated VelumLab of test-android-signed-vpn.py with the
subscription lab APK, -dns-server 127.0.0.1 and a synthetic local route to
198.51.100.27 in that private namespace. Never run on a host network.
No upstream connection, certificate, TLS decryption, VPN or system trust
changes. Discard the whole lab after the test.
"""
import argparse
from contextlib import contextmanager, suppress
import json
from pathlib import Path
import runpy
import socket
import socketserver
import ssl
import struct
import subprocess
import threading
import zipfile


HERE = Path(__file__).resolve().parent
REVIEW = runpy.run_path(str(HERE / 'test-android-provider-routing.py'))
PREP = runpy.run_path(str(HERE / 'test-android-prepare-ci.py'))
MANAGE = runpy.run_path(str(HERE / 'test-android-provider-management.py'))
serve = runpy.run_path(str(HERE / 'test-android-transports.py'))['serve']
HTTPS, LAB, GEO = REVIEW['HTTPS'], REVIEW['LAB'], REVIEW['GEO']
require, shell, tap, ui = (REVIEW[key] for key in ('require', 'shell', 'tap', 'ui'))
NAME = 'raw.githubusercontent.com'
DEST = '198.51.100.27'
QNAME = b'\x03raw\x11githubusercontent\x03com\x00'
RETRY = 'Повторить загрузку'
FAILURE = 'Не все геобазы удалось скачать и проверить.'


def answer(data, qname=QNAME):
    # Only address queries for the pinned hostname. Never forward a packet.
    end = 12 + len(qname)
    if len(data) < end + 4 or data[12:end].lower() != qname:
        return None
    ident, flags, questions, answers, authority, _ = struct.unpack_from('!6H', data)
    kind, qclass = struct.unpack_from('!HH', data, end)
    if flags & 0xf800 or (questions, answers, authority, qclass) != (1, 0, 0, 1) or kind not in (1, 28):
        return None
    header = struct.pack('!6H', ident, 0x8480 | (flags & 0x100), 1, int(kind == 1), 0, 0)
    record = (struct.pack('!HHHIH', 0xc00c, 1, 1, 0, 4) + socket.inet_aton(DEST)) if kind == 1 else b''
    return header + data[12:end + 4] + record


@contextmanager
def private_dns(qname):
    PREP['PEER']['isolation']()
    row, = json.loads(subprocess.check_output(
        ['ip', '-j', 'route', 'get', DEST], timeout=5, stderr=subprocess.DEVNULL))
    require(row.get('type') == 'local' and row.get('dev') == 'lo', 'Expected a private Geo test route')
    dns_seen = threading.Event()

    class Names(socketserver.BaseRequestHandler):
        def handle(self):
            data, sock = self.request
            response = answer(data, qname)
            if response:
                dns_seen.set()
                sock.sendto(response, self.client_address)

    with serve(socketserver.UDPServer(('127.0.0.1', 53), Names)):
        yield dns_seen


@contextmanager
def failed_download():
    hello = threading.Event()

    def reject(_socket, name, _context):
        if name == NAME:
            hello.set()
        return ssl.ALERT_DESCRIPTION_HANDSHAKE_FAILURE

    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.sni_callback = reject

    class Refusal(socketserver.BaseRequestHandler):
        def handle(self):
            self.request.settimeout(4)
            with suppress(OSError), context.wrap_socket(self.request, server_side=True):
                pass

    with private_dns(QNAME) as dns_seen, \
            serve(socketserver.TCPServer((DEST, 443), Refusal)):
        yield dns_seen, hello


def wait_failure(hello, anchor):
    # The first attempt starts before any tap in the review. For a retry,
    # require a fresh handshake rather than accepting a stale error label.
    require(hello.wait(timeout=45), 'No catalog ClientHello in the private lab')
    close = ui('Закрыть', unique=True)
    x, top = anchor
    _, bottom = LAB['control_center'](close)
    for _ in range(7):
        nodes = next(REVIEW['X']['app_screens'](), [])
        labels = {line for node in nodes for line in REVIEW['X']['label_lines'](node)}
        if {FAILURE, RETRY, REVIEW['ACCEPT']} <= labels:
            require(ui(REVIEW['ACCEPT'], unique=True).get('enabled') == 'false',
                    'Direct policy enabled after download failure')
            GEO['check_store']({})
            return ui(RETRY, unique=True)
        height = bottom - top
        shell(f'input swipe {x} {bottom-height//5} {x} {top+height//4} 450')
    raise LAB['Failure']('No explicit Geo download failure with retry and locked approval')


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=not args.hosted)
    site = 'epicgames'
    policy = REVIEW['expected_policy'](site)
    HTTPS['install_lab'](args)
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=list(REVIEW['responses'](site))) as server:
        server.RequestHandlerClass = REVIEW['FULL']['AutomaticProvider']
        with failed_download() as (dns_seen, hello):
            shell('am start -W -n app.velum/.MainActivity', timeout=45)
            REVIEW['paste']()
            # AlertDialog scrolls its title off screen together with the content.
            # Keep its initial coordinates for both attempts.
            anchor = LAB['control_center'](ui('Правила подписки', unique=True))
            retry = wait_failure(hello, anchor)
            require(dns_seen.is_set(), 'Missing private catalog DNS query')
            print('PASS automatic attempt observed, approval unavailable', flush=True)
            before = REVIEW['snapshot'](policy)
            hello.clear()
            tap(retry)
            wait_failure(hello, anchor)
            require(REVIEW['snapshot'](policy) == before, 'Retry changed profiles or settings')
            REVIEW['FULL']['consumed'](server)
            tap(ui('Закрыть', unique=True))
            ui('Подключить VPN', HTTPS['FIRST'])
            print('PASS automatic Geo attempt and explicit retry failed safely', flush=True)
        files = REVIEW['install_catalog'](args.catalog, pending_subscription_home=HTTPS['FIRST'])
        print('PASS verified offline package imported with proposal pending', flush=True)
        REVIEW['UPGRADE']['launch'](HTTPS['FIRST'])
        tap(ui('Подписки', HTTPS['FIRST'], 'Подключить VPN', unique=True))
        HTTPS['wait_subscription'](REVIEW['COUNT'])
        tap(MANAGE['screen']('Правила подписки', 'Нужно ваше согласие', scroll=True))
        accept = REVIEW['review'](site, len(policy['rules']))
        require(REVIEW['snapshot'](policy) == before, 'Offline import changed active policy')
        tap(accept)
        MANAGE['screen']('Правила подписки', 'Сохранены правила подписки', 'Геобаз готово · 2 из 2')
        shell('am force-stop app.velum')
        REVIEW['UPGRADE']['launch'](HTTPS['FIRST'])
        tap(ui('Подписки', HTTPS['FIRST'], 'Подключить VPN', unique=True))
        HTTPS['wait_subscription'](REVIEW['COUNT'])
        rows, sub, settings = before
        require(REVIEW['snapshot'](policy, approved=True) ==
                (rows, dict(sub, approvedRouting=policy), settings), 'Invalid offline recovery')
        GEO['check_store'](files)
        REVIEW['UPGRADE']['guard'](installed=True)
    print('PASS offline recovery, approval and preserved selection with VPN off', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--hosted', action='store_true', help='Require the hosted Velum dispatch job')
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--catalog', type=Path, required=True)
    try:
        run(parser.parse_args())
    except (LAB['Failure'], MANAGE['LAB']['Failure'], GEO['LAB']['Failure'], PREP['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check isolated lab and fixtures.\n')
