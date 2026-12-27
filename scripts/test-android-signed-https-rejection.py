#!/usr/bin/env python3
"""Reject an untrusted example.com certificate on a signed Android release.

Run python3 -IB scripts/test-android-signed-https-rejection.py --disposable
--previous alpha5.apk --preview 8 --apk candidate.apk with trusted x86_64 splits
and OpenSSL in the private test-android-signed-active-ping.py lab (192.0.2.37/32
on isolated lo only). Use a fresh unlocked English AOSP 34 VelumLab and discard
it on any exit. Only the candidate is installed. No trust store changes.
"""
from collections import Counter
from contextlib import contextmanager
import os
from pathlib import Path
import runpy
import ssl
import subprocess
import tempfile
import threading
import zipfile
import zlib


PROBE = runpy.run_path(str(Path(__file__).with_name('test-android-https-probe.py')))
VPN = PROBE['VPN']
SIGNED, ROUTES = VPN['SIGNED'], VPN['ROUTES']
LAB, PREP, SUB, UPGRADE = VPN['LAB'], VPN['PREP'], VPN['SUB'], VPN['UPGRADE']
require, shell, ui, tap = VPN['require'], VPN['shell'], VPN['ui'], VPN['tap']
POWER, STOP, OFF, ACTIVE = (PROBE[key] for key in ('POWER', 'STOP', 'OFF', 'ACTIVE'))
FIRST, SECOND = 'UntrustedA', 'UntrustedB'
START = 'am start -W -n app.velum/.MainActivity'


class Witness:
    """ProbePeer enters TLS only after authenticated CONNECT example.com:443."""

    def __init__(self, server):
        self.context = server.tls
        self.record = server.record

    def wrap_socket(self, connection, *, server_side):
        try:
            tls = self.context.wrap_socket(connection, server_side=server_side)
        except ssl.SSLError as error:
            # Go's crypto/tls reports bad_certificate on chain verification
            # failure. EOF, timeout, wrong SNI and other alerts prove nothing.
            if error.reason in ('SSLV3_ALERT_BAD_CERTIFICATE', 'TLSV1_ALERT_UNKNOWN_CA'):
                self.record('certificate rejected')
            else:
                self.record('unexpected TLS failure')
            raise
        except OSError:
            self.record('transport failure')
            raise
        self.record('handshake accepted')
        return tls


@contextmanager
def local_peer(folder, name):
    with PROBE['ProbeServer'](folder) as server:
        # Distinct ports and credentials attribute each alert to one candidate.
        server.accounts = {next(iter(server.accounts)): name}
        server.tls = Witness(server)
        thread = threading.Thread(target=server.serve_forever, args=(.1,))
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join()


def expect(server, count):
    with server.lock:
        expected = Counter({'certificate rejected': count}) if count else Counter()
        require(server.events == expected, f'Expected {count} certificate alerts, got {dict(server.events)}')


def exercise(first, second):
    data = '\n'.join(server.profiles()[0]['uri'] for server in (first, second))
    shell(START, timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    SUB['import_file'](data=data.encode(), first=FIRST, preview='Ссылки · новых профилей — 2 из 2')
    UPGRADE['guard'](installed=True)
    tap(ui(POWER, FIRST, OFF, unique=True))
    system, confirm = PREP['system_ui'], PREP['confirm']
    confirm(system('com.android.vpndialogs', 'Connection request', 'CANCEL',
                   resource='android:id/button1'), 'OK')
    confirm(system('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                   resource=':id/permission_allow_button'), 'Allow')
    try:
        PROBE['home'](FIRST, ACTIVE)
        before, _ = ROUTES['connection']()
        button = ui(PROBE['CHECK'], FIRST, STOP, ACTIVE, unique=True)
        expect(first, 0)
        expect(second, 0)
        tap(button)
        PROBE['home'](FIRST, ACTIVE, detail=PROBE['FAILED'])
        expect(first, 1)
        expect(second, 0)
        require(ROUTES['connection']()[0] == before, 'VPN network or tunnel changed during HTTPS check')
    finally:
        tap(ui(STOP, FIRST, unique=True))
        ui(OFF, POWER, FIRST)
        LAB['expect_tunnels'](0)
        UPGRADE['guard'](installed=True)

    tap(ui('Автоподбор', FIRST, POWER, OFF, unique=True))
    tap(ui('Проверить через серверы', unique=True))
    PROBE['home'](FIRST, OFF, detail='HTTPS не прошёл · выбор не изменён')
    expect(first, 2)
    expect(second, 1)
    LAB['expect_tunnels'](0)
    UPGRADE['guard'](installed=True)
    # Verify persisted selection through the release UI after a cold start.
    shell('am force-stop app.velum')
    shell(START, timeout=45)
    PROBE['home'](FIRST, OFF)
    LAB['expect_tunnels'](0)
    UPGRADE['guard'](installed=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=True, active_ping=True)
    apk, code = SIGNED['candidate'](args)
    with tempfile.TemporaryDirectory(dir=os.environ['TMPDIR']) as tmp:
        folder = Path(tmp) / 'certs'
        PROBE['generate'](folder)
        with local_peer(folder, FIRST) as first, local_peer(folder, SECOND) as second:
            UPGRADE['install'](apk, code, replace=False)
            exercise(first, second)
        # Recheck after all authenticated handlers have finished.
        expect(first, 2)
        expect(second, 1)
    print(f'PASS signed versionCode={code} untrusted HTTPS rejected, same VPN, '
          'idle selection unchanged after restart, disconnected', flush=True)


if __name__ == '__main__':
    parser = SIGNED['SIGNED']['signed_parser'](__doc__)
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], ROUTES['LAB']['Failure'],
            PREP['LAB']['Failure'], PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, OpenSSL and APK inputs.\n')
