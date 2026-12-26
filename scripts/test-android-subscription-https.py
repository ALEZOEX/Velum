#!/usr/bin/env python3
"""Exercise HTTPS subscription import and refresh in a disposable VelumLab.

Run python3 -IB scripts/test-android-subscription-https.py --disposable --apk lab.apk
in the isolated AOSP 34 lab described in test-android-preserve.py. The lab-only
debug APK uses scripts/tests/android-subscription-lab/main.dart.txt as its
entry point. A temporary loopback peer serves two rows, then 188 compressed
rows, then HTTP 503. No system trust changes or external provider needed.
Discard both the AVD and lab build after the run.
"""
import argparse
from contextlib import contextmanager
import gzip
import http.server
import json
from pathlib import Path
import runpy
import ssl
import subprocess
import tempfile
import threading
import zipfile


X = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-ui.py')))
LAB, UPGRADE = X['LAB'], X['UPGRADE']
require, shell, ui, tap = X['require'], X['shell'], X['ui'], X['tap']
COUNT, FIRST, LAST = X['COUNT'], X['FIRST'], X['LAST']
SECOND = 'South002'
URL = 'https://10.0.2.2:19443/velum'
TITLE = 'VelumLab'
ERROR = 'Подписка вернула HTTP 503.'
MARKER = 'velum-subscription-lab.pem'


def responses():
    full = X['fixture']()
    initial = json.dumps(json.loads(full)[:2], separators=(',', ':')).encode()
    return [(200, initial, None), (200, gzip.compress(full, mtime=0), 'gzip'), (503, b'', None)]


class Fixture(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        server = self.server
        if (self.path != '/velum' or self.headers.get('User-Agent') != 'Velum/0.2'
                or self.headers.get('Host') != '10.0.2.2:19443' or not server.steps):
            server.unexpected = True
            self.send_error(400)
            return
        status, body, encoding = server.steps.pop(0)
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('profile-title', TITLE)
        if encoding:
            self.send_header('Content-Encoding', encoding)
        self.end_headers()
        self.wfile.write(body)
        print(f'OBSERVED HTTPS {status}, bytes={len(body)}, gzip={bool(encoding)}', flush=True)


class FixtureServer(http.server.HTTPServer):
    def get_request(self):
        sock, client = super().get_request()
        sock.settimeout(4)
        try:
            return self.context.wrap_socket(sock, server_side=True), client
        except Exception:
            sock.close()
            raise


@contextmanager
def local_provider():
    UPGRADE['guard'](installed=True)
    with tempfile.TemporaryDirectory() as tmp:
        key, pem = Path(tmp) / 'server.key', Path(tmp) / MARKER
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                        '-keyout', str(key), '-out', str(pem), '-days', '1',
                        '-subj', '/CN=VelumLab', '-addext', 'subjectAltName=IP:10.0.2.2',
                        '-addext', 'basicConstraints=critical,CA:TRUE'],
                       timeout=20, check=True, capture_output=True)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(pem, key)
        certificate = LAB['lab_ca'](pem.read_text(encoding='ascii'))
    with FixtureServer(('127.0.0.1', 19443), Fixture) as server:
        server.context, server.steps, server.unexpected = context, responses(), False
        shell(f"run-as app.velum sh -c 'umask 077; mkdir -p no_backup && "
              f"set -C && cat >no_backup/{MARKER}'", data=certificate)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield
            require(not server.steps and not server.unexpected, 'Unexpected HTTPS request sequence')
        finally:
            server.shutdown()
            thread.join(timeout=10)
            require(not thread.is_alive(), 'HTTPS peer failed to stop')


def import_url():
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    ui('Вставить', 'Файл')
    tap(X['control']())
    # Wait for the text input connection. Injecting keys immediately after a
    # tap can drop the leading character while the IME is attaching.
    require(X['control']().get('focused') == 'true', 'Import input has no focus')
    shell(f'input text {URL}')
    # BACK dismisses the dialog itself on an AVD with a hardware keyboard.
    if b'mInputShown=true' in shell('dumpsys input_method | grep mInputShown || true'):
        shell('input keyevent BACK')
    ui('HTTPS-подписка')
    x, y = LAB['control_center'](ui('Файл', unique=True))
    shell(f'input swipe {x} {y} {x} {y // 3} 400')
    tap(ui('Добавить провайдера', unique=True))
    ui(FIRST, 'Подключить VPN', unique=True, timeout=60)


def snapshot(selected, count, error=''):
    state = X['check_store'](selected, count)
    sub, = state['subscriptions']
    rows = state['profiles']
    require(sub['url'] == URL and sub['title'] == TITLE and sub['id']
            and all(row['subscriptionId'] == sub['id'] for row in rows),
            'Unexpected provider or subscription membership')
    require(sub['error'] == error and sub['lastUpdated'] and sub['importFormat'] == 'xray'
            and sub['importSummary'] == f'Импортировано {count} из {count}. Пропущено дублей 0.',
            'Unexpected subscription status or import summary')
    return rows, sub


def refresh(current, count):
    tap(ui('Подписки', current, 'Подключить VPN', unique=True))
    # Flutter combines the provider name and count into one multiline node.
    X['control'](TITLE, f'Серверы · {count}')
    tap(ui('Обновить', TITLE, unique=True))


def home(current):
    # A refresh SnackBar can temporarily cover the bottom navigation.
    shell('input keyevent BACK')
    ui(current, 'Подключить VPN', unique=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    LAB['isolation']()
    apk = args.apk.resolve(strict=True)
    with zipfile.ZipFile(apk) as archive:
        require(MARKER.encode() in archive.read('assets/flutter_assets/kernel_blob.bin'),
                'Expected a separate subscription lab build')
    UPGRADE['install'](apk, UPGRADE['version'](apk), replace=False)
    with local_provider():
        exercise()


def exercise():
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    import_url()
    snapshot(0, 2)
    X['select_by_sni'](FIRST, 2)
    initial, provider = snapshot(1, 2)
    print('PASS HTTPS import of two profiles and selection of server 2', flush=True)

    refresh(SECOND, 2)
    X['control'](TITLE, f'Серверы · {COUNT}')
    home(SECOND)
    rows, updated = snapshot(1, COUNT)
    require(rows[:2] == initial and provider['id'] == updated['id']
            and provider['lastUpdated'] != updated['lastUpdated'],
            'Refresh lost original profiles or did not update the provider')
    X['select_by_sni'](SECOND, COUNT)
    require(snapshot(COUNT - 1, COUNT) == (rows, updated), 'Selection changed subscription data')
    print('PASS HTTPS refresh to 188 retained server 2, then SNI selected server 188', flush=True)

    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](LAST)
    require(snapshot(COUNT - 1, COUNT) == (rows, updated), 'Stored subscription changed on restart')
    refresh(LAST, COUNT)
    ui('Обновление не удалось. Сервер вернул HTTP 503. Прежний список сохранён.', timeout=60)
    X['control'](TITLE, f'Серверы · {COUNT}')
    home(LAST)
    require(snapshot(COUNT - 1, COUNT, ERROR) == (rows, dict(updated, error=ERROR)),
            'Failed refresh modified the last successful snapshot')
    UPGRADE['guard'](installed=True)
    print('PASS restart and HTTP 503 retained 188 profiles, selection and last success', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
