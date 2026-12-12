#!/usr/bin/env python3
"""Opt-in OUTPUT guard for a disposable Velum Linux network namespace only."""
import argparse
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import socket
import subprocess
import sys

TABLE = 'velum_guard_lab'
CHAIN = 'output'
COMMAND_ENV = {'PATH': os.defpath + ':/usr/sbin:/sbin', 'LC_ALL': 'C'}
# Linux nsfs.h _IO(0xb7, 0x1)
NS_GET_USERNS = 0xb701


def require_lab():
    if sys.platform != 'linux' or os.geteuid() != 0:
        raise RuntimeError('requires an isolated, unprivileged user and network namespace')
    mapping = Path('/proc/self/uid_map').read_text().split()
    if len(mapping) != 3 or mapping[0] != '0' or int(mapping[1]) <= 0 or mapping[2] != '1':
        raise RuntimeError('requires one non-root UID mapped to namespace root')
    net = os.open('/proc/self/ns/net', os.O_RDONLY)
    try:
        owner = fcntl.ioctl(net, NS_GET_USERNS)
        try:
            if not os.path.samestat(os.fstat(owner), os.stat('/proc/self/ns/user')):
                raise RuntimeError('network does not belong to this isolated user namespace')
        finally:
            os.close(owner)
    finally:
        os.close(net)


def nft(*args, batch=None):
    require_lab()
    result = subprocess.run(['nft', '-jan', *args], input=batch, text=True, capture_output=True,
                            timeout=5, env=COMMAND_ENV)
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
    if remove_handle is not None and events and 'delete' in events[0]:
        if events.pop(0)['delete']['rule']['handle'] != remove_handle:
            raise RuntimeError('unexpected deletion receipt, discard this namespace')
    added = [event.get('create') or event['add'] for event in events]
    if len(added) != len(commands):
        raise RuntimeError('incomplete transaction receipt, discard this namespace')
    token = receipt(previous + added, nonce)
    verified(token)
    return token


def enable(args):
    addr = ipaddress.IPv4Address(args.endpoint)
    if addr not in ipaddress.IPv4Network('198.18.0.0/15') or not 1 <= args.port <= 65535 or args.port in (53, 853):
        raise ValueError('expected a numeric lab endpoint and a non-DNS transport port')
    uplink = link_index('lab0', 'veth')
    nonce = secrets.token_hex(16)
    add = f'add rule inet {TABLE} {CHAIN}'
    return install([
        f'create table inet {TABLE} {{ comment "{marker(nonce)}"; }}',
        f'add chain inet {TABLE} {CHAIN} {{ type filter hook output priority 10; policy drop; }}',
        f'{add} meta oifname "lo" ip daddr 127.0.0.0/8 accept',
        f'{add} meta oifname "lo" ip6 daddr ::1 accept',
        f'{add} meta oifname "lab0" meta oif {uplink} meta oifkind "veth" meta skuid 0 ip daddr {addr} '
        f'{args.protocol} dport {args.port} accept',
    ], [], nonce)


def allow_tun(objects, nonce):
    index = link_index('velum0', 'tun')
    remove_handle = None
    if len(objects) == 6:
        # verified() checked the entire table and normalized oif to ifindex.
        old = objects[-1]['rule']
        indices = [expr['match']['right'] for expr in old['expr']
                   if expr.get('match', {}).get('left') == {'meta': {'key': 'oif'}}]
        if len(indices) != 1 or indices[0] in dict(socket.if_nameindex()):
            raise RuntimeError('previous TUN index is still present or cannot be verified')
        remove_handle = int(old['handle'])
        objects = objects[:-1]
    elif len(objects) != 5:
        raise RuntimeError('unexpected table layout')
    return install([f'add rule inet {TABLE} {CHAIN} meta oifname "velum0" meta oif {index} '
                    'meta oifkind "tun" accept'], objects, nonce, remove_handle=remove_handle)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    sub = parser.add_subparsers(dest='operation', required=True)
    start = sub.add_parser('enable', allow_abbrev=False)
    start.add_argument('--endpoint', required=True)
    start.add_argument('--protocol', choices=('tcp', 'udp'), required=True)
    start.add_argument('--port', type=int, required=True)
    for command in ('allow-tun', 'status', 'disable'):
        sub.add_parser(command).add_argument('receipt')
    args = parser.parse_args()
    require_lab()
    # Serialize cooperating commands without a lock file on the host.
    with open('/proc/self/ns/net', 'rb', buffering=0) as ns:
        fcntl.flock(ns, fcntl.LOCK_EX | fcntl.LOCK_NB)
        apply_operation(args)


def apply_operation(args):
    if args.operation == 'enable':
        print(enable(args))
        return
    objects = verified(args.receipt)
    if args.operation == 'allow-tun':
        print(allow_tun(objects, args.receipt.split('.')[0]))
    elif args.operation == 'disable':
        handle = int(objects[0]['table']['handle'])
        nft('delete', 'table', 'inet', 'handle', str(handle))
    else:
        print('verified')


if __name__ == '__main__':
    try:
        main()
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError, KeyError, IndexError) as error:
        sys.exit(f'guard: {error}')
