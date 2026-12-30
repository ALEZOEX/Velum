"""Private XHTTP/REALITY endpoint and packet witnesses for the packaged GTK lab."""
import base64
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
from urllib.parse import parse_qs, parse_qsl, urlencode, urlsplit

SCRIPTS = Path(__file__).resolve().parents[1]
UI = runpy.run_path(str(SCRIPTS / 'test-linux-desktop-ui.py'))
NETWORK = runpy.run_path(str(SCRIPTS / 'test-linux-network.py'))
require, wait, process = UI['require'], UI['wait'], UI['process']
snapshot = NETWORK['routing_snapshot']
IP = '/usr/sbin/ip' if Path('/usr/sbin/ip').exists() else '/usr/bin/ip'
DIRECT, GATEWAY, TARGET = '198.18.0.1', '198.18.0.2', '198.19.0.2'
CERT = Path('/run/ui/test.pem')


def identities(binary):
    """Run the same pinned key generator as the standalone network lab."""
    UI['check_isolation']()
    require(os.getpid() == 1 and binary == binary.resolve()
            and binary.parts[:2] == ('/', 'tmp'), 'expected unpacked private bundle')
    core = binary.parent / 'bin/sing-box'
    require(core.is_file() and core.resolve() == core, 'missing private sing-box')
    pair = command(core, 'generate', 'reality-keypair').decode().splitlines()
    keys = dict(line.split(': ', 1) for line in pair)
    require(all(re.fullmatch('[A-Za-z0-9_-]{43}', keys.get(k, ''))
                for k in ('PublicKey', 'PrivateKey')), 'invalid ephemeral key pair')
    return keys['PublicKey'], keys['PrivateKey']


OUTSIDE_PORT = 18443


def _auto_witnesses(auto, rows, links, compact):
    # All but one member refuse TCP. The reachable control is deliberately
    # outside the provider selector and must receive zero attempts.
    require(len(rows) == len(links) == 187 and len(compact) == 4, 'changed Auto fixture')
    last = auto['outbounds'].pop(len(rows) - 1)
    require(last['tag'] == 'node-partner-187', 'wrong control removed from Auto')
    for index, row in enumerate(rows):
        if index == 1:  # Existing XHTTP/REALITY listener, South002.
            continue
        outside = index == len(rows) - 1
        host, port = (DIRECT, OUTSIDE_PORT) if outside else ('192.0.2.1', 18444)
        targets = [row['outbounds'][0]]
        if not outside:
            targets.append(auto['outbounds'][index])
        for node in targets:
            endpoint, = node['settings']['vnext']
            require((endpoint['address'], endpoint['port']) == ('192.0.2.1', 443),
                    'unexpected endpoint in offline Auto fixture')
            endpoint.update(address=host, port=port)
        links[index] = links[index].replace('@192.0.2.1:443?', f'@{host}:{port}?')
        if index < len(compact):
            compact[index] = compact[index].replace('@192.0.2.1:443?', f'@{host}:{port}?')


def live_feed(lab, public, *, auto_probe=False, alias_refresh=False):
    # Xray uses its own CA set. Keep the synthetic TLS profiles as-is except
    # for the actual lab endpoint, authenticated using ephemeral REALITY keys.
    # Update the compact link, the standalone JSON and the Auto member alike.
    first, full = lab['responses']()
    auto, *rows = json.loads(full[1])
    require(rows[1]['remarks'] == 'South002', 'changed test fixture')
    for outbound in (rows[1]['outbounds'][0], auto['outbounds'][1]):
        stream = outbound['streamSettings']
        require(stream.pop('tlsSettings') == {'serverName': 'front2.invalid'}, 'wrong SNI')
        stream.update(security='reality', realitySettings=dict(
            serverName='front2.invalid', publicKey=public, shortId='abcd', fingerprint='chrome'))
    links = lab['LINKS'].copy()
    links[1] = links[1].replace('security=tls', 'security=reality').replace(
        '&mode=', f'&fp=chrome&pbk={public}&sid=abcd&mode=')
    if alias_refresh:
        for outbound in (rows[1]['outbounds'][0], auto['outbounds'][1]):
            settings = outbound['streamSettings']['xhttpSettings']
            require(settings == dict(path='/stream', host='edge.invalid', mode='stream-up'),
                    'changed live XHTTP settings')
            del settings['mode'], settings['path']
        links[1] = links[1].replace('&mode=stream-up&path=%2Fstream', '')
    compact = base64.b64decode(first[1]).decode().splitlines()
    compact[1] = links[1]
    # A provider may emit defaults in its short links and omit them in JSON.
    # Leave the live transport and all four SNI names unchanged here.
    require(rows[3]['remarks'] == 'South004', 'changed fourth test profile')
    for outbound in (rows[3]['outbounds'][0], auto['outbounds'][3]):
        settings = outbound['streamSettings']['xhttpSettings']
        require(settings == dict(path='/stream', host='edge.invalid', mode='stream-up'),
                'changed fourth XHTTP settings')
        del settings['mode'], settings['path']
    short = urlsplit(compact[3])
    fields = dict(parse_qsl(short.query, strict_parsing=True))
    fields.update(mode='auto', path='/')
    # Keep the canonical URI for comparison with the saved Xray profile.
    # Only the HTTPS compact response uses the alternative TLS spelling.
    wire = dict(fields, flow='')
    wire['serverName'] = wire.pop('sni')
    compact[3] = short._replace(query=urlencode(wire)).geturl()
    del fields['mode'], fields['path']
    links[3] = short._replace(query=urlencode(fields)).geturl()
    if auto_probe:
        _auto_witnesses(auto, rows, links, compact)
    return links, ((200, base64.b64encode('\n'.join(compact).encode()), None),
                   (200, json.dumps([auto, *rows], indent=2, ensure_ascii=False).encode(), None))


def port_response(links, full):
    # Move the chosen row as well, so keeping a stale index cannot pass.
    auto, *rows = json.loads(full[1])
    updated = links.copy()
    for outbound in (rows[1]['outbounds'][0], auto['outbounds'][1]):
        endpoint, = outbound['settings']['vnext']
        require(endpoint['port'] == 443, 'unexpected original port')
        endpoint['port'] = 8443
    updated[1] = updated[1].replace(':443?', ':8443?')
    require(updated[1] != links[1], 'unchanged selected link')
    rows[1], rows[3] = rows[3], rows[1]
    updated[1], updated[3] = updated[3], updated[1]
    return updated, (200, json.dumps([auto, *rows], ensure_ascii=False).encode(), None)


def alias_response(links, full, *, renamed=False):
    # Explicit defaults for both the standalone row and the Auto transport.
    auto, *rows = json.loads(full[1])
    for outbound in (rows[1]['outbounds'][0], auto['outbounds'][1]):
        settings = outbound['streamSettings']['xhttpSettings']
        require(settings == dict(host='edge.invalid'), 'expected omitted XHTTP defaults')
        settings.update(mode='auto', path='/')
    updated = links.copy()
    updated[1] = updated[1].replace('&host=', '&mode=auto&path=%2F&host=')
    if renamed:
        require(auto['outbounds'][1]['tag'] == 'node-own-002' and rows[1]['remarks'] == 'South002',
                'unexpected Auto tag or selected server')
        auto['outbounds'][1]['tag'] = 'node-renamed'
        rows[1]['remarks'] = 'SouthRenamed'
        updated[1] = updated[1].partition('#')[0] + '#SouthRenamed'
        require(len(updated) == len(rows) == 187
                and len({link.partition('#')[0] for link in updated}) == 187
                and '&mode=auto&path=%2F&host=' in updated[1] and '&sni=front2.invalid&' in updated[1],
                'renamed server must have a unique transport, explicit defaults and original SNI')
        # Neither the first profile nor the old selected index may match.
        rows[1], rows[2] = rows[2], rows[1]
        updated[1], updated[2] = updated[2], updated[1]
    else:
        rows.insert(1, dict(rows[1], remarks='SouthAlias'))
        updated.insert(1, updated[1].partition('#')[0] + '#SouthAlias')
    return updated, (200, json.dumps([auto, *rows], indent=2, ensure_ascii=False).encode(), None)


def server_config(link, private, *, alias_refresh=False):
    url = urlsplit(link)
    query = parse_qs(url.query, strict_parsing=True)
    public = query.pop('pbk', [])
    require(url.scheme == 'vless' and url.hostname == '192.0.2.1' and url.port == 443
            and url.fragment == 'South002' and url.username and not url.password
            and len(public) == 1 and re.fullmatch('[A-Za-z0-9_-]{43}', public[0])
            and query == {
                'type': ['xhttp'], 'security': ['reality'], 'encryption': ['none'],
                'fp': ['chrome'], 'sid': ['abcd'],
                'sni': ['front2.invalid'], 'host': ['edge.invalid'],
                **({} if alias_refresh else dict(mode=['stream-up'], path=['/stream']))},
            'unexpected desktop transport')
    tls = dict(dest='127.0.0.1:9443', serverNames=['front2.invalid'], privateKey=private, shortIds=['abcd'])
    stream = dict(network='xhttp', security='reality', realitySettings=tls,
                  xhttpSettings=dict(path='/' if alias_refresh else '/stream', host='edge.invalid', mode='auto'))
    inbound = dict(listen=url.hostname, port=url.port, protocol='vless', streamSettings=stream,
                   settings=dict(clients=[dict(id=url.username)], decryption='none'))
    rules = [dict(action='allow', ip=[TARGET + '/32'], port='8080')]
    return dict(log=dict(loglevel='none'), inbounds=[inbound],
                outbounds=[dict(protocol='freedom', settings=dict(finalRules=rules))])


def peer_namespace(child):
    root = Path(f'/proc/{child.pid}/ns')
    require(child.pid > 1 and child.poll() is None
            and all((root / name).samefile('/proc/self/ns/' + name)
                    for name in ('pid', 'mnt', 'user')), 'unexpected peer process')
    if (root / 'net').samefile('/proc/self/ns/net'):
        return False  # unshare has not run yet
    with (root / 'net').open('rb') as ns:
        owner = fcntl.ioctl(ns, 0xb701)  # NS_GET_USERNS
        try:
            require(os.path.samestat(os.fstat(owner), Path('/proc/self/ns/user').stat()),
                    'unexpected peer network namespace owner')
        finally:
            os.close(owner)
    return True


def command(*args):
    return subprocess.check_output(args, timeout=5, stderr=subprocess.DEVNULL)


def configure(peer):
    wait(peer, 'private peer namespace', lambda: peer_namespace(peer))
    remote = ['nsenter', '-t', str(peer.pid), '-n', '--']
    command(IP, 'link', 'add', 'lab0', 'type', 'veth', 'peer', 'name', 'lab1')
    command(IP, 'link', 'set', 'lab1', 'netns', str(peer.pid))
    for dev in ('lo', 'lab1'):
        command(*remote, IP, 'link', 'set', dev, 'up')
    for addr in ('192.0.2.1', TARGET):
        command(*remote, IP, 'addr', 'add', addr + '/32', 'dev', 'lo')
    command(*remote, IP, 'addr', 'add', GATEWAY + '/30', 'dev', 'lab1')
    command(IP, 'link', 'set', 'lab0', 'up')
    command(IP, 'addr', 'add', DIRECT + '/30', 'dev', 'lab0')
    command(IP, 'route', 'add', 'default', 'via', GATEWAY)
    wait(peer, 'veth address stability',
         lambda: b'tentative' not in command(IP, '-6', 'addr', 'show', 'dev', 'lab0'))
    return remote


# The echo process owns a private receipt journal. Commit each record before
# replying so the controller can check the entire history without a sleep.
ECHO = """
import select, socket, sys
tcp = socket.socket()
udp = socket.socket(type=socket.SOCK_DGRAM)
for sock in (tcp, udp):
    sock.bind((sys.argv[1], 8080))
tcp.listen()
with open(sys.argv[2], 'x', buffering=1) as journal:
    while True:
        for sock in select.select([tcp, udp], [], [])[0]:
            if sock is udp:
                data, peer = udp.recvfrom(256)
                print('udp', data.hex(), peer[0], file=journal)
                udp.sendto(data, peer)
            else:
                conn, peer = tcp.accept()
                with conn:
                    conn.settimeout(8)
                    data = conn.recv(16, socket.MSG_WAITALL)
                    print('tcp', data.hex(), peer[0], file=journal)
                    conn.sendall(data)
"""

CLIENT = """
import os, socket, sys
address, proto, nonce = sys.argv[1:]
if not os.path.samefile('/proc/self/exe', sys.executable):
    sys.exit(2)
tcp = proto == 'tcp'
with socket.socket(type=socket.SOCK_STREAM if tcp else socket.SOCK_DGRAM) as sock:
    sock.settimeout(10)
    sock.connect((address, 8080))
    sock.sendall(bytes.fromhex(nonce))
    data = sock.recv(16, socket.MSG_WAITALL) if tcp else sock.recv(256)
    if data.hex() != nonce:
        sys.exit(3)
"""


class Traffic:
    def __init__(self, probe, journal, server):
        self.probe, self.journal, self.server = probe, journal, server
        self.expected = []
        self.baseline = snapshot()
        self.interfaces = socket.if_nameindex()

    def check(self, mode):
        chosen, ordinary = {'direct': (DIRECT, TARGET), 'only': (TARGET, DIRECT),
                            'provider': (TARGET, TARGET)}[mode]
        NETWORK['check_tun_routes'](TARGET, DIRECT)
        for executable, role, source in ((self.probe, 'probe', chosen),
                                         (sys.executable, 'control', ordinary)):
            for proto in ('tcp', 'udp'):
                label = f'{mode} {role} {proto}'
                nonce = secrets.token_hex(16)
                require(self.server.poll() is None, 'XHTTP peer exited')
                result = subprocess.run([executable, '-IBS', '-c', CLIENT, TARGET, proto, nonce],
                                        timeout=15, capture_output=True)
                if result.returncode:
                    flags = [code for code in ('TimeoutError', 'ConnectionRefusedError',
                             'ConnectionResetError', 'BrokenPipeError', 'OSError')
                             if code.encode() in result.stderr]
                    print('Failed echo', label, result.returncode, flags, flush=True)
                    raise UI['Failure']('missing fresh echo for ' + label)
                self.expected.append(f'{proto} {nonce} {source}')
                received = self.journal.read_text().splitlines()
                if received != self.expected:
                    print('Unexpected receipt', label, len(received), 'expected', len(self.expected),
                          'via direct', received[-1:] == [f'{proto} {nonce} {DIRECT}'],
                          'via peer', received[-1:] == [f'{proto} {nonce} {TARGET}'], flush=True)
                    raise UI['Failure']('unexpected packet receipt for ' + label)
                print('PASS', label, 'direct' if source == DIRECT else 'proxy', flush=True)

    def clean(self):
        wait(self.server, 'desktop TUN and route cleanup',
             lambda: socket.if_nameindex() == self.interfaces and snapshot() == self.baseline)
        require(self.journal.read_text().splitlines() == self.expected, 'unexpected late receipt')


@contextmanager
def traffic(binary, link, probe, private, *, alias_refresh=False):
    UI['check_isolation']()
    require(os.getpid() == 1 and os.environ.get('XDG_RUNTIME_DIR') == '/run/ui'
            and probe == Path(UI['PROBE']) and probe.resolve() == probe
            and not os.path.lexists(probe), 'expected private desktop traffic lab')
    xray = binary.parent / 'bin/xray'
    for path in (binary, xray, CERT, CERT.with_suffix('.key')):
        require(path.is_absolute() and path.parts[1] in ('tmp', 'run')
                and path.resolve() == path and path.is_file(), 'missing private traffic fixture')
    config = server_config(link, private, alias_refresh=alias_refresh)
    with process('unshare', '--net', '--', 'sleep', 'infinity') as peer:
        remote = configure(peer)
        shutil.copyfile(sys.executable, probe)
        probe.chmod(0o700)
        with tempfile.TemporaryDirectory(dir='/run/ui') as directory:
            journal = Path(directory) / 'receipts'
            path = Path(directory) / 'server.json'
            path.write_text(json.dumps(config))
            with process(*remote, 'openssl', 's_server', '-quiet', '-alpn', 'h2,http/1.1',
                         '-accept', '127.0.0.1:9443', '-cert', CERT,
                         '-key', CERT.with_suffix('.key')) as tls, \
                    process(*remote, sys.executable, '-IBS', '-c', ECHO, TARGET, journal) as echo, \
                    process(*remote, xray, 'run', '-c', path) as server:
                wait(echo, 'TCP and UDP listeners', journal.exists)
                wait(tls, 'REALITY handshake target', lambda: any(
                    row.split()[1:4] == ['0100007F:24E3', '00000000:0000', '0A']
                    for row in Path(f'/proc/{peer.pid}/net/tcp').read_text().splitlines()))
                wait(server, 'XHTTP REALITY listener', lambda: any(
                    row.split()[1:4] == ['010200C0:01BB', '00000000:0000', '0A']
                    for row in Path(f'/proc/{peer.pid}/net/tcp').read_text().splitlines()))
                yield Traffic(probe, journal, server)
