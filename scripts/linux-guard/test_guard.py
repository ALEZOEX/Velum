"""Exercise the guard with a real daemon in two isolated network namespaces."""
import argparse
import fcntl
import importlib.util
import json
import os
import secrets
import select
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from pathlib import Path

from guard import TABLE, receipt_file, require_lab, require_owner
import velum_guard

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('network', HERE.parent / 'test-linux-network.py')
network = importlib.util.module_from_spec(spec)
spec.loader.exec_module(network)
run, wait_for = network.run, network.wait_for
ENDPOINT = '198.18.0.2'
ALTERNATE = '198.18.0.3'
ORIGIN = '198.19.0.2'
ORIGIN6 = 'fd00:19::2'
ENABLE = ['enable', '--endpoint', ENDPOINT, '--protocol', 'udp', '--port', '8443']


def guard(*args, reject=False):
    cmd = [sys.executable, '-B', str(HERE / 'guard.py'), *args]
    p = subprocess.run(cmd, check=False, capture_output=True, timeout=8, text=True)
    if reject:
        assert p.returncode != 0 and 'guard:' in p.stderr, (args[0], p.stderr)
    elif p.returncode:
        raise RuntimeError(p.stderr)
    return p.stdout.strip()


def managed(*args, reject=False):
    result = guard('--managed', *args, reject=reject)
    assert result == ('' if reject or args[0] == 'disable' else 'verified')


def table(name):
    return run('nft', '-jan', 'list', 'table', 'inet', name)


def counters():
    result = {}
    for entry in json.loads(table('guard_probe'))['nftables']:
        if 'rule' in entry:
            rule = entry['rule']
            result[rule['chain']] = next(expr['counter']['packets'] for expr in rule['expr'] if 'counter' in expr)
    return result


def expect_drop(operation, prefix=''):
    before = counters()
    try:
        operation()
    except (PermissionError, TimeoutError):
        pass
    after = counters()
    assert (after[prefix + 'before'] > before[prefix + 'before'] and
            after[prefix + 'after'] == before[prefix + 'after']), (before, after)


def blocked_paths(established):
    # Independent counters bracket the guard. TCP can time out instead of returning EPERM.
    expect_drop(lambda: established.send(b'after'))
    for addr, port, kind in [(ENDPOINT, 8443, socket.SOCK_STREAM),
                             (ENDPOINT, 8444, socket.SOCK_DGRAM),
                             (ORIGIN, 8443, socket.SOCK_DGRAM)] + [
            (addr, port, kind) for addr in [ORIGIN, ORIGIN6]
            for port in [53, 853, 8080] for kind in [socket.SOCK_STREAM, socket.SOCK_DGRAM]]:
        family = socket.AF_INET6 if ':' in addr else socket.AF_INET
        with socket.socket(family, kind) as sock:
            sock.settimeout(.2)
            if kind == socket.SOCK_DGRAM:
                expect_drop(lambda target=(addr, port): sock.sendto(b'drop', target))
            else:
                expect_drop(lambda target=(addr, port): sock.connect(target))


def check_dns(qtype=1):
    query = secrets.token_bytes(2) + struct.pack('!HHHHH', 0x100, 1, 0, 0, 0)
    query += b'\x05guard\x05velum\x04test\0' + struct.pack('!HH', qtype, 1)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.settimeout(5)
        sock.sendto(query, ('192.0.2.53', 53))
        answer = sock.recv(4096)
    expected = socket.inet_aton(ORIGIN) if qtype == 1 else socket.inet_pton(socket.AF_INET6, ORIGIN6)
    assert answer[:2] == query[:2] and expected in answer and answer[3] & 15 == 0


def managed_payloads(label):
    for family, address in [(socket.AF_INET, ORIGIN), (socket.AF_INET6, ORIGIN6)]:
        assert network.http_proof(address, label)['peer'] == address
        nonce = b'guard:' + secrets.token_bytes(16)
        with socket.socket(family, socket.SOCK_DGRAM) as sock:
            sock.settimeout(5)
            sock.connect((address, 8080))
            sock.send(nonce)
            assert sock.recv(256) == nonce + address.encode('ascii')
    check_dns(1)
    check_dns(28)


def check_receipt():
    path = receipt_file()
    current = table(TABLE)
    assert stat.S_IMODE(path.stat().st_mode) == 0o600
    valid = path.read_bytes()
    managed(*ENABLE, reject=True)
    path.parent.chmod(0o777)
    try:
        managed('disable', reject=True)
    finally:
        path.parent.chmod(0o755)
    path.chmod(0o644)
    managed('disable', reject=True)
    path.chmod(0o600)
    other = path.with_suffix('.copy')
    os.link(path, other)
    managed('disable', reject=True)
    path.unlink()
    path.symlink_to(other)
    managed('disable', reject=True)
    path.unlink()
    other.rename(path)
    path.write_bytes(b'0' * 32 + b'.' + b'0' * 64)
    managed('disable', reject=True)
    path.write_bytes(valid)
    for addr, port in [('192.0.2.1', 8443), ('198.18.0.1', 8443), ('198.18.0.255', 8443),
                       (ALTERNATE, 53), (ALTERNATE, 853), (ALTERNATE, 65536)]:
        managed('set-endpoint', '--endpoint', addr, '--protocol', 'udp', '--port', str(port), reject=True)
    assert table(TABLE) == current and path.read_bytes() == valid
    assert not list(path.parent.glob('.velum-guard-*'))
    managed('status')
    print('PASS invalid endpoints, stale, linked and readable runtime receipts refused', flush=True)


def rotate(old, target):
    path = receipt_file()
    previous = path.read_text()
    before = json.loads(table(TABLE))['nftables']
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.connect((old, 8443))
        sent = counters()['after']
        sock.send(b'old-allowed')
        assert counters()['after'] > sent
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as other:
            expect_drop(lambda: other.sendto(b'not-yet', (target, 8443)))
        managed('set-endpoint', '--endpoint', target, '--protocol', 'udp', '--port', '8443')
        expect_drop(lambda: sock.send(b'revoked'))
    after = json.loads(table(TABLE))['nftables']
    # Only one rule should have changed. The previous TUN selector, drop
    # policy, chain and table handles must all be preserved.
    assert len(before) == len(after) and [obj for obj in before if obj in after] == after[:-1]
    guard('disable', previous, reject=True)
    # Simulate interruption after the nft transaction but before rename.
    current = path.read_text()
    path.write_text(previous)
    managed('disable', reject=True)
    assert json.loads(table(TABLE))['nftables'] == after
    path.write_text(current)
    managed('status')
    print(f'PASS rotated {old} to {target}, previous UDP socket now blocked', flush=True)


SYSTEM_TABLE = 'velum_guard'
SYSTEM_SCRIPT = Path('/run/velum_guard.py')
# Instrument the test child only. Kill it while the journal is pending,
# either immediately before nft or after the kernel has accepted the batch.
CRASH = """
import os, runpy, signal, sys
side = sys.argv[1]
sys.argv = sys.argv[2:]
main = runpy.run_path(sys.argv[0])['main']
nft = main.__globals__['nft']
def interrupt(lock, *args, **kwargs):
    if args == ('-f', '-') and side == 'before':
        os.kill(os.getpid(), signal.SIGKILL)
    result = nft(lock, *args, **kwargs)
    if args == ('-c', '-f', '-') and side == 'edit':
        import subprocess
        subprocess.run(['nft', 'add', 'chain', 'inet', 'velum_guard', 'late_writer'], check=True)
    if args == ('-c', '-f', '-') and side == 'journal':
        path = main.__globals__['journal_path']()
        path.rename(path.with_suffix('.moved'))
    if args == ('-f', '-') and side == 'after':
        os.kill(os.getpid(), signal.SIGKILL)
    return result
main.__globals__['nft'] = interrupt
try:
    main()
except RuntimeError as error:
    expected = {'edit': 'table changed during preparation', 'journal': 'ownership journal changed'}
    if side not in expected or expected[side] not in str(error):
        raise
    sys.exit(1)
"""


def system_guard(*args, reject=False, crash=None):
    require_lab()
    require_owner('mnt')
    cmd = [sys.executable, '-I', '-S']
    if crash:
        cmd += ['-c', CRASH, crash]
    env = {key: value for key, value in os.environ.items() if not key.startswith('SSH_')}
    result = subprocess.run([*cmd, str(SYSTEM_SCRIPT), *args], env=env, check=False,
                            timeout=12, capture_output=True, text=True)
    if crash and crash not in ('edit', 'journal'):
        assert result.returncode == -9, result.stderr
    elif reject:
        assert result.returncode in (1, 2) and not result.stdout and 'Traceback' not in result.stderr, result
    else:
        assert result.returncode == 0, (args[0], result.stderr)
        return json.loads(result.stdout)
    return None


def client_core(daemon):
    # Both peer servers run the same binary. Only accept the private client's
    # daemon -> guardian -> sing-box tree, in the test's own network namespace.
    require_lab()
    network.require_isolation(is_peer=False)
    if daemon.poll() is not None:
        raise RuntimeError('test daemon exited')

    def parent(proc):
        return Path('/proc') / (proc / 'stat').read_text().rsplit(') ', 1)[1].split()[1]

    service = Path('/proc') / str(daemon.pid)
    candidates = []
    for proc in Path('/proc').glob('[0-9]*'):
        try:
            if not (proc / 'ns/net').samefile('/proc/self/ns/net') or not (proc / 'exe').samefile(network.CORE):
                continue
            guardian = parent(proc)
            if parent(guardian) == service and (guardian / 'exe').samefile(service / 'exe'):
                candidates.append(proc)
        except FileNotFoundError:
            continue
    if len(candidates) != 1:
        raise RuntimeError('expected one owned client core')
    return candidates[0]


def check_forced_uplink():
    # Route explicit direct attempts to the veth even with TUN up.
    # Independent counters must see the packet only before OUTPUT.
    for family, address in [(socket.AF_INET, ORIGIN), (socket.AF_INET6, ORIGIN6)]:
        for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
            with socket.socket(family, kind) as direct:
                direct.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, b'lab0\0')
                direct.settimeout(.2)
                prefix = 'forced_' + ('ip_' if family == socket.AF_INET else 'ip6_')
                if kind == socket.SOCK_STREAM:
                    expect_drop(lambda: direct.connect((address, 8080)), prefix + 'tcp_')
                else:
                    expect_drop(lambda: direct.sendto(b'direct', (address, 53)), prefix + 'udp_')


def check_stalled_core(daemon):
    core = client_core(daemon)

    def stopped():
        return (core / 'stat').read_text().rsplit(') ', 1)[1].startswith('T ')

    tun = socket.if_nametoindex('velum0')
    packet = b'stalled-' + secrets.token_bytes(12)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        fd = os.pidfd_open(int(core.name))
        try:
            # Recheck ownership after pinning the process, never signal by PID.
            if client_core(daemon) != core:
                raise RuntimeError('client core changed')
            signal.pidfd_send_signal(fd, signal.SIGSTOP)
            try:
                wait_for(stopped, daemon)
                status = system_guard('status')
                assert status['state'] == 'locked' and status['tunPresent']
                before = counters()
                probe.sendto(packet, (ORIGIN, 8080))
                assert not select.select([probe], [], [], .3)[0], 'response while the core was stopped'
                after = counters()
                assert after['tun_after'] > before['tun_after'] and after['after'] == before['after']
                check_forced_uplink()
                assert stopped()
            finally:
                signal.pidfd_send_signal(fd, signal.SIGCONT)
            probe.settimeout(5)
            assert probe.recv(256) == packet + ORIGIN.encode()
            for address in (ORIGIN, ORIGIN6):
                nonce = secrets.token_hex(12)
                assert network.http_proof(address, nonce) == {'peer': address, 'path': '/' + nonce}
            check_dns()
            assert socket.if_nametoindex('velum0') == tun and client_core(daemon) == core
            signal.pidfd_send_signal(fd, 0)
        finally:
            os.close(fd)
    print('PASS client SIGSTOP: direct TCP/8080 and UDP/53 blocked v4/v6, SIGCONT: queued UDP, HTTP4/6, DNS, same TUN', flush=True)


def check_renamed_tun_unlock(journal):
    """A closed lease or revoked selection need not mean the last TUN FD closed."""
    require_lab()
    network.require_isolation(is_peer=False)
    session = json.loads(journal.read_bytes())['active']['policy']['tun']['session']
    assert system_guard('revoke-tun')['state'] == 'locked'
    assert 'velum0' not in dict(socket.if_nameindex()).values()
    with open('/dev/net/tun', 'r+b', buffering=0) as tun:
        # Exclusive, nonpersistent device. The namespace and the FD, never
        # deletion by name, bound the lifetime of this test device.
        fcntl.ioctl(tun, 0x400454CA, struct.pack('=16sH22x', b'velum0', 0x0001 | 0x1000 | 0x8000))
        idx = socket.if_nametoindex('velum0')
        run('ip', 'link', 'set', 'dev', 'velum0', 'alias', 'velum:' + session)
        run('ip', 'link', 'set', 'dev', 'velum0', 'name', 'lab-renamed')
        assert socket.if_nametoindex('lab-renamed') == idx
        before = journal.read_bytes(), table(SYSTEM_TABLE)
        system_guard('disable', reject=True)
        assert before == (journal.read_bytes(), table(SYSTEM_TABLE))
        check_forced_uplink()
        assert socket.if_nametoindex('lab-renamed') == idx
    assert idx not in dict(socket.if_nameindex())
    print('PASS renamed TUN after F2 lease release and revocation inhibits unlock', flush=True)


def check_reused_tun(index):
    require_lab()
    network.require_isolation(is_peer=False)
    assert index not in dict(socket.if_nameindex())
    # Linux if_tun.h, generic ioctl ABI. Pin this fixture to its own
    # nonpersistent, exclusive TUN descriptor. Never delete a link by name.
    tunsetifindex, tunsetiff = 0x400454DA, 0x400454CA
    tun_flags = 0x0001 | 0x1000 | 0x8000  # IFF_TUN | IFF_NO_PI | IFF_TUN_EXCL
    with open('/dev/net/tun', 'r+b', buffering=0) as tun:
        fcntl.ioctl(tun, tunsetifindex, struct.pack('=I', index))
        fcntl.ioctl(tun, tunsetiff, struct.pack('=16sH22x', b'velum0', tun_flags))
        assert socket.if_nametoindex('velum0') == index
        run('ip', 'link', 'set', 'dev', 'velum0', 'up')
        run('ip', 'addr', 'add', '172.28.0.1/30', 'dev', 'velum0')
        run('ip', 'route', 'add', ORIGIN + '/32', 'dev', 'velum0')
        # No guard command or userspace cleanup between daemon death and
        # this packet. The old kernel rule must reject the new device.
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            expect_drop(lambda: probe.sendto(b'reused-index', (ORIGIN, 8080)), 'tun_')
        foreign = run('ip', '-j', '-d', 'link', 'show', 'dev', 'velum0')
        original = table(SYSTEM_TABLE)
        assert not system_guard('status')['tunPresent']
        system_guard('allow-tun', reject=True)
        assert run('ip', '-j', '-d', 'link', 'show', 'dev', 'velum0') == foreign
        assert table(SYSTEM_TABLE) == original
    print('PASS administrator CLI: same-name, same-index replacement TUN blocked before any guard command', flush=True)


def check_guard_paths(api, journal, request, baseline):
    require_lab()
    require_owner('mnt')
    original = table(SYSTEM_TABLE)
    saved = journal.read_bytes()
    # Both symlinks resolve to otherwise-valid, private objects. Neither
    # the administrator CLI nor the daemon may follow either component.
    for path in (journal, journal.parent):
        copy = path.with_suffix('.original')
        assert not os.path.lexists(copy)
        path.rename(copy)
        try:
            path.symlink_to(copy)
            system_guard('status', reject=True)
            assert api('guard') == {'state': 'unconfirmed'}
            try:
                api('connect', request)
            except urllib.error.HTTPError as error:
                assert error.code == 400 and 'guard' in json.load(error)['error'], error
            else:
                raise AssertionError('daemon followed a symlink in the guard journal path')
            assert network.routing_snapshot() == baseline
            assert 'velum0' not in dict(socket.if_nameindex()).values()
        finally:
            if path.is_symlink():
                path.unlink()
            copy.rename(path)
        assert table(SYSTEM_TABLE) == original and journal.read_bytes() == saved
    print('PASS daemon and CLI reject links to the guard journal and its directory', flush=True)

    def must_refuse_start():
        snapshot = table(SYSTEM_TABLE)
        try:
            api('connect', request)
        except urllib.error.HTTPError as error:
            assert error.code == 400 and 'guard' in json.load(error)['error'], error
        else:
            raise AssertionError('daemon started with a busy or unverified guard')
        assert network.routing_snapshot() == baseline
        assert 'velum0' not in dict(socket.if_nameindex()).values()
        assert table(SYSTEM_TABLE) == snapshot and journal.read_bytes() == saved

    with open('/proc/self/ns/net', 'rb', buffering=0) as writer:
        fcntl.flock(writer, fcntl.LOCK_EX | fcntl.LOCK_NB)
        must_refuse_start()
    run('nft', 'add', 'chain', 'inet', SYSTEM_TABLE, 'before_tun')
    try:
        check_filter(api, journal, 'pinned', 'mismatch')
        must_refuse_start()
    finally:
        run('nft', 'delete', 'chain', 'inet', SYSTEM_TABLE, 'before_tun')
    assert table(SYSTEM_TABLE) == original
    print('PASS busy CLI and modified guard both refuse startup before creating TUN', flush=True)


def tun_group():
    link, = json.loads(run('ip', '-j', '-N', 'link', 'show', 'dev', 'velum0'))
    group = int(link['group'])
    assert 65536 <= group <= 0x7fffffff
    return group


def check_group_collision():
    require_lab()
    group = tun_group()
    original = table(SYSTEM_TABLE)
    run('ip', 'link', 'add', 'guard-other', 'type', 'dummy')
    try:
        run('ip', 'link', 'set', 'dev', 'guard-other', 'group', str(group))
        foreign = run('ip', '-j', '-N', 'link', 'show', 'dev', 'guard-other')
        system_guard('allow-tun', reject=True)
        assert tun_group() == group
        assert run('ip', '-j', '-N', 'link', 'show', 'dev', 'guard-other') == foreign
        assert table(SYSTEM_TABLE) == original
    finally:
        run('ip', 'link', 'del', 'guard-other')
    print('PASS duplicate device group rejected without retagging either interface', flush=True)


def check_legacy_upgrade(journal):
    require_lab()
    require_owner('mnt')
    # Recreate an earlier release's table and private receipt only in this
    # fixture. Replace the verified test table atomically while its TUN lives.
    state = json.loads(journal.read_text())
    active = state['active']
    objects = velum_guard.normalize_ifindices(json.loads(table(SYSTEM_TABLE))['nftables'][1:])
    assert state['version'] == 2 and velum_guard.verified(objects, active)
    assert active['policy']['tun'].pop('group') == tun_group()
    commands = [{'delete': {'table': {'family': 'inet', 'handle': objects[0]['table']['handle']}}}]
    for item in velum_guard.rules(active['policy']):
        commands.append({'create' if 'table' in item else 'add': item})
    subprocess.run(['nft', '-jan', '-f', '-'], input=json.dumps({'nftables': commands}), text=True, check=True)
    old = velum_guard.normalize_ifindices(json.loads(table(SYSTEM_TABLE))['nftables'][1:])
    active['receipt'] = velum_guard.digest(old)
    state['version'] = 1
    del state['checksum']
    state['checksum'] = velum_guard.digest(state)
    journal.write_text(json.dumps(state))
    legacy = system_guard('status')
    assert legacy['upgradeRequired'] and legacy['legacyTunRule']
    system_guard('allow-tun', reject=True)
    system_guard('revoke-tun', crash='before')
    assert system_guard('recover')['legacyTunRule']
    system_guard('revoke-tun', crash='after')
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        expect_drop(lambda: probe.sendto(b'revoked', (ORIGIN, 8080)), 'tun_')
    check_forced_uplink()
    upgraded = system_guard('recover')
    assert upgraded['state'] == 'locked' and not upgraded['tunPresent'] and not upgraded['legacyTunRule']
    assert system_guard('revoke-tun') == upgraded
    assert json.loads(journal.read_text())['version'] == 2
    assert system_guard('allow-tun')['tunPresent']
    print('PASS legacy guard migration and interruption on both sides of revoke-tun, uplink remains locked', flush=True)


def check_filter(api, journal, state, expected):
    before = journal.read_bytes(), table(SYSTEM_TABLE), network.routing_snapshot()
    result = api('guard/verify')
    assert (journal.read_bytes(), table(SYSTEM_TABLE), network.routing_snapshot()) == before
    assert result == {'state': state, 'filter': expected}, result


def check_refused_reconnect(api, daemon, journal, reason):
    # Neither a pending transaction nor a table that differs from its last
    # receipt permits discarding the live TUN for a new connection.
    core = client_core(daemon)
    index = socket.if_nametoindex('velum0')
    current = api('status')
    pending = journal.read_bytes()
    assert ('pending' in json.loads(pending)) == (reason == 'pending')
    policy = table(SYSTEM_TABLE)
    routes = network.routing_snapshot()
    if reason == 'pending':
        check_filter(api, journal, 'unconfirmed', 'unconfirmed')
    else:
        check_filter(api, journal, 'selected', 'mismatch')
    assert network.http_proof(ORIGIN, reason + '-before')['peer'] == ORIGIN
    try:
        api('reconnect', {})
    except urllib.error.HTTPError as error:
        refused = json.load(error)
        assert error.code == 400 and 'guard' in refused['error'], refused
    else:
        raise AssertionError(f'daemon replaced a live TUN with a {reason} guard')
    assert refused['state'] == 'running', refused
    for key in ('activeProfile', 'connectedAt'):
        assert refused[key] == current[key], key
    assert socket.if_nametoindex('velum0') == index and client_core(daemon) == core
    assert journal.read_bytes() == pending and table(SYSTEM_TABLE) == policy
    assert network.routing_snapshot() == routes
    assert network.http_proof(ORIGIN, reason + '-after')['peer'] == ORIGIN
    print(f'PASS {reason} guard preserves live TUN and HTTP on rejected reconnect', flush=True)


def check_guarded_handover(api, daemon, journal, request):
    require_lab()
    assert api('guard') == {'state': 'selected'}
    before = api('status')
    index = socket.if_nametoindex('velum0')
    core = client_core(daemon)
    original = journal.read_bytes(), table(SYSTEM_TABLE), network.routing_snapshot()
    for reason, candidate in (
            ('port', dict(uri=request['uri'].replace(':8443?', ':8444?'))),
            ('address', dict(uri=request['uri'].replace(ENDPOINT, ALTERNATE))),
            ('transport', dict(uri=f'socks5://{ENDPOINT}:8443')),
            ('proxy', dict(request, settings={'mode': 'proxy'}))):
        try:
            api('connect', candidate)
        except urllib.error.HTTPError as error:
            rejected = json.load(error)
            assert error.code == 400 and 'guard' in rejected['error'], reason
        else:
            raise AssertionError('guard-incompatible profile replaced a working TUN: ' + reason)
        assert rejected['state'] == 'running' and rejected['activeProfile'] == before['activeProfile'], reason
        assert client_core(daemon) == core and socket.if_nametoindex('velum0') == index
        assert (journal.read_bytes(), table(SYSTEM_TABLE), network.routing_snapshot()) == original
        assert api('guard') == {'state': 'selected'}
        assert network.http_proof(ORIGIN, 'still-' + reason)['peer'] == ORIGIN
    print('PASS guard mismatch preserves the live core, selected TUN, HTTP and physical lock', flush=True)


def check_live_plan(api, journal):
    """A complete journal and the same link do not prove the F2 plan survived."""
    require_lab()
    require_owner('mnt')
    assert api('guard') == {'state': 'selected'}
    group = str(tun_group())
    baseline = network.routing_snapshot()
    evidence = journal.read_bytes(), table(SYSTEM_TABLE)
    # This fixture has a single IPv4 endpoint. Its IPv6 catch-all is split
    # into two /1s, and only the IPv4 lookup below uses priority 27843.
    for family, kind, attributes in (
            ('-4', 'rule', ['priority', '27843', 'fwmark', group + '/0', 'protocol', '251',
                            'lookup', '27841', 'suppress_prefixlength', '0']),
            ('-6', 'route', ['8000::/1', 'table', '27841', 'protocol', '251', 'dev', 'velum0',
                             'metric', group, 'scope', 'global'])):
        run('ip', family, kind, 'del', *attributes)
        try:
            missing = network.routing_snapshot()
            assert len(missing) + 1 == len(baseline)
            assert api('guard') == {'state': 'unconfirmed'}, kind
            assert network.routing_snapshot() == missing
            assert (journal.read_bytes(), table(SYSTEM_TABLE)) == evidence
            check_forced_uplink()
        finally:
            run('ip', family, kind, 'add', *attributes)
        assert network.routing_snapshot() == baseline
        assert api('guard') == {'state': 'selected'}, kind
    print('PASS missing live IPv4 rule or IPv6 route invalidates selection without editing the lock', flush=True)


def check_session_change(api, journal):
    require_lab()
    assert api('guard') == {'state': 'selected'}
    previous = tun_group()
    # Changing just the group must revoke packet flow even on the live TUN.
    run('ip', 'link', 'set', 'dev', 'velum0', 'group', '0')
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            expect_drop(lambda: probe.sendto(b'group-lost', (ORIGIN, 8080)), 'tun_')
        assert not system_guard('status')['tunPresent']
        assert api('guard') == {'state': 'stale'}
        check_filter(api, journal, 'stale', 'match')
    finally:
        run('ip', 'link', 'set', 'dev', 'velum0', 'group', str(previous))
    assert system_guard('status')['tunPresent']
    assert api('reconnect', {})['state'] == 'running'
    assert tun_group() != previous
    assert api('guard') == {'state': 'stale'}
    check_filter(api, journal, 'stale', 'match')
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        expect_drop(lambda: probe.sendto(b'reconnected', (ORIGIN, 8080)), 'tun_')
    check_forced_uplink()
    assert not system_guard('status')['tunPresent']
    assert system_guard('allow-tun')['tunPresent']
    assert api('guard') == {'state': 'selected'}
    print('PASS kernel group check and reconnect with fresh authorization', flush=True)


def installed_guard_root(folder, bindir):
    """Run the actual installed helper in a private root, with no production test-path override."""
    require_lab()
    require_owner('mnt')
    network.require_isolation(is_peer=False)
    receipt_file()  # /run must be our private tmpfs.
    root = Path('/run/guard-root')
    root.mkdir(mode=0o755)
    # Never write through a host bind mount. Resolve the test endpoint in
    # a private /etc initially, then remove that mapping under the lock.
    (root / 'etc').mkdir()
    (root / 'etc/hosts').write_text(f'127.0.0.1 localhost\n{ENDPOINT} vpn.invalid\n')
    for source in ('/proc', '/run', '/usr/bin', '/usr/sbin',
                   '/usr/lib', '/usr/lib64', '/usr/share', '/bin', '/lib', '/lib64', '/sbin',
                   str(folder), str(bindir)):
        path = Path(source)
        target = root / path.relative_to('/')
        if path.is_symlink():
            target.symlink_to(os.readlink(path))
        elif path.is_dir():
            target.mkdir(parents=True, mode=0o755)
            run('mount', '--bind', source, str(target))
    for device in ('null', 'zero', 'random', 'urandom', 'net/tun'):
        target = root / 'dev' / device
        target.parent.mkdir(parents=True, exist_ok=True)
        target.touch()
        run('mount', '--bind', '/dev/' + device, str(target))
    helper = root / 'usr/local/lib/velum/velum_guard.py'
    helper.parent.mkdir(parents=True)
    with helper.open('xb') as f:
        f.write((HERE / 'velum_guard.py').read_bytes())
    helper.chmod(0o755)
    return root


def check_managed_reality(api, public, baseline, foreign):
    vision, xhttp = network.reality_profiles(public, 'vpn.invalid')
    for uri, port, engine in [(vision, 8444, 'sing-box'), (xhttp, 8445, 'sing-box+xray')]:
        request = {'uri': uri, 'settings': {'mode': 'tun', 'interface': 'lab0'}}
        plan = api('guard/plan', request)
        # A SOCKS bridge address, UDP exception or proxy port cannot authorise the transport.
        assert (plan['endpoint'], plan['protocol'], plan['port'], plan['interface']) == (ENDPOINT, 'tcp', port, 'lab0')
        system_guard('enable', '--confirm-network-lock', '--interface', 'lab0', '--endpoint', ENDPOINT,
                     '--protocol', 'tcp', '--port', str(port), '--profile', plan['profile'])
        assert api('guard/verify') == {'state': 'pinned', 'filter': 'match'}
        result = api('connect', request)
        assert result['state'] == 'running' and result['engine'] == engine
        assert api('guard/verify') == {'state': 'selected', 'filter': 'match'}
        managed_payloads('managed-' + str(port))
        check_forced_uplink()
        assert api('disconnect', {})['state'] == 'disconnected'
        wait_for(lambda: network.routing_snapshot() == baseline)
        state = api('guard')
        assert state['managed'] and state['state'] == 'stale'
        check_forced_uplink()
        assert system_guard('disable', '--confirm-unlock', '--generation', state['generation']) == {'state': 'disabled'}
        assert table('foreign_lab') == foreign
        print(f'PASS managed Reality {port}: {engine} remote TCP pin, HTTP/UDP v4/v6, A/AAAA, physical lock and unlock', flush=True)


def check_managed_guard(start_daemon, api, established, baseline, public):
    require_lab()
    require_owner('mnt')
    network.require_isolation(is_peer=False)
    foreign = table('foreign_lab')
    request = {'uri': 'hy2://velum-local-test@vpn.invalid:8443?sni=localhost',
               'settings': {'mode': 'tun', 'interface': 'lab0', 'reconnect': True}}
    daemon = start_daemon(installed=True)
    try:
        wait_for(lambda: api('status'), daemon)
        check_managed_reality(api, public, baseline, foreign)
        plan = api('guard/plan', {'uri': request['uri'], 'settings': {'mode': 'tun', 'interface': 'lab0'}})
        profile = plan['profile']
        assert len(profile) == 64 and bytes.fromhex(profile).hex() == profile
        assert (plan['endpoint'], plan['protocol'], plan['port'], plan['interface']) == (ENDPOINT, 'udp', 8443, 'lab0')
        options = ['--interface', 'lab0', *ENABLE[1:], '--profile', profile]
        locked = system_guard('enable', '--confirm-network-lock', *options)
        assert locked['state'] == 'locked'
        generation = locked['generation']
        assert len(generation) == 64 and bytes.fromhex(generation).hex() == generation
        assert api('guard') == {'state': 'pinned', 'managed': True, 'generation': generation}
        # A fresh lock may have exactly the same endpoint, profile and state.
        # An outstanding authorization for the old lock must not apply to it.
        assert system_guard('disable', '--confirm-unlock', '--generation', generation) == {'state': 'disabled'}
        replacement = system_guard('enable', '--confirm-network-lock', *options)['generation']
        assert replacement != generation
        previous = table(SYSTEM_TABLE)
        system_guard('disable', '--confirm-unlock', '--generation', generation, reject=True)
        assert table(SYSTEM_TABLE) == previous
        assert api('guard') == {'state': 'pinned', 'managed': True, 'generation': replacement}
        generation = replacement
        blocked_paths(established)
        root = Path('/run/guard-root')
        (root / 'etc/hosts').unlink()
        helper = root / 'usr/local/lib/velum/velum_guard.py'
        # A failed bind after supervisor startup must roll back the new F2
        # lease while the independent filter stays closed.
        helper.chmod(0o600)
        try:
            api('connect', dict(request, settings={'mode': 'tun', 'interface': 'lab0'}))
        except urllib.error.HTTPError as error:
            assert error.code == 400 and 'Kill Switch' in json.load(error)['error']
        else:
            raise AssertionError('managed connection started without a trusted helper')
        finally:
            helper.chmod(0o755)
        wait_for(lambda: network.routing_snapshot() == baseline)
        assert api('status')['state'] != 'running'
        assert api('guard/verify') == {'state': 'pinned', 'filter': 'match'}
        blocked_paths(established)
        assert api('connect', request)['state'] == 'running'
        for phase in ('connected', 'reconnected', 'restored'):
            assert system_guard('status')['tunPresent']
            previous = generation
            generation = system_guard('status')['generation']
            assert previous != generation
            assert api('guard') == {'state': 'selected', 'managed': True, 'generation': generation}
            assert api('guard/verify') == {'state': 'selected', 'filter': 'match'}
            managed_payloads(phase)
            check_forced_uplink()
            if phase == 'connected':
                # Same exception in nft, different credentials. A transport
                # check alone would let this profile replace the live core.
                other = dict(request, uri=request['uri'].replace('velum-local-test', 'wrong-password'))
                core = client_core(daemon)
                policy = table(SYSTEM_TABLE)
                try:
                    api('connect', other)
                except urllib.error.HTTPError as error:
                    assert error.code == 400 and 'guard' in json.load(error)['error']
                else:
                    raise AssertionError('managed guard accepted a different profile')
                assert client_core(daemon) == core and table(SYSTEM_TABLE) == policy
                assert api('disconnect', {})['state'] == 'disconnected'
                wait_for(lambda: network.routing_snapshot() == baseline)
                blocked_paths(established)
                assert api('connect', request)['state'] == 'running'
            elif phase == 'reconnected':
                core = client_core(daemon)
                group = tun_group()
                fd = os.pidfd_open(int(core.name))
                try:
                    if client_core(daemon) != core:
                        raise RuntimeError('client core changed before signal')
                    signal.pidfd_send_signal(fd, signal.SIGKILL)
                finally:
                    os.close(fd)
                check_forced_uplink()
                def recovered():
                    status = api('status')
                    return status['state'] == 'running' and status['reconnectAttempts'] == 1
                wait_for(recovered, daemon)
                assert tun_group() != group and client_core(daemon) != core
                assert table('foreign_lab') == foreign
        daemon.kill()
        assert daemon.wait(timeout=8) == -9
        wait_for(lambda: network.routing_snapshot() == baseline)
        blocked_paths(established)
        assert not system_guard('status')['tunPresent']
    finally:
        network.stop(daemon)
    assert system_guard('disable', '--confirm-unlock', '--generation', generation) == {'state': 'disabled'}
    assert table('foreign_lab') == foreign
    assert network.http_proof(ORIGIN, 'managed-off')['peer'] == '198.18.0.1'
    assert network.http_proof(ORIGIN6, 'managed-off')['peer'] == 'fd00:18::1'
    print('PASS managed guard: pinned domain, failed bind, profile mismatch, HTTP4/6 and DNS, reconnect, core SIGKILL recovery, daemon SIGKILL and disable', flush=True)


def check_system_guard(start_daemon, api, established, baseline, public):
    require_lab()
    require_owner('mnt')
    receipt_file()  # Confirm the fixture's private tmpfs before writing the test copy.
    with SYSTEM_SCRIPT.open('xb') as script:
        script.write((HERE / 'velum_guard.py').read_bytes())
    ctl = system_guard
    options = ['--interface', 'lab0', *ENABLE[1:]]
    enable = ['enable', '--confirm-network-lock', *options]
    rotate_to = ['set-endpoint', *[ALTERNATE if x == ENDPOINT else x for x in options]]
    SYSTEM_SCRIPT.chmod(0o666)
    ctl('status', reject=True)
    SYSTEM_SCRIPT.chmod(0o600)
    assert ctl('status') == {'state': 'disabled'}
    check_managed_guard(start_daemon, api, established, baseline, public)
    run('nft', 'add', 'table', 'inet', SYSTEM_TABLE)
    foreign = table(SYSTEM_TABLE)
    for action in (enable, ['disable'], ['recover']):
        ctl(*action, reject=True)
        assert table(SYSTEM_TABLE) == foreign
    run('nft', 'delete', 'table', 'inet', SYSTEM_TABLE)
    ctl('enable', *options, reject=True)
    for bad in ('127.0.0.1', '224.0.0.1', '198.18.0.1', '198.18.0.255', '172.28.0.1', 'vpn.invalid', '::1'):
        ctl(*[bad if x == ENDPOINT else x for x in enable], reject=True)
    for bad in ('0', '53', '853', '65536'):
        ctl(*enable[:-1], bad, reject=True)
    assert ctl('plan', *options)['state'] == 'preview'
    assert ctl('status') == {'state': 'disabled'}
    ctl(*enable, crash='before')
    assert ctl('recover') == {'state': 'disabled'}
    ctl(*enable, crash='after')
    expect_drop(lambda: established.send(b'pending'))
    ctl('disable', reject=True)
    run('nft', 'add', 'rule', 'inet', SYSTEM_TABLE, 'output', 'drop')
    changed = table(SYSTEM_TABLE)
    ctl('recover', reject=True)
    assert table(SYSTEM_TABLE) == changed
    # Undo exactly the test's own added rule, leaving all other handles intact.
    handle = json.loads(changed)['nftables'][-1]['rule']['handle']
    run('nft', 'delete', 'rule', 'inet', SYSTEM_TABLE, 'output', 'handle', str(handle))
    assert ctl('recover')['state'] == 'locked'
    # A third party edits the existing table after nft -c. Never remove its
    # chain just because the original table still has the same handle.
    ctl('disable', reject=True, crash='edit')
    changed = table(SYSTEM_TABLE)
    assert 'late_writer' in changed
    ctl('recover', reject=True)
    assert table(SYSTEM_TABLE) == changed
    run('nft', 'delete', 'chain', 'inet', SYSTEM_TABLE, 'late_writer')
    assert ctl('recover')['state'] == 'locked'
    print('PASS administrator CLI: late chain after dry run preserved', flush=True)
    journal, = Path('/run/velum-guard').glob('net-*.json')
    saved = journal.read_bytes()
    # Losing the ownership record during nft -c must not unlock traffic or
    # recreate the missing record from the guard's stale in-memory copy.
    original = table(SYSTEM_TABLE)
    moved = journal.with_suffix('.moved')
    assert not os.path.lexists(moved)
    ctl('disable', reject=True, crash='journal')
    assert not os.path.lexists(journal) and moved.read_bytes() == saved
    assert table(SYSTEM_TABLE) == original
    expect_drop(lambda: established.send(b'journal-moved'))
    moved.rename(journal)
    assert ctl('status')['state'] == 'locked'
    print('PASS administrator CLI: lost ownership journal after dry run preserves OUTPUT lock', flush=True)
    journal.chmod(0o644)
    ctl('disable', reject=True)
    journal.chmod(0o600)
    journal.write_bytes(saved.replace(b'8443', b'8444'))
    ctl('recover', reject=True)
    journal.write_bytes(saved)
    copy = journal.with_suffix('.copy')
    os.link(journal, copy)
    ctl('disable', reject=True)
    journal.unlink()
    journal.symlink_to(copy)
    ctl('disable', reject=True)
    journal.unlink()
    copy.rename(journal)
    with open('/proc/self/ns/net', 'rb', buffering=0) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        ctl('disable', reject=True)
    blocked_paths(established)
    print('PASS administrator CLI: explicit opt-in, collisions, tampering, lock and interrupted enable', flush=True)

    for server in (ENDPOINT, ALTERNATE):
        if server == ALTERNATE:
            ctl(*rotate_to, crash='before')
            assert ctl('recover')['endpoint'] == ENDPOINT
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as old:
                old.connect((ENDPOINT, 8443))
                old.send(b'allowed')
                ctl(*rotate_to, crash='after')
                expect_drop(lambda: old.send(b'revoked'))
            assert ctl('recover')['endpoint'] == ALTERNATE
            updated = journal.read_bytes()
            journal.write_bytes(saved)
            ctl('disable', reject=True)
            journal.write_bytes(updated)
        daemon = start_daemon()
        try:
            wait_for(lambda: api('status'), daemon)
            request = {'uri': f'hy2://velum-local-test@{server}:8443?sni=localhost'}
            if server == ENDPOINT:
                check_guard_paths(api, journal, request, baseline)
            assert api('guard') == {'state': 'pinned'}
            check_filter(api, journal, 'pinned', 'match')
            result = api('connect', request)
            assert result['state'] == 'running', result
            ctl('disable', reject=True)
            assert api('guard') == {'state': 'pinned'}
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
                expect_drop(lambda: probe.sendto(b'unselected', (ORIGIN, 8080)), 'tun_')
            ctl(*rotate_to, reject=True)
            if server == ENDPOINT:
                check_group_collision()
                link, = json.loads(run('ip', '-j', '-d', 'link', 'show', 'dev', 'velum0'))
                run('ip', 'link', 'set', 'dev', 'velum0', 'alias', 'unrelated-test-tun')
                try:
                    ctl('allow-tun', reject=True)
                finally:
                    run('ip', 'link', 'set', 'dev', 'velum0', 'alias', link['ifalias'])
                ctl('allow-tun', crash='after')
                assert api('guard') == {'state': 'unconfirmed'}
                check_refused_reconnect(api, daemon, journal, 'pending')
                assert ctl('recover')['tunPresent']
                check_legacy_upgrade(journal)
                check_guarded_handover(api, daemon, journal, request)
                check_live_plan(api, journal)
            else:
                assert ctl('allow-tun')['tunPresent']
                check_session_change(api, journal)
            check_filter(api, journal, 'selected', 'match')
            # A foreign chain leaves both the ownership journal and TUN selection intact.
            run('nft', 'add', 'chain', 'inet', SYSTEM_TABLE, 'late_writer')
            try:
                assert api('guard') == {'state': 'selected'}
                check_refused_reconnect(api, daemon, journal, 'modified')
            finally:
                run('nft', 'delete', 'chain', 'inet', SYSTEM_TABLE, 'late_writer')
            check_filter(api, journal, 'selected', 'match')
            assert network.http_proof(ORIGIN, 'locked')['peer'] == ORIGIN
            assert network.http_proof(ORIGIN6, 'locked')['peer'] == ORIGIN6
            check_dns()
            if server == ENDPOINT:
                check_stalled_core(daemon)
            selected_index = socket.if_nametoindex('velum0')
            daemon.kill()
            assert daemon.wait(timeout=8) == -9
            wait_for(lambda: network.routing_snapshot() == baseline)
            if server == ENDPOINT:
                check_reused_tun(selected_index)
                wait_for(lambda: network.routing_snapshot() == baseline)
            status = ctl('status')
            assert status['state'] == 'locked' and not status['tunPresent']
            blocked_paths(established)
        finally:
            network.stop(daemon)
        print(f'PASS administrator CLI: {server}, TUN ownership, HTTP4/6, DNS, daemon SIGKILL', flush=True)
    check_renamed_tun_unlock(journal)
    ctl('disable', crash='before')
    assert ctl('recover')['state'] == 'locked'
    ctl('disable', crash='after')
    assert ctl('recover') == {'state': 'disabled'} and not journal.exists()
    assert network.http_proof(ORIGIN, 'restored')['peer'] == '198.18.0.1'
    assert network.http_proof(ORIGIN6, 'restored')['peer'] == 'fd00:18::1'
    print('PASS administrator CLI: interrupted disable and explicit recovery', flush=True)
    assert ctl('enable', '--confirm-network-lock', '--interface', 'lab0', '--endpoint', ORIGIN,
               '--protocol', 'tcp', '--port', '8080')['state'] == 'locked'
    assert network.http_proof(ORIGIN, 'tcp-only')['peer'] == '198.18.0.1'
    expect_drop(lambda: established.send(b'wrong-transport'))
    change6 = ['set-endpoint', '--interface', 'lab0', '--endpoint', ORIGIN6, '--protocol', 'tcp', '--port', '8080']
    ctl(*change6, crash='after')
    state = ctl('recover')
    assert state['endpoint'] == ORIGIN6 and state['uplinkPresent']
    daemon = start_daemon()
    try:
        wait_for(lambda: api('status'), daemon)
        assert api('guard') == {'state': 'pinned'}
        check_filter(api, journal, 'pinned', 'match')
    finally:
        network.stop(daemon)
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as revoked:
        revoked.settimeout(.2)
        expect_drop(lambda: revoked.connect((ORIGIN, 8080)))
    # Off-link IPv6 must resolve the gateway, not the remote server.
    gateway = ['fd00:18::2', 'dev', 'lab0']
    if run('ip', '-6', 'neigh', 'show', 'to', *gateway).strip():
        run('ip', '-6', 'neigh', 'del', *gateway)
    assert not run('ip', '-6', 'neigh', 'show', 'to', *gateway).strip()
    assert network.http_proof(ORIGIN6, 'tcp6-cold')['peer'] == 'fd00:18::1'
    assert 'lladdr' in run('ip', '-6', 'neigh', 'show', 'to', *gateway)
    with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as denied:
        for port in (53, 853, 8080):
            expect_drop(lambda: denied.sendto(b'denied', (ORIGIN6, port)))
    alternate_source = 'fd00:18::4'
    run('ip', '-6', 'addr', 'add', alternate_source + '/128', 'dev', 'lab0', 'nodad')
    try:
        with socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as denied:
            denied.settimeout(.2)
            denied.bind((alternate_source, 0))
            expect_drop(lambda: denied.connect((ORIGIN6, 8080)))
    finally:
        run('ip', '-6', 'addr', 'del', alternate_source + '/128', 'dev', 'lab0')
    before = table(SYSTEM_TABLE)
    route = [ORIGIN6 + '/128', 'via', 'fd00:18::3', 'dev', 'lab0']
    run('ip', '-6', 'route', 'add', *route)
    try:
        assert not ctl('status')['uplinkPresent']
        ctl('allow-tun', reject=True)
        assert table(SYSTEM_TABLE) == before
    finally:
        run('ip', '-6', 'route', 'del', *route)
    assert ctl('status')['uplinkPresent']
    assert ctl('set-endpoint', *options)['endpoint'] == ENDPOINT
    with socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as revoked:
        revoked.settimeout(.2)
        expect_drop(lambda: revoked.connect((ORIGIN6, 8080)))
    print('PASS administrator CLI: IPv6 gateway discovery, recovery, path change and revocation', flush=True)
    assert ctl('disable') == ctl('status') == {'state': 'disabled'}
    print('PASS administrator CLI: TCP exception, UDP denied, atomic endpoint swap and disable', flush=True)


def check_guard(folder, bindir, public):
    baseline = network.routing_snapshot()
    assert network.http_proof(ORIGIN, 'before')['peer'] == '198.18.0.1'
    assert network.http_proof(ORIGIN6, 'before')['peer'] == 'fd00:18::1'
    run('nft', 'add', 'table', 'inet', 'guard_probe')
    for chain, priority in [('before', 9), ('after', 11)]:
        run('nft', 'add', 'chain', 'inet', 'guard_probe', chain,
            f'{{ type filter hook output priority {priority}; policy accept; }}')
        run('nft', 'add', 'rule', 'inet', 'guard_probe', chain, 'oifname', 'lab0',
            'meta', 'l4proto', '{ tcp, udp }', 'counter')
        # QUIC ACKs to the allowed transport can interleave with a forced
        # direct probe. Count the probed address family, protocol and port only.
        for proto, address in [('ip', ORIGIN), ('ip6', ORIGIN6)]:
            for transport, port in [('tcp', '8080'), ('udp', '53')]:
                label = 'forced_' + proto + '_' + transport + '_' + chain
                run('nft', 'add', 'chain', 'inet', 'guard_probe', label,
                    f'{{ type filter hook output priority {priority}; policy accept; }}')
                run('nft', 'add', 'rule', 'inet', 'guard_probe', label, 'oifname', 'lab0',
                    proto, 'daddr', address, transport, 'dport', port, 'counter')
        run('nft', 'add', 'chain', 'inet', 'guard_probe', 'tun_' + chain,
            f'{{ type filter hook output priority {priority}; policy accept; }}')
        run('nft', 'add', 'rule', 'inet', 'guard_probe', 'tun_' + chain, 'oifname', 'velum0',
            'ip', 'daddr', ORIGIN, 'udp', 'dport', '8080', 'counter')
    run('nft', 'add', 'table', 'inet', 'foreign_lab')
    foreign = table('foreign_lab')
    run('nft', 'add', 'table', 'inet', TABLE)
    collision = table(TABLE)
    guard(*ENABLE, reject=True)
    guard('disable', '0' * 32 + '.' + '0' * 64, reject=True)
    assert table(TABLE) == collision
    # Remove just the deliberately conflicting table created by the test.
    run('nft', 'delete', 'table', 'inet', TABLE)
    guard(*ENABLE[:-1], '53', reject=True)

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as established:
        established.settimeout(4)
        established.connect((ORIGIN, 8080))
        established.send(b'before')
        assert established.recv(256) == b'before198.18.0.1'
        receipt = guard(*ENABLE)
        assert guard('status', receipt) == 'verified'
        guard('allow-tun', receipt, reject=True)
        run('ip', 'link', 'add', 'velum0', 'type', 'dummy')
        run('ip', 'link', 'set', 'velum0', 'up')
        guard('allow-tun', receipt, reject=True)
        run('ip', 'link', 'del', 'velum0')
        guard('disable', '0' * 32 + receipt[32:], reject=True)
        assert guard('status', receipt) == 'verified'
        blocked_paths(established)
        print('PASS default drop before startup, IPv4/IPv6, direct DNS, old UDP and wrong transport', flush=True)

        token = secrets.token_hex(32)
        token_file = folder / 'token'
        token_file.write_text(token)
        token_file.chmod(0o600)
        env = dict(os.environ, SSL_CERT_FILE=str(folder / 'cert.pem'),
                   DBUS_SYSTEM_BUS_ADDRESS='unix:path=/nonexistent-velum-lab-bus')
        def api(path, body=None):
            data = None if body is None else json.dumps(body).encode()
            request = urllib.request.Request('http://127.0.0.1:27841/v1/' + path, data=data,
                                             headers={'Authorization': 'Bearer ' + token,
                                                      'Content-Type': 'application/json'})
            with network.HTTP.open(request, timeout=20) as response:
                return json.load(response)

        def start_daemon(installed=False):
            prefix = ['chroot', str(installed_guard_root(folder, bindir))] if installed else []
            with (folder / 'daemon.log').open('a') as log:
                return subprocess.Popen([*prefix, str(bindir / 'velumd'), '--tun', '--interface', 'lab0',
                                           '--core', str(network.CORE), '--xray', str(network.XRAY),
                                           '--token-file', str(token_file)],
                                          stdout=log, stderr=log, env=env)

        guard('disable', receipt)
        managed(*ENABLE)
        check_receipt()
        path = receipt_file()
        previous_index = None
        server = ENDPOINT
        for phase, target in [('startup', ENDPOINT), ('recovery', ENDPOINT),
                              ('rotation', ALTERNATE), ('rollback', ENDPOINT)]:
            if target != server:
                rotate(server, target)
                server = target
            original = [obj for obj in json.loads(table(TABLE))['nftables'] if 'velum0' not in json.dumps(obj)]
            daemon = start_daemon()
            try:
                wait_for(lambda: api('status'), daemon)
                assert api('guard') == {'state': 'absent'}
                if phase == 'startup':
                    # The CLI may be installing its first guard. No journal
                    # exists yet, but starting a TUN must already be excluded.
                    with open('/proc/self/ns/net', 'rb', buffering=0) as writer:
                        fcntl.flock(writer, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        try:
                            api('connect', {'uri': f'hy2://velum-local-test@{server}:8443?sni=localhost'})
                        except urllib.error.HTTPError as error:
                            assert error.code == 400 and 'guard' in json.load(error)['error'], error
                        else:
                            raise AssertionError('daemon raced first guard installation before journal creation')
                    assert network.routing_snapshot() == baseline
                    assert 'velum0' not in dict(socket.if_nameindex()).values()
                    print('PASS initial guard setup excludes TUN startup before a journal exists', flush=True)
                result = api('connect', {'uri': f'hy2://velum-local-test@{server}:8443?sni=localhost'})
                assert result['state'] == 'running', result
                index = socket.if_nametoindex('velum0')
                assert index != previous_index
                previous_index = index
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
                    expect_drop(lambda: probe.sendto(b'unselected', (ORIGIN, 8080)), 'tun_')
                with open('/proc/self/ns/net', 'rb', buffering=0) as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    managed('allow-tun', reject=True)
                managed('status')
                old = path.read_text()
                managed('allow-tun')
                assert json.loads(table(TABLE))['nftables'][:-1] == original
                guard('disable', old, reject=True)
                managed('allow-tun', reject=True)
                assert network.http_proof(ORIGIN, 'vpn')['peer'] == ORIGIN
                assert network.http_proof(ORIGIN6, 'vpn')['peer'] == ORIGIN6
                check_dns()
                print(f'PASS {phase}: locked command refused, pinned Hysteria2, TCP v4/v6 and DNS via TUN', flush=True)
                daemon.kill()
                assert daemon.wait(timeout=8) == -9
                wait_for(lambda: network.routing_snapshot() == baseline)
                managed('allow-tun', reject=True)
                managed('status')
                blocked_paths(established)
                print('PASS SIGKILL velumd, TUN gone, OUTPUT guard remains active', flush=True)
            finally:
                network.stop(daemon)
        selected = path.read_text()
        managed('disable')
        assert not path.exists() and table('foreign_lab') == foreign
        assert network.http_proof(ORIGIN, 'after')['peer'] == '198.18.0.1'
        assert network.http_proof(ORIGIN6, 'after')['peer'] == 'fd00:18::1'
        tcp_only = guard('enable', '--endpoint', ORIGIN, '--protocol', 'tcp', '--port', '8080')
        assert network.http_proof(ORIGIN, 'tcp-only')['peer'] == '198.18.0.1'
        expect_drop(lambda: established.send(b'wrong-transport'))
        resumed = guard('set-endpoint', tcp_only, *ENABLE[1:])
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as revoked:
            revoked.settimeout(.2)
            expect_drop(lambda: revoked.connect((ORIGIN, 8080)))
        guard('disable', resumed)
        check_system_guard(start_daemon, api, established, baseline, public)
        assert table('foreign_lab') == foreign
        new = guard(*ENABLE)
        guard('disable', selected, reject=True)
        assert guard('status', new) == 'verified'
        run('ip', 'link', 'set', 'lab0', 'down')
        run('ip', 'link', 'set', 'lab0', 'name', 'original0')
        run('ip', 'link', 'add', 'lab0', 'type', 'veth', 'peer', 'name', 'impostor')
        run('ip', 'link', 'set', 'impostor', 'up')
        run('ip', 'link', 'set', 'lab0', 'up')
        run('ip', 'addr', 'add', '198.18.0.4/24', 'dev', 'lab0')
        guard('set-endpoint', new, *ENABLE[1:], reject=True)
        assert guard('status', new) == 'verified'
        print('PASS same-name replacement uplink refused', flush=True)
        run('nft', 'add', 'rule', 'inet', TABLE, 'output', 'drop')
        changed = table(TABLE)
        guard('disable', new, reject=True)
        assert table(TABLE) == changed and table('foreign_lab') == foreign
        print('PASS scoped removal, foreign table preserved, stale and altered receipts refused', flush=True)


def isolated(bindir):
    require_lab()
    require_owner('mnt')
    network.require_isolation(is_peer=False)
    if {name for _, name in socket.if_nameindex()} != {'lo'}:
        raise RuntimeError('client namespace is not empty')
    run('mount', '--make-rprivate', '/')
    run('mount', '-t', 'tmpfs', '-o', 'mode=0755', 'tmpfs', '/run')
    with tempfile.TemporaryDirectory(prefix='velum-guard-') as tmp:
        folder = Path(tmp)
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
                        '-nodes', '-keyout', str(folder / 'key.pem'), '-out', str(folder / 'cert.pem'),
                        '-days', '1', '-subj', '/CN=Velum guard lab', '-addext',
                        'subjectAltName=DNS:localhost,IP:198.18.0.2,IP:198.18.0.3,IP:1.1.1.1'],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        keys = run(str(network.CORE), 'generate', 'reality-keypair').splitlines()
        private = next(line.split(':', 1)[1].strip() for line in keys if line.startswith('PrivateKey:'))
        public = next(line.split(':', 1)[1].strip() for line in keys if line.startswith('PublicKey:'))
        (folder / 'reality-private').write_text(private)
        peer = subprocess.Popen(['unshare', '--net', sys.executable, '-B', str(Path(__file__).resolve()),
                                 '--bin-dir', str(bindir), '--peer', tmp])
        try:
            wait_for(lambda: os.readlink(f'/proc/{peer.pid}/ns/net') != os.readlink('/proc/self/ns/net'), peer)
            run('ip', 'link', 'set', 'lo', 'up')
            run('ip', 'link', 'add', 'lab0', 'type', 'veth', 'peer', 'name', 'lab1')
            run('ip', 'link', 'set', 'lab1', 'netns', str(peer.pid))

            def remote(*args):
                run('nsenter', '-t', str(peer.pid), '-n', '--', 'ip', *args)

            remote('link', 'set', 'lo', 'up')
            remote('link', 'set', 'lab1', 'up')
            remote('addr', 'add', '198.18.0.2/24', 'dev', 'lab1')
            remote('addr', 'add', ALTERNATE + '/24', 'dev', 'lab1')
            remote('-6', 'addr', 'add', 'fd00:18::2/64', 'dev', 'lab1', 'nodad')
            for addr in ('198.19.0.2', '198.20.0.2', '1.1.1.1'):
                remote('addr', 'add', addr + '/32', 'dev', 'lo')
            for addr in ('fd00:19::2', 'fd00:20::2'):
                remote('-6', 'addr', 'add', addr + '/128', 'dev', 'lo', 'nodad')
            run('ip', 'link', 'set', 'lab0', 'up')
            run('ip', 'addr', 'add', '198.18.0.1/24', 'dev', 'lab0')
            run('ip', '-6', 'addr', 'add', 'fd00:18::1/64', 'dev', 'lab0', 'nodad')
            run('ip', 'route', 'add', 'default', 'via', ENDPOINT)
            run('ip', '-6', 'route', 'add', 'default', 'via', 'fd00:18::2')
            (folder / 'network-ready').touch()
            wait_for(lambda: (folder / 'peer-ready').exists(), peer)
            wait_for(lambda: 'tentative' not in run('ip', '-6', 'addr', 'show', 'dev', 'lab0'))
            cfg = json.loads((folder / 'server.json').read_text())
            inbound, = [item for item in cfg['inbounds'] if item['type'] == 'hysteria2']
            inbound['listen'] = ALTERNATE
            cfg['inbounds'] = [inbound]
            config = folder / 'alternate.json'
            config.write_text(json.dumps(cfg))
            if os.readlink(f'/proc/{peer.pid}/ns/net') in (os.readlink('/proc/self/ns/net'),
                                                         os.environ['VELUM_NETWORK_HOST_NETNS']):
                raise RuntimeError('missing isolated peer namespace')
            with (folder / 'alternate.log').open('w') as log:
                alternate = subprocess.Popen(['nsenter', '-t', str(peer.pid), '-n', '--',
                                              str(network.CORE), 'run', '-c', str(config)], stdout=log, stderr=log)
            try:
                check_guard(folder, bindir, public)
                assert alternate.poll() is None
            finally:
                network.stop(alternate)
        finally:
            network.stop(peer)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--bin-dir', type=Path, default=network.ROOT / 'bin')
    parser.add_argument('--slow-host', action='store_true',
                        help='Allow 300s instead of 75s for the whole suite on CPU-limited hosts. Individual deadlines stay unchanged.')
    parser.add_argument('--isolated', action='store_true', help=argparse.SUPPRESS)
    parser.add_argument('--peer', type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    bindir = args.bin_dir.resolve()
    network.CORE = bindir / 'sing-box'
    network.XRAY = bindir / 'xray'
    if args.peer:
        require_lab()
        return network.peer(args.peer)
    if args.isolated:
        return isolated(bindir)
    if sys.platform != 'linux' or os.geteuid() == 0 or not __debug__:
        parser.error('run as an ordinary Linux user with assertions enabled')
    for name in ['velumd', 'sing-box', 'xray']:
        if not (bindir / name).is_file():
            parser.error(f'missing lab binary {name}')
    env = dict(os.environ, VELUM_TEST_ENDPOINT_LISTEN=ENDPOINT)
    for name in ('net', 'mnt', 'pid'):
        env[f'VELUM_NETWORK_HOST_{name.upper()}NS'] = os.readlink('/proc/self/ns/' + name)
    subprocess.run(['unshare', '--user', '--map-root-user', '--mount', '--net', '--pid', '--fork',
                    '--mount-proc', '--kill-child=KILL', sys.executable, '-B', str(Path(__file__).resolve()),
                    '--bin-dir', str(bindir), '--isolated'], check=True, timeout=300 if args.slow_host else 75, env=env)


if __name__ == '__main__':
    main()
