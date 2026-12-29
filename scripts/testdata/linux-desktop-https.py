"""Two deterministic TLS peers for the disposable, loopback-only desktop lab."""
from contextlib import contextmanager
import hashlib
import http.client
import json
import os
from pathlib import Path
import runpy
import ssl
import subprocess
import threading

HERE = Path(__file__).resolve().parent
LAB = runpy.run_path(str(HERE / 'linux-desktop-subscription.py'))
GEO = runpy.run_path(str(HERE.parent / 'test-android-geo-auto.py'))
PROVIDER = LAB['PROVIDER']
HTTPS = PROVIDER['HTTPS']
URL = HTTPS['URL']
CATALOG = GEO['GEO']['CATALOG']
HOST = 'raw.githubusercontent.com'
ADDRESS = '198.51.100.27'
SOURCE = '10.0.2.2'
CERT = Path('/run/ui/test.pem')
IP = '/usr/sbin/ip' if Path('/usr/sbin/ip').exists() else '/usr/bin/ip'


def require(condition):
    if not condition:
        raise ValueError('invalid desktop HTTPS lab')


def local(address):
    entry, = json.loads(subprocess.check_output(
        [IP, '-j', 'route', 'get', address], timeout=5, stderr=subprocess.DEVNULL))
    return entry.get('type') == 'local' and entry.get('dev') == 'lo'


def context():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(CERT, CERT.with_suffix('.key'))
    return ctx


def snapshot(root):
    revision, pins = runpy.run_path(str(HERE.parent / 'package-geo-offline.py'))['catalog']()
    files, paths = {}, {}
    for key, digest in CATALOG['PINS'].items():
        family, name = key.split(':')
        path = root / family / (name + '.json')
        require(pins[key] == digest and path.is_file() and not path.is_symlink()
                and not path.parent.is_symlink() and path.stat().st_size <= 2**21)
        data = path.read_bytes()
        require(hashlib.sha256(data).hexdigest() == digest)
        files[digest] = data
        paths[f'/MetaCubeX/meta-rules-dat/{revision}/geo/{family}/{name}.json'] = digest
    return paths, files


def command(*args):
    subprocess.run(args, check=True, timeout=15, capture_output=True)


def prepare(*, traffic=False):
    # Called by the namespace init after check_isolation(). Never touch the
    # underlying hosts file or system CA bundle, even in the disposable guest.
    require(os.getpid() == 1 and os.environ.get('XDG_RUNTIME_DIR') == '/run/ui')
    bundle = Path('/etc/ssl/certs/ca-certificates.crt').resolve(strict=True)
    hosts = Path('/etc/hosts').resolve(strict=True)
    for path in (hosts, bundle):
        require(path.is_file() and subprocess.check_output(
            ['findmnt', '-n', '-o', 'PROPAGATION', '-T', path], timeout=5).strip() == b'private')
    command(IP, 'link', 'set', 'lo', 'up')
    for address in (SOURCE, ADDRESS):
        command(IP, 'address', 'add', address + '/32', 'dev', 'lo')
        require(local(address))
    # Temporary test identities only exist in private tmpfs. No trust anchor
    # is packaged or installed and no TLS check in the application changes.
    fixture = CERT.with_name('hosts')
    with fixture.open('x') as out:
        out.write(f'127.0.0.1 localhost\n{ADDRESS} {HOST}\n')
    san = f'subjectAltName=IP:{SOURCE},DNS:{HOST}'
    if traffic:
        san += ',DNS:front2.invalid'
    command('openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
            '-subj', '/CN=VelumLab', '-addext', san,
            '-addext', 'basicConstraints=critical,CA:FALSE', '-addext', 'extendedKeyUsage=serverAuth',
            '-keyout', CERT.with_suffix('.key'), '-out', CERT)
    for source, target in ((fixture, hosts), (CERT, bundle)):
        command('mount', '--bind', source, target)
        require(source.samefile(target))


@contextmanager
def peers(root, before_listen=None, *, live_feed=None):
    paths, files = snapshot(root)
    traffic = live_feed is not None
    prepare(traffic=traffic)
    # The fresh namespace starts with lo down. A GUI-owned daemon needs
    # loopback for its authenticated status check and no other listeners.
    if before_listen is not None:
        before_listen()
    serve = GEO['RETRY']['serve']
    with HTTPS['FixtureServer']((SOURCE, 19443), PROVIDER['FULL']['AutomaticProvider']) as provider, \
            GEO['CatalogServer']((ADDRESS, 443), GEO['Catalog']) as geo:
        provider.context, provider.agent = context(), HTTPS['DEFAULT_AGENT']
        provider.steps = list(live_feed if traffic else LAB['responses']())
        provider.unexpected = False
        geo.expected_host, geo.context = HOST, context()
        geo.context.sni_callback = geo.check_name
        geo.provider, geo.remaining, geo.files, geo.unexpected = provider, paths, files, False
        geo.started, geo.release, geo.finished = threading.Event(), threading.Event(), threading.Event()
        key = CERT.with_suffix('.key')
        if not traffic:
            key.unlink()
        try:
            with serve(provider), serve(geo):
                try:
                    yield geo
                finally:
                    geo.release.set()
        finally:
            if traffic:
                key.unlink(missing_ok=True)
        require(not provider.steps and not provider.unexpected)
        geo.check_downloads()


def get(resource, *, token_path=None):
    connection = http.client.HTTPConnection('127.0.0.1', 27841, timeout=2)
    try:
        token = (token_path or Path(os.environ['VELUM_TOKEN_FILE'])).read_text().strip()
        connection.request('GET', '/v1/' + resource, headers={'Authorization': 'Bearer ' + token})
        reply = connection.getresponse()
        require(reply.status == 200)
        return json.load(reply)
    except ConnectionRefusedError:
        return {}
    finally:
        connection.close()


def idle():
    status = get('status')
    return status.get('state') == 'disconnected' and status.get('connectionPending') is False


def inventory(ready):
    rows = get('geodata')['entries']
    installed = {row['id']: row['installedSha256'] for row in rows if row['installed']}
    return (len(rows) == CATALOG['TOTAL'] and len({row['id'] for row in rows}) == len(rows)
            and all(not row.get('localError') and not row['updateAvailable'] for row in rows)
            and installed == (CATALOG['PINS'] if ready else {}))
