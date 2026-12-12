"""Opt-in OUTPUT guard for a disposable Velum Linux network namespace only."""
import argparse
import fcntl
import hashlib
import ipaddress
import json
import os
import re
import secrets
import socket
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

TABLE = 'velum_guard_lab'
CHAIN = 'output'
RECEIPT_SIZE = 32 + 1 + 64
COMMAND_ENV = {'PATH': os.defpath + ':/usr/sbin:/sbin', 'LC_ALL': 'C'}
# Linux nsfs.h _IO(0xb7, 0x1)
NS_GET_USERNS = 0xb701


def require_lab():
    if sys.platform != 'linux' or os.geteuid() != 0:
        raise RuntimeError('requires an isolated, unprivileged user and network namespace')
    mapping = Path('/proc/self/uid_map').read_text().split()
    if len(mapping) != 3 or mapping[0] != '0' or int(mapping[1]) <= 0 or mapping[2] != '1':
        raise RuntimeError('requires one non-root UID mapped to namespace root')
    require_owner('net')


def require_owner(kind):
    ns = os.open('/proc/self/ns/' + kind, os.O_RDONLY)
    try:
        owner = fcntl.ioctl(ns, NS_GET_USERNS)
        try:
            if not os.path.samestat(os.fstat(owner), os.stat('/proc/self/ns/user')):
                raise RuntimeError(f'{kind} namespace does not belong to this isolated user namespace')
        finally:
            os.close(owner)
    finally:
        os.close(ns)


def nft(*args, batch=None):
    require_lab()
    result = subprocess.run(['nft', '-jan', *args], input=batch, text=True, capture_output=True,
                            check=False, timeout=5, env=COMMAND_ENV)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or 'nft failed')
    if not result.stdout.strip():
        return []
    return [entry for entry in json.loads(result.stdout)['nftables'] if 'metainfo' not in entry]


def link_index(name, kind):
    require_lab()
    data = subprocess.check_output(['ip', '-j', '-d', 'link', 'show', 'dev', name],
                                   timeout=5, env=COMMAND_ENV, stderr=subprocess.PIPE)
    link, = json.loads(data)
    info = link.get('linkinfo', {})
    if ('UP' not in link['flags'] or info.get('info_kind') != kind or
            (kind == 'tun' and info.get('info_data', {}).get('type') != 'tun')):
        raise RuntimeError(f'expected an active {kind} device named {name}')
    return int(link['ifindex'])


def marker(nonce):
    return 'velum-guard-' + hashlib.sha256(nonce.encode()).hexdigest()


def receipt(objects, nonce):
    # nft renders meta oif as a name while a link exists, then as its
    # numeric index after deletion. Keep oifname as a separate selector.
    for obj in objects:
        for expr in obj.get('rule', {}).get('expr', []):
            match = expr.get('match', {})
            if match.get('left') == {'meta': {'key': 'oif'}}:
                raw = str(match['right'])
                match['right'] = int(raw) if raw.isdecimal() else socket.if_nametoindex(raw)
    net = os.stat('/proc/self/ns/net')
    encoded = json.dumps([net.st_dev, net.st_ino, objects], sort_keys=True).encode()
    return nonce + '.' + hashlib.sha256(encoded).hexdigest()


def verified(token):
    if not re.fullmatch('[0-9a-f]{32}\\.[0-9a-f]{64}', token):
        raise ValueError('invalid receipt')
    nonce = token.split('.')[0]
    objects = nft('list', 'table', 'inet', TABLE)
    table = objects[0]['table']
    if (table['name'] != TABLE or table['family'] != 'inet' or
            table.get('comment') != marker(nonce) or
            not secrets.compare_digest(receipt(objects, nonce), token)):
        raise RuntimeError('ownership receipt mismatch or changed table, refusing operation')
    return objects


def install(commands, previous, nonce, *, remove_handle=None):
    # The receipt covers the kernel objects echoed by this transaction.
    # Never adopt additional rules found by a later table dump.
    batch = '\n'.join(commands) + '\n'
    if remove_handle is not None:
        # Delete and add together. The new handle invalidates old receipts
        # even if a future interface eventually recycles an earlier index.
        batch = f'delete rule inet {TABLE} {CHAIN} handle {remove_handle}\n' + batch
    events = nft('--echo', '-f', '-', batch=batch)
    if events and 'delete' in events[0]:
        deletion = events.pop(0)['delete']['rule']['handle']
        if deletion != remove_handle:
            raise RuntimeError('unexpected deletion receipt, discard this namespace')
    added = [event.get('create') or event['add'] for event in events]
    if len(added) != len(commands):
        raise RuntimeError('incomplete transaction receipt, discard this namespace')
    token = receipt(previous + added, nonce)
    verified(token)
    return token


def endpoint_rule(args, previous=None):
    addr = ipaddress.IPv4Address(args.endpoint)
    if addr not in ipaddress.IPv4Network('198.18.0.0/15') or not 1 <= args.port <= 65535 or args.port in (53, 853):
        raise ValueError('expected a numeric lab endpoint and a non-DNS transport port')
    uplink = link_index('lab0', 'veth')
    if previous is not None and uplink != rule_index(previous):
        raise RuntimeError('previous uplink changed, refusing endpoint update')
    data = subprocess.check_output(['ip', '-j', '-4', 'route', 'get', str(addr), 'oif', 'lab0'],
                                   timeout=5, env=COMMAND_ENV, stderr=subprocess.PIPE)
    route, = json.loads(data)
    if route.get('dev') != 'lab0' or route.get('type', 'unicast') != 'unicast':
        raise ValueError('expected a unicast destination via lab0')
    return (f'add rule inet {TABLE} {CHAIN} meta oifname "lab0" meta oif {uplink} '
            f'meta oifkind "veth" meta skuid 0 ip daddr {addr} {args.protocol} dport {args.port} accept')


def enable(args):
    nonce = secrets.token_hex(16)
    add = f'add rule inet {TABLE} {CHAIN}'
    return install([
        f'create table inet {TABLE} {{ comment "{marker(nonce)}"; }}',
        f'add chain inet {TABLE} {CHAIN} {{ type filter hook output priority 10; policy drop; }}',
        f'{add} meta oifname "lo" ip daddr 127.0.0.0/8 accept',
        f'{add} meta oifname "lo" ip6 daddr ::1 accept',
        endpoint_rule(args),
    ], [], nonce)


def interface_rule(objects, name):
    # A replacement is appended by nft. Do not rely on the order of the
    # endpoint and TUN rules when replacing either of them a second time.
    matches = [obj for obj in objects if any(
        expr.get('match', {}).get('left') == {'meta': {'key': 'oifname'}}
        and expr['match']['right'] == name for expr in obj.get('rule', {}).get('expr', []))]
    if len(matches) != 1:
        raise RuntimeError('unexpected interface rule layout')
    return matches[0]


def replace_rule(objects, old, new, nonce):
    previous = [obj for obj in objects if obj is not old]
    return install([new], previous, nonce, remove_handle=int(old['rule']['handle']))


def rule_index(obj):
    indices = [expr['match']['right'] for expr in obj['rule']['expr']
               if expr.get('match', {}).get('left') == {'meta': {'key': 'oif'}}]
    if len(indices) != 1:
        raise RuntimeError('missing or ambiguous interface index')
    return indices[0]


def allow_tun(objects, nonce):
    index = link_index('velum0', 'tun')
    rule = (f'add rule inet {TABLE} {CHAIN} meta oifname "velum0" meta oif {index} '
            'meta oifkind "tun" accept')
    if len(objects) == 6:
        # verified() checked the entire table and normalized oif to ifindex.
        old = interface_rule(objects, 'velum0')
        if rule_index(old) in dict(socket.if_nameindex()):
            raise RuntimeError('previous TUN index is still present or cannot be verified')
        return replace_rule(objects, old, rule, nonce)
    if len(objects) != 5:
        raise RuntimeError('unexpected table layout')
    return install([rule], objects, nonce)


def receipt_file():
    # Never write receipts into the host runtime directory, even when only
    # the network and user namespaces have been isolated.
    require_owner('mnt')
    root = Path('/run')
    info = root.lstat()
    device = f'{os.major(info.st_dev)}:{os.minor(info.st_dev)}'
    if stat.S_ISDIR(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022:
        for line in Path('/proc/self/mountinfo').read_text().splitlines():
            fields = line.split()
            if (fields[2:5] == [device, '/', '/run'] and fields[6:8] == ['-', 'tmpfs']):
                return root / f'velum-guard-lab-{os.stat("/proc/self/ns/net").st_ino}.receipt'
    raise RuntimeError('managed mode requires a private lab tmpfs mounted at /run')


def read_receipt(path):
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1
            or stat.S_IMODE(info.st_mode) != 0o600 or info.st_size != RECEIPT_SIZE):
        raise RuntimeError('unsafe receipt file')
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as current:
        if not os.path.samestat(info, os.fstat(fd)):
            raise RuntimeError('changed receipt file')
        return current.read(RECEIPT_SIZE + 1).decode('ascii')


def managed_operation(args):
    path = receipt_file()
    if args.operation == 'enable':
        if os.path.lexists(path):
            raise RuntimeError('existing receipt, refusing to overwrite')
    else:
        args.receipt = read_receipt(path)
    if args.operation == 'status':
        return apply_operation(args)
    if args.operation == 'disable':
        apply_operation(args)
        path.unlink()
        return
    # Reserve the space before changing nftables. A crash between the two
    # commits leaves a blocked namespace. Never reconstruct a lost receipt.
    fd, pending = tempfile.mkstemp(prefix='.velum-guard-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb', buffering=0) as out:
            os.fchmod(fd, 0o600)
            os.posix_fallocate(fd, 0, RECEIPT_SIZE)
            token = apply_operation(args)
            if out.write(token.encode('ascii')) != RECEIPT_SIZE:
                raise RuntimeError('short receipt write, discard this namespace')
            os.fsync(fd)
        os.replace(pending, path)
    finally:
        Path(pending).unlink(missing_ok=True)
    return 'verified'


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--managed', action='store_true', help='keep the receipt in the private lab /run')
    sub = parser.add_subparsers(dest='operation', required=True)
    for command in ('enable', 'set-endpoint', 'allow-tun', 'status', 'disable'):
        operation = sub.add_parser(command, allow_abbrev=False)
        if command != 'enable':
            operation.add_argument('receipt', nargs='?')
        if command in ('enable', 'set-endpoint'):
            operation.add_argument('--endpoint', required=True)
            operation.add_argument('--protocol', choices=('tcp', 'udp'), required=True)
            operation.add_argument('--port', type=int, required=True)
    args = parser.parse_args()
    if args.operation != 'enable' and (args.receipt is not None) == args.managed:
        parser.error('supply exactly one of --managed or an explicit receipt')
    require_lab()
    # Serialize cooperating commands without a lock file on the host.
    with open('/proc/self/ns/net', 'rb', buffering=0) as ns:
        fcntl.flock(ns, fcntl.LOCK_EX | fcntl.LOCK_NB)
        result = managed_operation(args) if args.managed else apply_operation(args)
        if result is not None:
            print(result)


def apply_operation(args):
    if args.operation == 'enable':
        return enable(args)
    objects = verified(args.receipt)
    nonce = args.receipt.split('.')[0]
    if args.operation == 'set-endpoint':
        old = interface_rule(objects, 'lab0')
        return replace_rule(objects, old, endpoint_rule(args, old), nonce)
    if args.operation == 'allow-tun':
        return allow_tun(objects, nonce)
    if args.operation == 'disable':
        handle = int(objects[0]['table']['handle'])
        nft('delete', 'table', 'inet', 'handle', str(handle))
        return
    return 'verified'


if __name__ == '__main__':
    try:
        main()
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError, KeyError, IndexError) as error:
        sys.exit(f'guard: {error}')
