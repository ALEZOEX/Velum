"""Destructive fixture: run only inside the disposable QEMU VM wrapper."""
import hashlib
import json
import os
import pwd
import runpy
import secrets
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from contextlib import ExitStack
from pathlib import Path
from xml.etree import ElementTree

BUNDLE = Path('/mnt/velum-f2/bundle')
BASE = Path('/usr/local/lib/velum')
UNIT = Path('/etc/systemd/system/velum.service')
OWNER_UNITS = (UNIT.with_name('velum-owner.socket'), UNIT.with_name('velum-owner.service'))
OWNER_SOCKET = Path('/run/velum-owner/lookup.sock')
OWNER_DIRECT, OWNER_GATEWAY, OWNER_TARGET = '198.18.0.1', '198.18.0.2', '198.19.0.2'
POLICY = Path('/usr/share/polkit-1/actions/app.velum.service.policy')
CONFIG = Path('/etc/velum')
RUNTIME = Path('/run/velum-tun')
TUN = Path('/sys/class/net/velum0')
HAS_XRAY = (BUNDLE / 'bin/xray').is_file()
VISION = ('vless://00000000-0000-4000-8000-000000000001@192.0.2.2:443?security=reality'
          '&sni=example.com&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd&flow=xtls-rprx-vision')
XHTTP = ('vless://00000000-0000-4000-8000-000000000001@192.0.2.3:443?security=reality'
         '&sni=example.com&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd'
         '&type=xhttp&path=%2Fxhttp-test&mode=auto&fp=chrome')


def run(*args, check=True):
    print('VM command:', args, flush=True)
    p = subprocess.run(args, check=False, text=True, capture_output=True)
    if check and p.returncode:
        raise RuntimeError(f'{args}: {p.returncode}: {p.stdout} {p.stderr}')
    return p.stdout.strip()


def require_disposable_vm():
    if not __debug__ or os.geteuid() != 0 or os.environ.get('VELUM_DISPOSABLE_VM') != '1':
        raise RuntimeError('Run only via the disposable VM wrapper with assertions enabled')
    if (run('systemd-detect-virt', '--vm') not in ('kvm', 'qemu')
            or Path('/run/velum-f2-disposable').read_text().strip() != 'no-host-network'
            or Path(__file__).resolve().parent != BUNDLE.parent or not BUNDLE.parent.is_mount()
            or not os.statvfs(BUNDLE.parent).f_flag & os.ST_RDONLY
            or {p.name for p in Path('/sys/class/net').iterdir()} != {'lo'}):
        raise RuntimeError('Expected an isolated QEMU guest with loopback only')
    for path in (BASE, CONFIG, UNIT, POLICY, *OWNER_UNITS, OWNER_SOCKET):
        if path.exists() or path.is_symlink():
            raise RuntimeError(f'Unexpected pre-existing state: {path}')


def wait(check):
    end = time.monotonic() + 20
    while time.monotonic() < end:
        try:
            if check():
                return
        except (OSError, ValueError):
            pass
        time.sleep(.1)
    raise RuntimeError('VM operation timed out')


def snapshot():
    rows = []
    for family in ('-4', '-6'):
        for kind in ('rule', 'route'):
            args = ['ip', '-j', '-N', family, kind, 'show']
            if kind == 'route':
                args += ['table', 'all']
            rows += [kind + family + json.dumps(r, sort_keys=True) for r in json.loads(run(*args))]
    return sorted(rows)


def prepare_network():
    run('ip', 'link', 'add', 'f2uplink', 'type', 'dummy')
    run('ip', 'link', 'set', 'f2uplink', 'up')
    for fam, address in [('-4', '192.0.2.1/24'), ('-6', 'fd00:2::1/64')]:
        args = ['ip', fam, 'addr', 'add', address, 'dev', 'f2uplink']
        if fam == '-6':
            args += ['nodad']
        run(*args)
        run('ip', fam, 'route', 'add', 'default', 'dev', 'f2uplink')
        run('ip', fam, 'rule', 'add', 'pref', '9000', 'table', '2022')
    for fam, prefix in [('-4', '198.51.100.0/24'), ('-6', 'fd00:51::/64')]:
        run('ip', fam, 'route', 'add', prefix, 'dev', 'f2uplink', 'table', '2022')
    return snapshot()


def gui_token():
    run('useradd', '--create-home', 'velumtest')
    user = pwd.getpwnam('velumtest')
    path = Path(user.pw_dir) / 'token'
    path.write_text(secrets.token_hex(32) + '\n')
    path.chmod(0o600)
    os.chown(path, user.pw_uid, user.pw_gid)
    return user, path


def check_install(user, token_file):
    assert run('systemctl', 'is-enabled', 'velum.service') == 'enabled'
    assert run('systemctl', 'is-active', 'velum.service') == 'active'
    assert run('systemctl', 'show', '-p', 'FragmentPath', '--value', 'velum.service') == str(UNIT)
    assert ' --interface f2uplink\n' in UNIT.read_text()
    assert POLICY.read_bytes() == (BUNDLE / 'packaging/linux/app.velum.service.policy').read_bytes()
    assert (CONFIG / 'token').read_bytes() == token_file.read_bytes()
    assert json.loads((BASE / 'manifest.json').read_text())['gui_uid'] == user.pw_uid
    assert (BASE / 'xray').exists() == HAS_XRAY
    for path, mode in [(CONFIG, 0o700), (CONFIG / 'token', 0o600), (UNIT, 0o644),
                       (POLICY, 0o644), (BASE, 0o755), (RUNTIME, 0o700)]:
        info = path.lstat()
        assert info.st_uid == 0 and stat.S_IMODE(info.st_mode) == mode, path


def journal():
    files = list(RUNTIME.glob('net-*/journal.json'))
    assert len(files) == 1, files
    return files[0]


def invocation():
    value = run('systemctl', 'show', 'velum.service', '-p', 'InvocationID', '--value')
    assert value
    return value


def kill_cgroup():
    # Stop every process first, then kill the cgroup. No Go defer can run.
    run('systemctl', 'kill', '--kill-whom=all', '--signal=SIGSTOP', 'velum.service')
    run('systemctl', 'kill', '--kill-whom=all', '--signal=SIGKILL', 'velum.service')


def unpack_package(archive, directory=Path('/opt/Velum QA')):
    directory.mkdir(mode=0o755)
    with tarfile.open(archive, 'r:gz') as package:
        for member in package:
            if not (member.isfile() or member.isdir()) or Path(member.name).parts[:1] != ('bundle',):
                raise RuntimeError(f'Unexpected package entry: {member.name}')
        package.extractall(directory, filter='data')
    bundle = directory / 'bundle'
    assert (bundle / 'velum').is_file()
    return bundle


def service_api(token):
    http = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def api(path, body=None):
        req = urllib.request.Request('http://127.0.0.1:27841/v1/' + path,
            data=None if body is None else json.dumps(body).encode(),
            headers={'Authorization': 'Bearer ' + token, 'Content-Type': 'application/json'})
        try:
            with http.open(req, timeout=20) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            raise RuntimeError(f'{path}: HTTP {error.code}: {error.read()!r}') from error

    return api


def check_owner_socket():
    for unit in OWNER_UNITS:
        assert run('systemctl', 'show', '-p', 'FragmentPath', '--value', unit.name) == str(unit)
        info = unit.lstat()
        assert stat.S_ISREG(info.st_mode) and info.st_uid == 0 and stat.S_IMODE(info.st_mode) == 0o644
    assert run('systemctl', 'is-active', 'velum-owner.socket') == 'active'
    directory = OWNER_SOCKET.parent.lstat()
    assert stat.S_ISDIR(directory.st_mode) and directory.st_uid == 0 and stat.S_IMODE(directory.st_mode) == 0o700
    info = OWNER_SOCKET.lstat()
    assert stat.S_ISSOCK(info.st_mode) and info.st_uid == 0 and stat.S_IMODE(info.st_mode) == 0o600
    rows = [line.split() for line in Path('/proc/net/unix').read_text().splitlines()
            if line.endswith(' ' + str(OWNER_SOCKET)) and line.split()[3] == '00010000']
    assert len(rows) == 1 and rows[0][4] == '0005', rows  # SOCK_SEQPACKET


def check_service_identity(unit, uid, capabilities):
    pid = int(run('systemctl', 'show', unit, '-p', 'MainPID', '--value'))
    assert pid > 1, unit
    status = dict(row.split(':', 1) for row in Path(f'/proc/{pid}/status').read_text().splitlines())
    assert list(map(int, status['Uid'].split())) == [uid] * 4, unit
    for field in ('CapEff', 'CapPrm', 'CapBnd'):
        assert int(status[field], 16) == capabilities, (unit, field, status[field])


def check_owner_removed():
    for path in (*OWNER_UNITS, OWNER_SOCKET):
        assert not path.exists() and not path.is_symlink(), path
    for unit in OWNER_UNITS:
        assert run('systemctl', 'show', unit.name, '-p', 'LoadState', '--value') == 'not-found'


def check_previous_owner(installer, manifest, user, unit):
    """Derive expectations from the pinned input, never from leftover VM files."""
    features = [marker in installer for marker in
                (b'velum-owner.socket', b'velum-owner.service', b'VELUM_OWNER_UID=')]
    if any(features):
        assert all(features), 'Unrecognized owner support in upgrade source'
        assert manifest['gui_gid'] == user.pw_gid
        assert f'Environment=VELUM_OWNER_UID={user.pw_uid}\n' in unit
        check_owner_socket()
    else:
        assert 'VELUM_OWNER_UID=' not in unit
        check_owner_removed()


# Commit each receipt in the private peer before replying. The client cannot
# produce a passing result by reporting a local address or an old response.
OWNER_DIRECT6, OWNER_GATEWAY6, OWNER_TARGET6 = 'fd00:18::1', 'fd00:18::2', 'fd00:19::2'

OWNER_ECHO = """
import select, socket, sys
listeners = []
for target in sys.argv[2:]:
    family = socket.AF_INET6 if ':' in target else socket.AF_INET
    for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
        sock = socket.socket(family, kind)
        sock.bind((target, 8080))
        if kind == socket.SOCK_STREAM:
            sock.listen()
        listeners.append(sock)
with open(sys.argv[1], 'x', buffering=1) as log:
    while True:
        for sock in select.select(listeners, [], [])[0]:
            if sock.type == socket.SOCK_DGRAM:
                data, peer = sock.recvfrom(256)
                print('udp', data.hex(), peer[0], file=log)
                sock.sendto(data, peer)
            else:
                conn, peer = sock.accept()
                with conn:
                    conn.settimeout(8)
                    data = conn.recv(16, socket.MSG_WAITALL)
                    print('tcp', data.hex(), peer[0], file=log)
                    conn.sendall(data)
"""

OWNER_CLIENT = """
import os, socket, sys
uid, target, proto, nonce = sys.argv[1:]
assert os.geteuid() == int(uid) != 0 and os.path.samefile('/proc/self/exe', sys.executable)
tcp = proto == 'tcp'
family = socket.AF_INET6 if ':' in target else socket.AF_INET
with socket.socket(family, socket.SOCK_STREAM if tcp else socket.SOCK_DGRAM) as sock:
    sock.settimeout(10)
    sock.connect((target, 8080))
    sock.sendall(bytes.fromhex(nonce))
    data = sock.recv(16, socket.MSG_WAITALL) if tcp else sock.recv(256)
    assert data.hex() == nonce
"""


def process_request(uri, probe, mode):
    selected = mode == 'only'
    settings = dict(mode='tun', interface='owner0')
    request = dict(uri=uri, settings=settings, exclusions=[])
    if mode == 'excluded':
        request['exclusions'] = [OWNER_TARGET + '/32', OWNER_TARGET6 + '/128']
        return request
    fallback = 'direct' if selected else 'proxy'
    rules = [dict(type='protocol', value=p, action=fallback) for p in ('tcp', 'udp')]
    if mode != 'proxy':
        value = probe.name if mode == 'name' else str(probe)
        rules.insert(0, dict(type='process', value=value, action='proxy' if selected else 'direct'))
        request.update(requireLinuxTunUdpLease=True, requireLinuxTunUdpLeaseVersion=2)
    if selected:
        request['requireProcessRouteGuard'] = True
    request['profileSource'] = '0123456789abcdef'
    settings.update(routeMode='rules', rules=rules)
    return request


UDP_CLIENT = """
import json, os, socket, sys, time
uid, target, prefix, count = sys.argv[1:]
assert os.geteuid() == int(uid) != 0 and os.path.samefile('/proc/self/exe', sys.executable)
family = socket.AF_INET6 if ':' in target else socket.AF_INET
samples = []
with socket.socket(family, socket.SOCK_DGRAM) as sock:
    sock.connect((target, 8080))
    sock.settimeout(1)
    start = time.monotonic()
    for seq in range(int(count)):
        payload = bytes.fromhex(prefix) + seq.to_bytes(4, 'big')
        sent = time.monotonic()
        sock.sendall(payload)
        try:
            reply = sock.recv(256)
        except TimeoutError:
            continue
        elapsed = time.monotonic() - sent
        assert reply == payload, (seq, reply.hex())
        samples.append(round(elapsed * 1e6))
        time.sleep(max(0, .020 - elapsed))
    print(json.dumps(dict(samples=samples, durationMs=round((time.monotonic() - start) * 1000))))
"""


def service_sample():
    units = {}
    for unit in (UNIT.name, 'velum-owner.service'):
        group = Path('/sys/fs/cgroup/system.slice') / unit
        main = int(run('systemctl', 'show', '-p', 'MainPID', '--value', unit))
        members = {}
        for pid in sorted(set(map(int, (group / 'cgroup.procs').read_text().split()))):
            assert pid > 1
            proc = Path(f'/proc/{pid}')
            fields = (proc / 'stat').read_text().rsplit(')', 1)[1].split()
            members[str(pid)] = int(fields[19])
            if pid == main:
                assert (proc / 'exe').samefile(BASE / 'velumd')
                if unit == UNIT.name:
                    daemon = dict(pid=pid, startTicks=members[str(pid)], fd=len(list((proc / 'fd').iterdir())),
                                  cpuTicks=int(fields[11]) + int(fields[12]))
        assert str(main) in members, (unit, main, members)
        stats = dict(line.split() for line in (group / 'cpu.stat').read_text().splitlines())
        units[unit] = dict(mainPid=main, members=members, usageUs=int(stats['usage_usec']),
                           fd=sum(len(list(Path(f'/proc/{pid}/fd').iterdir())) for pid in members))
    return dict(daemon, units=units, totalFd=sum(unit['fd'] for unit in units.values()),
                socketInode=OWNER_SOCKET.lstat().st_ino)


def udp_series(user, exe, target, source, receipts, expected, label):
    count = 80
    prefix = secrets.token_hex(12)
    # The preceding single echo exercises socket activation before sampling.
    check_owner_socket()
    before = service_sample()
    client = subprocess.run(['runuser', '-u', user.pw_name, '--', exe, '-IBS', '-c', UDP_CLIENT,
                             str(user.pw_uid), target, prefix, str(count)],
                            check=True, timeout=8, stdout=subprocess.PIPE, text=True)
    after = service_sample()
    check_owner_socket()
    assert before['socketInode'] == after['socketInode']
    usage = 0
    for name, first in before['units'].items():
        last = after['units'][name]
        assert first['mainPid'] == last['mainPid'] and first['members'] == last['members'], name
        assert last['usageUs'] >= first['usageUs'], name
        usage += last['usageUs'] - first['usageUs']
    assert (before['pid'], before['startTicks']) == (after['pid'], after['startTicks'])
    cpu = after['cpuTicks'] - before['cpuTicks']
    assert cpu >= 0
    report = json.loads(client.stdout)
    samples = sorted(report.pop('samples'))
    expected.extend(f'udp {prefix}{seq:08x} {source}' for seq in range(count))
    observed = receipts.read_text().splitlines()
    report.update(sent=count, lost=count - len(samples), before=before, after=after,
                  totalCpuMs=usage / 1000, totalFdDelta=after['totalFd'] - before['totalFd'],
                  cpuMs=1000 * cpu / os.sysconf('SC_CLK_TCK'))
    if samples:
        report.update(p50Us=samples[(len(samples)-1)//2], p95Us=samples[(95*len(samples)-1)//100],
                      maxUs=samples[-1])
    assert observed == expected and not report['lost'], (label, report, observed[-1:], expected[-1])
    return dict(report, source=observed[-1].split()[-1])


def udp_inodes():
    # Guest network namespace only. A socket held in another process after
    # disconnect may outlive the core that originally opened it.
    return {row.split()[9] for name in ('udp', 'udp6')
            for row in (Path('/proc/net') / name).read_text().splitlines()[1:]}


def track_children(sample, children, sockets):
    main = sample['units'][UNIT.name]
    active = udp_inodes()
    pids = main['members'].keys() - {str(main['mainPid'])}
    assert pids, 'Missing core cgroup members'
    for pid in pids:
        children.add((pid, main['members'][pid]))
        for descriptor in Path('/proc', pid, 'fd').iterdir():
            try:
                target = os.readlink(descriptor)
            except FileNotFoundError:
                continue  # a transient descriptor closed during enumeration
            if target.startswith('socket:[') and target[8:-1] in active:
                sockets.add(target[8:-1])


def released(sample, children, sockets):
    for group in sample['units'].values():
        if set(group['members']) != {str(group['mainPid'])}:
            return False
    for pid, start in children:
        try:
            fields = Path('/proc', pid, 'stat').read_text().rsplit(')', 1)[1].split()
        except FileNotFoundError:
            continue
        if int(fields[19]) == start:
            return False
    return not sockets.intersection(udp_inodes())


def process_traffic(api, user, series=None):
    # Both GUI package and raw bundle execute this after the installed helper
    # has reinstalled the service. Keep the recovery fixture's dummy link intact.
    check_owner_socket()
    check_service_identity('velum.service', 0, (1 << 12) | (1 << 13))  # NET_ADMIN, NET_RAW
    before = snapshot()
    probe = Path(user.pw_dir) / 'velum-probe'
    assert user.pw_uid != 0 and not os.path.lexists(probe)
    peer = 'owner-peer'
    remote = ['ip', 'netns', 'exec', peer]
    with ExitStack() as stack:
        folder = Path(stack.enter_context(tempfile.TemporaryDirectory(dir='/run')))
        receipts = folder / 'receipts'
        with open(sys.executable, 'rb') as binary, probe.open('xb') as copy:
            stack.callback(probe.unlink)
            shutil.copyfileobj(binary, copy)
            os.fchmod(copy.fileno(), 0o700)
            os.fchown(copy.fileno(), user.pw_uid, user.pw_gid)
        assert not probe.samefile(sys.executable)
        run('ip', 'netns', 'add', peer)
        stack.callback(run, 'ip', 'netns', 'del', peer)
        run('ip', 'link', 'add', 'owner0', 'type', 'veth', 'peer', 'name', 'owner1', 'netns', peer)
        stack.callback(run, 'ip', 'link', 'del', 'owner0')
        run('ip', '-n', peer, 'link', 'set', 'lo', 'up')
        run('ip', '-n', peer, 'link', 'set', 'owner1', 'up')
        run('ip', '-n', peer, 'addr', 'add', OWNER_TARGET + '/32', 'dev', 'lo')
        run('ip', '-n', peer, 'addr', 'add', OWNER_GATEWAY + '/30', 'dev', 'owner1')
        run('ip', 'link', 'set', 'owner0', 'up')
        run('ip', 'addr', 'add', OWNER_DIRECT + '/30', 'dev', 'owner0')
        run('ip', 'route', 'add', OWNER_TARGET + '/32', 'via', OWNER_GATEWAY)
        run('ip', '-n', peer, '-6', 'addr', 'add', OWNER_TARGET6 + '/128', 'dev', 'lo', 'nodad')
        run('ip', '-n', peer, '-6', 'addr', 'add', OWNER_GATEWAY6 + '/64', 'dev', 'owner1', 'nodad')
        run('ip', '-6', 'addr', 'add', OWNER_DIRECT6 + '/64', 'dev', 'owner0', 'nodad')
        run('ip', '-6', 'route', 'add', OWNER_TARGET6 + '/128', 'via', OWNER_GATEWAY6)
        wait(lambda: 'tentative' not in run('ip', '-6', 'addr', 'show', 'dev', 'owner0'))
        baseline = snapshot()
        inbound = dict(type='shadowsocks', listen=OWNER_GATEWAY, listen_port=8388,
                       method='aes-128-gcm', password='velum-vm')
        uri = f"ss://{inbound['method']}:{inbound['password']}@{OWNER_GATEWAY}:8388"
        config = folder / 'peer.json'
        config.write_text(json.dumps(dict(inbounds=[inbound], outbounds=[dict(type='direct')])))
        children = []
        for args in ([sys.executable, '-IBS', '-c', OWNER_ECHO, receipts, OWNER_TARGET, OWNER_TARGET6],
                     [BASE / 'sing-box', 'run', '-c', config]):
            child = stack.enter_context(subprocess.Popen([*remote, *args]))
            stack.callback(child.kill)
            children.append(child)
        wait(lambda: receipts.exists() and all(':8388 ' in run(*remote, 'ss', option)
                                               for option in ('-ntl', '-nul')))
        expected, proof = [], []
        direct = (OWNER_DIRECT, OWNER_DIRECT6)
        proxy = (OWNER_TARGET, OWNER_TARGET6)
        tracked, sockets = set(), set()
        for mode, chosen, control in [('direct', direct, proxy),
                                      ('only', proxy, direct),
                                      ('name', direct, proxy),
                                      ('excluded', direct, direct),
                                      ('proxy', proxy, proxy)]:
            request = process_request(uri, probe, mode)
            for status in (api('connect', request), api('status')):
                assert status['state'] == 'running' and status['mode'] == 'tun', status
                assert status['endpoint']['interface'] == 'owner0', status
                assert status['linuxTunUdpLeaseVersion'] == 2 and status['processRouteGuard'] is True
                assert status['linuxServiceOwnerVersion'] == 1
            for version, target, probe_src, control_src in zip(('-4', '-6'), proxy, chosen, control):
                for role, exe, source in [('probe', probe, probe_src), ('control', sys.executable, control_src)]:
                    for proto in ('tcp', 'udp'):
                        label = f'{mode}-{role}-{proto}'
                        assert all(p.poll() is None for p in children), label
                        route = run('ip', version, 'route', 'get', target, 'uid', str(user.pw_uid),
                                    'ipproto', proto, 'dport', '8080')
                        assert 'dev velum0 ' in route, route
                        nonce = secrets.token_hex(16)
                        subprocess.run(['runuser', '-u', user.pw_name, '--', exe, '-IBS', '-c', OWNER_CLIENT,
                                        str(user.pw_uid), target, proto, nonce], check=True, timeout=15)
                        expected.append(f'{proto} {nonce} {source}')
                        observed = receipts.read_text().splitlines()
                        assert observed == expected, (label, observed[-1:], expected[-1])
                        proof.append(f'{label}-{observed[-1].split()[-1]}')
                    if series is not None and mode in ('direct', 'only'):
                        key = f'{mode}-{role}-udp{version[1:]}'
                        series[key] = udp_series(user, exe, target, source, receipts, expected, key)
            check_service_identity('velum-owner.service', user.pw_uid, 0)
            if series is not None:
                track_children(service_sample(), tracked, sockets)
        assert api('disconnect', {})['state'] == 'disconnected'
        if series is not None:
            assert tracked and sockets, 'No process or UDP socket to check after disconnect'
            wait(lambda: released(service_sample(), tracked, sockets))
            print('VM disconnect released core/supervisor instances and UDP sockets:',
                  len(tracked), len(sockets), flush=True)
        assert snapshot() == baseline and not TUN.exists() and not list(RUNTIME.glob('net-*/journal.json'))
        assert receipts.read_text().splitlines() == expected
    assert snapshot() == before and not probe.exists()
    return proof


def check_payload(bundle, user, token, saved):
    for path, uid in [(token, user.pw_uid), (CONFIG / 'token', 0)]:
        info = path.lstat()
        assert stat.S_ISREG(info.st_mode) and info.st_uid == uid and stat.S_IMODE(info.st_mode) == 0o600
        assert path.read_bytes() == saved
    manifest = json.loads((BASE / 'manifest.json').read_text())
    assert manifest['gui_uid'] == user.pw_uid
    assert POLICY.read_bytes() == (bundle / 'packaging/linux/app.velum.service.policy').read_bytes()
    assert (BASE / 'linux_service_installer.py').read_bytes() == (bundle / 'scripts/linux_service_installer.py').read_bytes()
    assert run('systemctl', 'is-enabled', UNIT.name) == 'enabled'
    for name in ('velumd', 'sing-box', 'xray'):
        installed = BASE / name
        info = installed.lstat()
        assert stat.S_ISREG(info.st_mode) and info.st_uid == 0 and stat.S_IMODE(info.st_mode) == 0o755
        with (bundle / 'bin' / name).open('rb') as source, installed.open('rb') as target:
            digest = hashlib.file_digest(source, 'sha256').hexdigest()
            assert digest == manifest['files'][name] == hashlib.file_digest(target, 'sha256').hexdigest(), name
    assert run('systemctl', 'show', '-p', 'FragmentPath', '--value', UNIT.name) == str(UNIT)
    pid = int(run('systemctl', 'show', '-p', 'MainPID', '--value', UNIT.name))
    assert pid > 1 and Path(f'/proc/{pid}/exe').samefile(BASE / 'velumd')
    return manifest


def test_gui_package(archive):
    """Exercise GUI controls and optionally a terminal upgrade from a pinned release."""
    bundle = unpack_package(archive)
    probe = bundle / 'gui-qa'
    assert not probe.exists()
    shutil.copy(BUNDLE / 'gui-qa', probe)
    POLICY.parent.mkdir(parents=True, exist_ok=True)
    run('useradd', '--create-home', 'velumtest')
    user = pwd.getpwnam('velumtest')
    as_user = ['runuser', '-u', user.pw_name, '--']
    legacy_archive = BUNDLE / 'legacy.tar.gz'
    legacy = unpack_package(legacy_archive, Path('/opt/Velum Legacy')) if legacy_archive.is_file() else None
    run(*as_user, 'python3', (legacy or bundle) / 'scripts/init-client.py')
    original = Path(user.pw_dir) / '.config/velum/token'
    original_bytes = original.read_bytes()
    helper = BASE / 'velum-service-control'
    http = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    results = []

    def ready(token):
        req = urllib.request.Request('http://127.0.0.1:27841/v1/status',
                                     headers={'Authorization': 'Bearer ' + token.read_text().strip()})
        with http.open(req, timeout=2) as response:
            status = json.load(response)
        assert status['state'] == 'disconnected' and status['serviceMode'] == 'systemd', status
        assert status['tunAllowed'] and status['xrayAvailable'], status
        return True

    def command(action, token=original, *, bootstrap=False, refuse=False):
        args = [*as_user, probe, action]
        if action == 'install':
            args.append(token)
        with subprocess.Popen(args, cwd='/', text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            if refuse:
                output, _ = child.communicate(input='', timeout=10)
                assert not output and child.returncode == 42, 'Expected rejection before pkexec'
                results.append('refused-untrusted-' + action)
                return
            expected = ([str(bundle / 'scripts/install-linux-service.sh')] if bootstrap else [str(helper), action])
            if action == 'install':
                expected += ['--token-file', str(token)]
            request = json.loads(child.stdout.readline())
            if request != ['/usr/bin/pkexec', *expected]:
                raise RuntimeError('Unexpected GUI command or arguments')
            print('VM mock pkexec:', expected, flush=True)
            # Do not execute data from the unprivileged process or inherit its environment.
            result = subprocess.run(expected, env={'PKEXEC_UID': str(user.pw_uid), 'HOME': '/root',
                                    'PATH': '/usr/bin:/bin', 'LANG': 'C', 'USER': 'root'},
                                    cwd='/', text=True, capture_output=True, timeout=40, check=False)
            reply = {'code': result.returncode, 'stdout': result.stdout, 'stderr': result.stderr}
            output, _ = child.communicate(input=json.dumps(reply) + '\n', timeout=10)
            assert not output and result.returncode == child.returncode == 0, (action, result.stderr)

        if action == 'stop':
            assert run('systemctl', 'is-active', 'velum.service', check=False) == 'inactive'
        elif action == 'uninstall':
            assert not any(p.exists() or p.is_symlink() for p in (BASE, CONFIG, UNIT, POLICY))
            assert original.read_bytes() == original_bytes and token.stat().st_uid == user.pw_uid
        else:
            wait(lambda: ready(token))
            assert (CONFIG / 'token').read_bytes() == token.read_bytes()
            assert json.loads((BASE / 'manifest.json').read_text())['gui_uid'] == user.pw_uid
            policy = ElementTree.parse(POLICY)
            annotation = policy.find('./action/annotate[@key="org.freedesktop.policykit.exec.path"]')
            assert annotation is not None and annotation.text == str(helper)
        assert {p.name for p in Path('/sys/class/net').iterdir()} == {'lo'}
        results.append('bootstrap-install' if bootstrap else 'installed-' + action)

    os.chown(bundle, user.pw_uid, user.pw_gid)
    command('install', refuse=True)
    os.chown(bundle, 0, 0)
    evidence = {}
    if legacy:
        with legacy_archive.open('rb') as stream:
            evidence['upgradeFromSha256'] = hashlib.file_digest(stream, 'sha256').hexdigest()
        # The installed helper reinstalls its own payload. Run each release's
        # installer from its own root-owned bundle, as in a terminal upgrade.
        run(legacy / 'scripts/install-linux-service.sh', '--user', user.pw_name, '--token-file', original)
        wait(lambda: ready(original))
        old = check_payload(legacy, user, original, original_bytes)
        check_previous_owner((legacy / 'scripts/linux_service_installer.py').read_bytes(),
                             old, user, UNIT.read_text())
        results.append('legacy-install')
        run(*as_user, 'python3', bundle / 'scripts/init-client.py')
        run(bundle / 'scripts/install-linux-service.sh', '--user', user.pw_name, '--token-file', original)
        wait(lambda: ready(original))
        new = check_payload(bundle, user, original, original_bytes)
        assert old['files']['velumd'] != new['files']['velumd']
        assert new['gui_gid'] == user.pw_gid
        assert f'Environment=VELUM_OWNER_UID={user.pw_uid}\n' in UNIT.read_text()
        check_owner_socket()
        results.append('bundle-upgrade')
        command('uninstall')
        check_owner_removed()
    command('install', bootstrap=True)
    check_owner_socket()
    for action in ('status', 'stop', 'start', 'restart'):
        command(action)
    # This path must arrive as one literal argument, without shell expansion.
    token = original.with_name('new $HOME token')
    token.write_text(secrets.token_hex(32) + '\n')
    token.chmod(0o600)
    os.chown(token, user.pw_uid, user.pw_gid)
    command('install', token)
    if (BUNDLE.parent / 'udp-series').is_file():
        evidence['udpSeries'] = {}
    proof = process_traffic(service_api(token.read_text().strip()), user, evidence.get('udpSeries'))
    helper.chmod(0o775)
    command('start', refuse=True)
    helper.chmod(0o755)
    command('uninstall', token)
    check_owner_removed()
    return {'mode': 'gui-package', 'passed': results, 'xray': True, 'pkexec': 'mocked',
            'processRouting': proof, **evidence}


def test():
    baseline = prepare_network()
    user, token_file = gui_token()
    token = token_file.read_text().strip()
    api = service_api(token)

    def disconnected():
        wait(lambda: api('status')['state'] == 'disconnected')
        status = api('status')
        assert status['serviceMode'] == 'systemd' and status['tunAllowed'] is True, status
        assert status['xrayAvailable'] == HAS_XRAY and not status['activeProfile'], status

    def start():
        # Isolate manual starts between scenarios. Leave the production limit
        # and restart counters alone during each crash and automatic recovery.
        run('systemctl', 'reset-failed', 'velum.service')
        run('systemctl', 'start', 'velum.service')
        disconnected()

    def connect(uri=VISION, *, reconnect=False):
        result = api('reconnect', {}) if reconnect else api('connect', {
            'uri': uri, 'exclusions': ['203.0.113.0/24', 'fd00:113::/64']})
        for status in (result, api('status')):
            assert status['state'] == 'running' and status['mode'] == 'tun', status
            assert status['activeProfile'] == hashlib.sha256(uri.encode()).hexdigest()[:16], status
            assert status['engine'] == ('sing-box+xray' if uri == XHTTP else 'sing-box'), status
            assert status['endpoint']['ip'] == urllib.parse.urlsplit(uri).hostname, status
            assert status['endpoint']['interface'] == 'f2uplink', status
        assert stat.S_IMODE(journal().stat().st_mode) == 0o600
        return (TUN / 'ifindex').read_text().strip()

    def clean():
        now = snapshot()
        assert now == baseline, f'extra={set(now) - set(baseline)} missing={set(baseline) - set(now)}'
        assert not TUN.exists()
        assert not list(RUNTIME.glob('net-*/journal.json'))
        assert RUNTIME.is_dir(), 'RuntimeDirectory was lost'

    def hooks():
        return run('systemctl', 'show', 'velum.service', '-p', 'ExecStartPre', '-p', 'ExecStopPost',
                   '-p', 'RuntimeDirectory', '-p', 'RuntimeDirectoryPreserve', '-p', 'ControlGroup', '-p', 'Result')

    results = []
    # The minimal cloud image may lack the Polkit package. Test policy placement, not GUI authorization.
    POLICY.parent.mkdir(parents=True, exist_ok=True)
    options = ['--user', user.pw_name, '--token-file', str(token_file)]
    run(BUNDLE / 'scripts/install-linux-service.sh', *options, '--interface', 'f2uplink')
    check_install(user, token_file)
    disconnected()
    clean()
    check_owner_socket()
    results.append('bundle-install-enabled-authenticated-disconnected')

    # Each helper-driven restart is a separate explicit request. Activation
    # of a dependency has its own systemd start limiter, even if velum.service
    # itself is healthy. Do not mask failures with sleeps or guest-side resets.
    for _ in range(7):
        previous = invocation()
        try:
            run(BASE / 'velum-service-control', 'restart')
        except RuntimeError:
            for name in ('velum.service', 'velum-owner.socket', 'velum-owner.service'):
                print('Restart status', name, run('systemctl', 'show', name, '-p', 'Result',
                                                  '-p', 'ActiveState', '-p', 'StartLimitBurst'), flush=True)
            raise
        disconnected()
        assert invocation() != previous
        check_owner_socket()
        clean()

    first = connect()
    second = connect(reconnect=True)
    assert second != first, 'Reconnect did not recreate TUN'
    replacement = XHTTP if HAS_XRAY else VISION.replace('192.0.2.2', '192.0.2.3')
    assert connect(replacement) != second, 'Active profile switch did not recreate TUN'
    assert api('disconnect', {})['state'] == 'disconnected'
    disconnected()
    clean()
    results.append('connect-reconnect-switch-' + ('xhttp' if HAS_XRAY else 'vision') + '-disconnect')

    connect()
    previous = invocation()
    run(BASE / 'velum-service-control', 'restart')
    disconnected()
    assert invocation() != previous
    clean()
    results.append('installed-control-restart-active-TUN')

    connect()
    previous = invocation()
    old_unit = UNIT.read_bytes()
    owner_units = {unit: unit.read_bytes() for unit in OWNER_UNITS}
    old_manifest = (BASE / 'manifest.json').read_bytes()
    run(BASE / 'install-service.sh', *options)
    check_install(user, token_file)
    disconnected()
    assert invocation() != previous
    assert UNIT.read_bytes() == old_unit and (BASE / 'manifest.json').read_bytes() == old_manifest
    assert all(unit.read_bytes() == data for unit, data in owner_units.items())
    clean()
    results.append('installed-reinstall-active-TUN-preserves-interface-and-manifest')
    proof = process_traffic(api, user)
    disconnected()
    clean()

    connect()
    assert 'f2uplink' in run('ip', '-4', 'route', 'get', '203.0.113.8', 'from', '192.0.2.1', 'uid', '0')
    assert 'velum0' in run('ip', '-4', 'route', 'get', '203.0.113.8', 'from', '192.0.2.1', 'uid', '1000'), 'Ordinary user source-bind escaped TUN'
    run('systemctl', 'stop', 'velum.service')
    clean()
    assert not os.path.lexists(OWNER_SOCKET)
    for unit in OWNER_UNITS:
        assert run('systemctl', 'is-active', unit.name, check=False) == 'inactive'
    print('SYSTEMD HOOKS normal:', hooks(), flush=True)
    results.append('real-unit-normal-stop-and-RuntimeDirectory')

    # Another VPN claims our priorities/table after startup. Exact cleanup preserves it.
    start()
    connect()
    sentinels = [('-4', '203.0.113.0/24'), ('-6', 'fd00:113::/64')]
    for fam, prefix in sentinels:
        run('ip', fam, 'rule', 'add', 'pref', '27841', 'table', '12022', 'protocol', '250')
        run('ip', fam, 'route', 'add', prefix, 'dev', 'f2uplink', 'table', '27841', 'proto', '250', 'metric', '42')
    run('systemctl', 'stop', 'velum.service')
    for fam, prefix in sentinels:
        rules = json.loads(run('ip', '-j', '-N', fam, 'rule', 'show'))
        routes = json.loads(run('ip', '-j', '-N', fam, 'route', 'show', 'table', '27841'))
        assert any(r.get('priority') == 27841 and str(r.get('table')) == '12022' for r in rules)
        assert any(r.get('dst') == prefix and r.get('metric') == 42 for r in routes)
        run('ip', fam, 'rule', 'del', 'pref', '27841', 'table', '12022', 'protocol', '250')
        run('ip', fam, 'route', 'del', prefix, 'dev', 'f2uplink', 'table', '27841', 'proto', '250', 'metric', '42')
    clean()
    results.append('foreign-same-priority-and-table-dual-stack')

    # Prove StopPost independently: no new main process may help recovery.
    dropin = Path('/run/systemd/system/velum.service.d/f2-test.conf')
    dropin.parent.mkdir(parents=True, exist_ok=True)
    dropin.write_text('[Service]\nRestart=no\n')
    run('systemctl', 'daemon-reload')
    start()
    connect()
    kill_cgroup()
    wait(lambda: run('systemctl', 'is-active', 'velum.service', check=False) == 'failed')
    clean()
    post = run('systemctl', 'show', 'velum.service', '-p', 'ExecStopPost', '--value')
    assert 'code=exited' in post and 'status=0' in post and 'pid=0 ' not in post, post
    print('SYSTEMD StopPost without restart:', post, flush=True)
    results.append('ExecStopPost-alone-after-cgroup-SIGKILL')
    dropin.unlink()
    run('systemctl', 'daemon-reload')

    start()
    connect()
    print('VM cgroup before kill:', run('systemctl', 'show', 'velum.service', '-p', 'ControlGroup', '-p', 'MainPID'),
          'test pid:', os.getpid(), Path('/proc/self/cgroup').read_text(), flush=True)
    previous = invocation()
    kill_cgroup()
    wait(lambda: run('systemctl', 'is-active', 'velum.service', check=False) == 'active' and invocation() != previous)
    disconnected()
    clean()
    print('SYSTEMD HOOKS killed cgroup:', hooks(), flush=True)
    connect()
    run('systemctl', 'stop', 'velum.service')
    clean()
    results.append('SIGKILL-cgroup-ExecStopPost-auto-restart')

    # Isolate ExecStartPre: deliberately suppress StopPost for this one crash.
    dropin.write_text('[Service]\nExecStopPost=\nRestart=no\n')
    run('systemctl', 'daemon-reload')
    start()
    connect()
    kill_cgroup()
    wait(lambda: run('systemctl', 'is-active', 'velum.service', check=False) == 'failed')
    stale = journal()
    saved = stale.read_bytes()
    assert snapshot() != baseline and not TUN.exists()
    # A corrupt journal must block ExecStartPre without network mutation.
    before = snapshot()
    stale.write_bytes(b'{broken')
    dropin.unlink()
    run('systemctl', 'daemon-reload')
    failed = subprocess.run(['systemctl', 'start', 'velum.service'], check=False, capture_output=True, text=True)
    assert failed.returncode != 0, 'Corrupt recovery was accepted'
    pre = run('systemctl', 'show', 'velum.service', '-p', 'ExecStartPre', '--value')
    assert '--recover-tun' in pre and 'code=exited' in pre and 'status=0' not in pre, pre
    assert snapshot() == before and stale.read_bytes() == b'{broken'
    run('systemctl', 'stop', 'velum.service')  # Cancel Restart=on-failure for deterministic repair.
    # A failed recovery must leave the installation available for repair.
    for command in ([BASE / 'install-service.sh', *options], [BASE / 'uninstall-service.sh']):
        refused = subprocess.run(command, check=False, text=True, capture_output=True)
        assert refused.returncode != 0 and 'Unresolved TUN recovery journal' in refused.stderr, refused
        assert UNIT.read_bytes() == old_unit and (BASE / 'manifest.json').read_bytes() == old_manifest
        assert all(unit.read_bytes() == data for unit, data in owner_units.items())
        assert run('systemctl', 'is-enabled', 'velum.service') == 'enabled'
        assert snapshot() == before and stale.read_bytes() == b'{broken'
    results.append('unresolved-journal-blocks-reinstall-and-uninstall')
    stale.write_bytes(saved)
    stale.chmod(0o600)
    # A second Pre command checks production Pre before main's own recovery can run.
    # Place the guard outside the manifest-managed installation.
    guard = BASE.parent / 'velum-f2-pre-check'
    guard.write_text('#!/bin/sh\nexec /bin/test ! -e ' + str(stale) + '\n')
    guard.chmod(0o755)
    dropin.write_text(f'[Service]\nExecStartPre={guard}\n')
    run('systemctl', 'daemon-reload')
    start()
    clean()
    dropin.unlink()
    run('systemctl', 'daemon-reload')
    guard.unlink()
    print('SYSTEMD HOOKS recovered StartPre:', hooks(), flush=True)
    results.extend(['SIGKILL-journal-preserved-without-StopPost', 'corrupt-journal-safe-refusal', 'ExecStartPre-stale-recovery'])
    for _ in range(3):
        connect()
        assert api('disconnect', {})['state'] == 'disconnected'
        clean()
    run('systemctl', 'stop', 'velum.service')
    clean()
    results.append('repeated-connect-disconnect-after-recovery')

    start()
    connect(replacement)
    run(BASE / 'uninstall-service.sh')
    clean()
    for path in (BASE, CONFIG, UNIT, POLICY, UNIT.parent / 'multi-user.target.wants/velum.service'):
        assert not path.exists() and not path.is_symlink(), path
    assert run('systemctl', 'show', 'velum.service', '-p', 'LoadState', '--value') == 'not-found'
    assert token_file.read_text().strip() == token and token_file.stat().st_uid == user.pw_uid
    check_owner_removed()
    results.append('installed-uninstall-active-TUN-preserves-GUI-token')
    return {'mode': 'tun-recovery', 'passed': results, 'xray': HAS_XRAY, 'processRouting': proof}


if __name__ == '__main__':
    require_disposable_vm()
    try:
        archive = BUNDLE / 'velum-linux-x64.tar.gz'
        guard = BUNDLE.parent / 'guard-qa.py'
        resolved = BUNDLE.parent / 'resolved-qa.py'
        if resolved.is_file():
            result = runpy.run_path(str(resolved))['test_resolved'](sys.modules[__name__], unpack_package(archive))
        elif guard.is_file():
            result = runpy.run_path(str(guard))['test_guard'](sys.modules[__name__], unpack_package(archive))
        else:
            result = test_gui_package(archive) if archive.is_file() else test()
        result.update(systemd=run('systemctl', '--version').splitlines()[0],
                      kernel=run('uname', '-r'), os=Path('/etc/os-release').read_text())
        for key, row in result.pop('udpSeries', {}).items():
            print('VELUM_UDP_ROW:' + json.dumps([key, row], separators=(',', ':')), flush=True)
        print('VELUM_SYSTEMD_RESULT:' + json.dumps({'success': True, **result}), flush=True)
    except BaseException as e:
        if not (BUNDLE.parent / 'guard-qa.py').exists():
            print(run('journalctl', '-u', 'velum.service', '--no-pager', '-n', '100', check=False), flush=True)
        print('VELUM_SYSTEMD_RESULT:' + json.dumps({'success': False, 'error': repr(e)}), flush=True)
        raise
