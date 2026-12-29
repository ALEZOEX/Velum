"""Exercise HTTPS subscription import and refresh in a disposable VelumLab.

Run python3 -IB scripts/test-android-subscription-https.py --disposable --apk lab.apk
in the isolated AOSP 34 lab described in test-android-preserve.py. The lab-only
debug APK uses scripts/tests/android-subscription-lab/main.dart.txt as its
entry point. A temporary loopback peer serves two rows, then 188 compressed
rows, then HTTP 503. No system trust changes or external provider needed.
Pass --custom-agent to enter Fixture/1.0 once in the mobile import form.
Discard both the AVD and lab build after the run.
"""
import argparse
import gzip
import http.server
import json
import runpy
import shlex
import ssl
import subprocess
import tempfile
import threading
import xml.etree.ElementTree as ET
import zipfile
from contextlib import contextmanager
from pathlib import Path

X = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-ui.py')))
LAB, UPGRADE = X['LAB'], X['UPGRADE']
require, shell, ui, tap = X['require'], X['shell'], X['ui'], X['tap']
COUNT, FIRST, LAST = X['COUNT'], X['FIRST'], X['LAST']
SECOND = 'South002'
URL = 'https://10.0.2.2:19443/velum'
TITLE = 'VelumLab'
DEFAULT_AGENT = 'Velum/0.2'
CUSTOM_AGENT = 'Fixture/1.0'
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
        if (self.path != '/velum' or self.headers.get('User-Agent') != server.agent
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
def local_provider(agent, *, steps=None):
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
        server.agent = agent
        server.context, server.unexpected = context, False
        server.steps = responses() if steps is None else steps
        shell(f"run-as app.velum sh -c 'umask 077; mkdir -p no_backup && "
              f"set -C && cat >no_backup/{MARKER}'", data=certificate)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join(timeout=10)
            require(not thread.is_alive(), 'HTTPS peer failed to stop')
        require(not server.steps and not server.unexpected, 'Unexpected HTTPS request sequence')


def hide_keyboard():
    # BACK dismisses the dialog itself on an AVD with a hardware keyboard.
    if b'mInputShown=true' in shell('dumpsys input_method | grep mInputShown || true'):
        shell('input keyevent BACK')


def agent_field():
    # Android can omit TextField hints. Only the agent field follows Reset.
    path = LAB['UI_FILE']
    xml = shell(f'uiautomator dump {path} >/dev/null && cat {path}; rm -f {path}')
    try:
        root = ET.fromstring(xml)
    except ET.ParseError:
        raise LAB['Failure']('Unreadable import form') from None
    nodes = [node for node in root.iter('node') if node.get('package') == LAB['PACKAGE']]
    reset = [node for node in nodes if LAB['label'](node) == 'Сбросить User-Agent']
    require(len(reset) == 1, 'Expected one User-Agent reset button')
    _, reset_y = LAB['control_center'](reset[0])
    fields = [node for node in nodes if node.get('class') == 'android.widget.EditText'
              and LAB['control_center'](node)[1] > reset_y]
    require(len(fields) == 1, 'Expected one User-Agent field')
    return fields[0]


def submit_once():
    # IME dismissal and the scroll gesture can move the action while ADB
    # obtains the hierarchy. Require a stable centre, never repeat a submission.
    previous = None
    for nodes in X['app_screens']():
        actions = [node for node in nodes if LAB['label'](node) == 'Добавить провайдера']
        require(len(actions) <= 1, 'Ambiguous provider import button')
        if not actions or actions[0].get('clickable') != 'true':
            previous = None
            continue
        node = actions[0]
        centre = LAB['control_center'](node)
        if previous == centre:
            tap(node)
            return
        previous = centre
    raise LAB['Failure']('No stable enabled provider import button')


def submit_url(custom_agent=False, *, full_xray=False, first=FIRST, second_source=False, url=URL):
    # After the first import the selected profile replaces the empty-state CTA.
    context = (first, 'Подключить VPN') if second_source else ('Добавить сервер',)
    tap(ui('Добавить сервер или подписку', *context, unique=True, timeout=90))
    ui('Вставить', 'Файл')
    tap(X['control']())
    # Wait for the text input connection. Injecting keys immediately after a
    # tap can drop the leading character while the IME is attaching.
    require(X['control']().get('focused') == 'true', 'Import input has no focus')
    source = url + '2' if second_source else url
    shell(f'input text {shlex.quote(source)}')
    hide_keyboard()
    ui('HTTPS-подписка')
    x, y = LAB['control_center'](ui('Файл', unique=True))
    shell(f'input swipe {x} {y} {x} {y // 3} 400')
    if full_xray:
        tap(X['control']('Полный список Xray'))
    if custom_agent:
        tap(ui('Указать User-Agent', unique=True))
        x, y = LAB['control_center'](ui('Сбросить User-Agent', unique=True))
        shell(f'input swipe {x} {y} {x} {y // 3} 400')
        tap(agent_field())
        require(agent_field().get('focused') == 'true', 'User-Agent input has no focus')
        shell(f'input text {CUSTOM_AGENT}')
        hide_keyboard()
    submit_once()


def import_url(custom_agent=False, *, full_xray=False, first=FIRST, review_rules=False,
               second_source=False, url=URL):
    submit_url(custom_agent, full_xray=full_xray, first=first, second_source=second_source, url=url)
    if review_rules:
        ui('Правила подписки', 'Закрыть', timeout=60)
    else:
        ui(first, 'Подключить VPN', unique=True, timeout=60)


def snapshot(selected, count, error='', *, agent=DEFAULT_AGENT, expected_format='xray',
             url=URL, title=TITLE):
    state = X['check_store'](selected, count)
    sub, = state['subscriptions']
    rows = state['profiles']
    require(sub['url'] == url and sub['title'] == title and sub['id']
            and all(row['subscriptionId'] == sub['id'] for row in rows),
            'Unexpected provider or subscription membership')
    require(sub.get('userAgent') == agent, 'Unexpected stored User-Agent')
    require(sub['importFormat'] == expected_format, 'Unexpected subscription format')
    require(sub['error'] == error and sub['lastUpdated']
            and sub['importSummary'] == f'Импортировано {count} из {count}. Пропущено дублей 0.',
            'Unexpected subscription status or import summary')
    return rows, sub


def wait_subscription(count, *, notice=None):
    # This fixture has one subscription. Flutter may expose the count button
    # separately from its title, but both must be present in the same dump.
    expected = f'Серверы · {count}'
    for nodes in X['app_screens'](timeout=60 if notice else 30):
        lines = [line for node in nodes for line in X['label_lines'](node)]
        if TITLE in lines and expected in lines and (not notice or notice in lines):
            require(lines.count(TITLE) == 1
                    and sum(line.startswith('Серверы · ') for line in lines) == 1,
                    'Ambiguous subscription details')
            return
    raise LAB['Failure']('Missing subscription title, server count or expected notice')


def refresh(current, count):
    tap(ui('Подписки', current, 'Подключить VPN', unique=True))
    wait_subscription(count)
    tap(ui('Обновить', TITLE, unique=True))


def home(current):
    # Back must return to the connection tab even if a refresh notice is open.
    shell('input keyevent BACK')
    ui(current, 'Подключить VPN', unique=True)


def install_lab(args):
    require(args.disposable, 'Requires --disposable')
    LAB['isolation']()
    apk = args.apk.resolve(strict=True)
    with zipfile.ZipFile(apk) as archive:
        require(MARKER.encode() in archive.read('assets/flutter_assets/kernel_blob.bin'),
                'Expected a separate subscription lab build')
    UPGRADE['install'](apk, UPGRADE['version'](apk), replace=False)


def run(args):
    install_lab(args)
    agent = CUSTOM_AGENT if args.custom_agent else DEFAULT_AGENT
    with local_provider(agent):
        exercise(agent)


def exercise(agent):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    import_url(agent == CUSTOM_AGENT)
    snapshot(0, 2, agent=agent)
    X['select_by_sni'](FIRST, 2)
    initial, provider = snapshot(1, 2, agent=agent)
    print(f'PASS HTTPS import of two profiles and selection of server 2, User-Agent={agent}',
          flush=True)

    refresh(SECOND, 2)
    wait_subscription(COUNT)
    home(SECOND)
    rows, updated = snapshot(1, COUNT, agent=agent)
    require(rows[:2] == initial and provider['id'] == updated['id']
            and provider['lastUpdated'] != updated['lastUpdated'],
            'Refresh lost original profiles or did not update the provider')
    X['select_by_sni'](SECOND, COUNT)
    require(snapshot(COUNT - 1, COUNT, agent=agent) == (rows, updated),
            'Selection changed subscription data')
    print('PASS HTTPS refresh to 188 retained server 2, then SNI selected server 188', flush=True)

    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](LAST)
    require(snapshot(COUNT - 1, COUNT, agent=agent) == (rows, updated),
            'Stored subscription changed on restart')
    refresh(LAST, COUNT)
    ui('Обновление не удалось. Сервер вернул HTTP 503. Прежний список сохранён.', timeout=60)
    wait_subscription(COUNT)
    home(LAST)
    require(snapshot(COUNT - 1, COUNT, ERROR, agent=agent) == (rows, dict(updated, error=ERROR)),
            'Failed refresh modified the last successful snapshot')
    UPGRADE['guard'](installed=True)
    print('PASS restart and HTTP 503 retained 188 profiles, selection and last success', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--custom-agent', action='store_true',
                        help='Enter Fixture/1.0 on import and require it on both refreshes')
    parser.add_argument('--apk', type=Path, required=True)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
