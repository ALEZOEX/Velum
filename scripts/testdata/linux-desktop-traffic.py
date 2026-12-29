"""Private XHTTP/TLS endpoint and packet witnesses for the packaged GTK lab."""
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import runpy
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
from urllib.parse import parse_qs, urlsplit

SCRIPTS = Path(__file__).resolve().parents[1]
UI = runpy.run_path(str(SCRIPTS / 'test-linux-desktop-ui.py'))
NETWORK = runpy.run_path(str(SCRIPTS / 'test-linux-network.py'))
require, wait, process = UI['require'], UI['wait'], UI['process']
snapshot = NETWORK['routing_snapshot']
IP = '/usr/sbin/ip' if Path('/usr/sbin/ip').exists() else '/usr/bin/ip'
DIRECT, GATEWAY, TARGET = '198.18.0.1', '198.18.0.2', '198.19.0.2'
CERT = Path('/run/ui/test.pem')


def server_config(link):
    url = urlsplit(link)
    require(url.scheme == 'vless' and url.hostname == '192.0.2.1' and url.port == 443
            and url.fragment == 'South002' and url.username and not url.password
            and parse_qs(url.query, strict_parsing=True) == {
                'type': ['xhttp'], 'security': ['tls'], 'encryption': ['none'],
                'sni': ['front2.invalid'], 'mode': ['stream-up'],
                'path': ['/stream'], 'host': ['edge.invalid']}, 'unexpected desktop transport')
    tls = dict(certificateFile=str(CERT), keyFile=str(CERT.with_suffix('.key')))
    stream = dict(network='xhttp', security='tls', tlsSettings=dict(certificates=[tls]),
                  xhttpSettings=dict(path='/stream', host='edge.invalid', mode='auto'))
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
                require(result.returncode == 0, 'missing fresh echo for ' + label)
                self.expected.append(f'{proto} {nonce} {source}')
                require(self.journal.read_text().splitlines() == self.expected,
                        'unexpected packet receipt for ' + label)
                print('PASS', label, 'direct' if source == DIRECT else 'proxy', flush=True)

    def clean(self):
        wait(self.server, 'desktop TUN and route cleanup',
             lambda: socket.if_nameindex() == self.interfaces and snapshot() == self.baseline)
        require(self.journal.read_text().splitlines() == self.expected, 'unexpected late receipt')


@contextmanager
def traffic(binary, link, probe):
    UI['check_isolation']()
    require(os.getpid() == 1 and os.environ.get('XDG_RUNTIME_DIR') == '/run/ui'
            and probe == Path(UI['PROBE']) and probe.resolve() == probe
            and not os.path.lexists(probe), 'expected private desktop traffic lab')
    xray = binary.parent / 'bin/xray'
    for path in (binary, xray, CERT, CERT.with_suffix('.key')):
        require(path.is_absolute() and path.parts[1] in ('tmp', 'run')
                and path.resolve() == path and path.is_file(), 'missing private traffic fixture')
    config = server_config(link)
    with process('unshare', '--net', '--', 'sleep', 'infinity') as peer:
        remote = configure(peer)
        shutil.copyfile(sys.executable, probe)
        probe.chmod(0o700)
        with tempfile.TemporaryDirectory(dir='/run/ui') as directory:
            journal = Path(directory) / 'receipts'
            path = Path(directory) / 'server.json'
            path.write_text(json.dumps(config))
            with process(*remote, sys.executable, '-IBS', '-c', ECHO, TARGET, journal) as echo, \
                    process(*remote, xray, 'run', '-c', path) as server:
                wait(echo, 'TCP and UDP listeners', journal.exists)
                wait(server, 'XHTTP TLS listener', lambda: any(
                    row.split()[1:4] == ['010200C0:01BB', '00000000:0000', '0A']
                    for row in Path(f'/proc/{peer.pid}/net/tcp').read_text().splitlines()))
                yield Traffic(probe, journal, server)
