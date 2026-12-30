#!/usr/bin/python3 -IS
"""Opt-in OUTPUT lock for an explicitly pinned Velum Linux TUN endpoint."""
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
from contextlib import ExitStack
from pathlib import Path

TABLE = 'velum_guard'
ROOT = Path('/run/velum-guard')
TUN_ROOT = Path('/run/velum-tun')
ENV = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'LC_ALL': 'C'}
NS_GET_USERNS = 0xb701
MAX_STATE = 16384
INSTALLED = Path('/usr/local/lib/velum/velum_guard.py')
# linux/nsfs.h, enum init_ns_ino
INITIAL_PID_INO = 0xEFFFFFFC


def require_owner(kind):
    with open('/proc/self/ns/' + kind, 'rb', buffering=0) as ns:
        owner = fcntl.ioctl(ns, NS_GET_USERNS)
        try:
            if not os.path.samestat(os.fstat(owner), os.stat('/proc/self/ns/user')):
                raise RuntimeError(f'unexpected {kind} namespace owner')
        finally:
            os.close(owner)


def namespace():
    info = os.stat('/proc/self/ns/net')
    return f'{info.st_dev:x}-{info.st_ino:x}'


def boot():
    value = Path('/proc/sys/kernel/random/boot_id').read_text().strip()
    if not re.fullmatch('[a-f0-9-]{36}', value):
        raise RuntimeError('missing kernel boot identifier')
    return value


def private_dir(path):
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or stat.S_IMODE(info.st_mode) != 0o700:
        raise RuntimeError('expected a private root directory')
    if any(name.startswith('system.posix_acl_') for name in os.listxattr(path)):
        raise RuntimeError('unexpected runtime directory ACL')


def check_namespaces(binding):
    for kind in (('net', 'pid') if binding else ('net', 'pid', 'mnt')):
        current = os.stat('/proc/self/ns/' + kind)
        try:
            same = os.path.samestat(current, os.stat('/proc/1/ns/' + kind))
        except PermissionError:
            # velumd has no CAP_SYS_PTRACE to inspect PID 1. Its private
            # mount namespace is expected under ProtectSystem=strict.
            # Linux 6.12 allocates net namespace inodes dynamically. Compare
            # the per-net procfs entry instead of assuming a fixed number.
            # The inherited namespace lock and private boot-scoped journal
            # independently tie this operation to the approved network.
            if binding and kind == 'net':
                same = os.path.samestat(os.stat('/proc/self/net/dev'), os.stat('/proc/1/net/dev'))
            else:
                same = binding and kind == 'pid' and current.st_ino == INITIAL_PID_INO
        if not same:
            raise RuntimeError('run from the local system console in the initial namespaces')


def preflight(binding):
    if sys.platform != 'linux' or os.geteuid() != 0 or not sys.flags.isolated or not sys.flags.no_site:
        raise RuntimeError('run the trusted Linux administrator copy with python3 -I -S')
    for kind in ('net', 'mnt', 'pid'):
        require_owner(kind)
    mapping = Path('/proc/self/uid_map').read_text().split()
    if mapping != ['0', '0', '4294967295'] and (
            len(mapping) != 3 or mapping[0] != '0' or int(mapping[1]) <= 0 or mapping[2] != '1'):
        raise RuntimeError('unexpected UID mapping')
    # Refuse accidental execution from a user-writable checkout. Administrators
    # must verify the source separately before starting any privileged Python.
    script = Path(__file__).absolute()
    for path in (script, *script.parents):
        if path == Path('/') and mapping[1] != '0':
            break  # In the isolated test only /run is owned by namespace root.
        info = path.lstat()
        if info.st_uid != 0 or info.st_mode & 0o022 or stat.S_ISLNK(info.st_mode):
            raise RuntimeError('use a trusted root-owned copy in a protected directory')
    check_namespaces(binding)
    run = Path('/run').lstat()
    if not stat.S_ISDIR(run.st_mode) or run.st_uid != 0 or run.st_mode & 0o022:
        raise RuntimeError('unsafe runtime directory')
    dev = f'{os.major(run.st_dev)}:{os.minor(run.st_dev)}'
    for line in Path('/proc/self/mountinfo').read_text().splitlines():
        fields = line.split()
        if fields[2:5] == [dev, '/', '/run'] and fields[fields.index('-') + 1] == 'tmpfs':
            return
    raise RuntimeError('expected /run on tmpfs')


def open_private(path, limit):
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1
            or stat.S_IMODE(info.st_mode) != 0o600 or info.st_size > limit):
        raise RuntimeError('invalid root-owned state file')
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    current = os.fdopen(fd, 'rb')
    if not os.path.samestat(info, os.fstat(fd)):
        current.close()
        raise RuntimeError('state file replaced')
    return current


def private_bytes(path, limit):
    with open_private(path, limit) as current:
        info = os.fstat(current.fileno())
        data = current.read(limit + 1)
    if len(data) != info.st_size or len(data) > limit:
        raise RuntimeError('state size changed')
    return data


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def journal_path():
    return ROOT / f'net-{namespace()}.json'


def journal_bytes(record):
    # Version 2 is shared with velumd. Keys, strings and integers use the
    # same compact encoding as Go's encoding/json for this ASCII schema.
    return json.dumps(record, sort_keys=True, separators=(',', ':')).encode()


def journal_snapshot():
    try:
        private_dir(ROOT)
        return private_bytes(journal_path(), MAX_STATE)
    except FileNotFoundError:
        return None


def unique_fields(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError('duplicate JSON field')
    return fields


def hex_token(value, length):
    return isinstance(value, str) and len(value) == length and re.fullmatch('[a-f0-9]+', value) is not None


def check_journal_state(record):
    version = record['version']
    active, pending = record['active'], record.get('pending')
    if active is None and pending is None:
        raise ValueError('empty guard journal')
    if active is not None:
        if (not isinstance(active, dict) or set(active) != {'policy', 'receipt'}
                or not hex_token(active['receipt'], 64)):
            raise ValueError('invalid active guard record')
        check_policy(active['policy'], version)
    if pending is None:
        return
    check_policy(pending, version, pending=True)
    if active is None:
        if pending['tun'] is not None:
            raise ValueError('unexpected TUN in pending enable')
        return
    # A repeated marker could let recovery adopt a recreated copy of the
    # old table without checking any of its original handles.
    current = active['policy']
    if (pending['nonce'] == current['nonce'] or pending['index'] != current['index']
            or pending['interface'] != current['interface']):
        raise ValueError('invalid pending guard identity')
    # A managed transaction can only change the TUN binding or remove
    # the guard. Recovery must never adopt a new transport or profile.
    old, new = current['tun'], pending['tun']
    if new is not None or 'profile' in current or 'profile' in pending:
        if pending != dict(current, nonce=pending['nonce'], tun=new):
            raise ValueError('guard transport or profile changed during TUN selection')
    if new and old and (old['index'] == new['index']
                        or (version == 2 and ('group' not in old or old['group'] == new['group']))):
        raise ValueError('invalid replacement TUN selection')


def read_journal():
    data = journal_snapshot()
    if data is None:
        return {'active': None}, None
    record = json.loads(data, object_pairs_hook=unique_fields)
    required = {'active', 'boot', 'checksum', 'namespace', 'version'}
    if not isinstance(record, dict) or set(record) - {'pending'} != required:
        raise ValueError('invalid guard journal fields')
    version = record['version']
    if type(version) is not int or version not in (1, 2):
        raise ValueError('invalid guard journal version')
    if version == 2 and journal_bytes(record) != data:
        raise ValueError('unexpected guard journal encoding')
    checksum = record.pop('checksum')
    expected = digest(record) if version == 1 else hashlib.sha256(journal_bytes(record)).hexdigest()
    if record['boot'] != boot() or record['namespace'] != namespace() or checksum != expected:
        raise RuntimeError('journal identity or checksum mismatch')
    check_journal_state(record)
    return record, data


class JournalChanged(RuntimeError):
    """The journal is no longer a trusted basis for automated recovery."""


def require_journal(expected):
    # The namespace lock serializes guard commands, not other writers in /run.
    try:
        current = journal_snapshot()
    except (OSError, RuntimeError) as error:
        raise JournalChanged(f'cannot confirm ownership journal: {error}') from error
    if current != expected:
        raise JournalChanged('ownership journal changed, inspect the table and journal before retrying')


def write_journal(active, *, expected, **change):
    path = journal_path()
    if active is None and not change:
        require_journal(expected)
        path.unlink()
        data = None
    else:
        if expected is None:
            ROOT.mkdir(mode=0o700, exist_ok=True)
            private_dir(ROOT)
            # RuntimeDirectory may exist even without nft. Preserve this marker
            # through disable so uninstall checks for an orphaned table.
            marker = ROOT / 'nft-used'
            try:
                os.close(os.open(marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
            except FileExistsError:
                private_bytes(marker, 0)
        else:
            require_journal(expected)
        state = dict(version=2, boot=boot(), namespace=namespace(), active=active, **change)
        check_journal_state(state)
        state['checksum'] = hashlib.sha256(journal_bytes(state)).hexdigest()
        data = journal_bytes(state)
        if len(data) > MAX_STATE:
            raise RuntimeError('journal too large')
        fd, name = tempfile.mkstemp(dir=ROOT, prefix='.pending-')
        try:
            with os.fdopen(fd, 'wb') as out:
                os.fchmod(fd, 0o600)
                out.write(data)
                out.flush()
                os.fsync(fd)
            require_journal(expected)
            os.replace(name, path)
        finally:
            Path(name).unlink(missing_ok=True)
    parent = os.open(ROOT, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(parent)
    finally:
        os.close(parent)
    return data


def ip(*args):
    return json.loads(subprocess.check_output(['ip', '-j', *args], env=ENV, stderr=subprocess.PIPE, timeout=5))


def routable6(address):
    return (address.scope_id is None and (address in ipaddress.IPv6Network('2000::/3')
            or address in ipaddress.IPv6Network('fc00::/7'))
            and address not in ipaddress.IPv6Network('fdfe:7665:6c75::/126'))


def uplink_path(addr, name):
    route, = ip(f'-{addr.version}', 'route', 'get', str(addr), 'oif', name)
    if route.get('dev') != name or route.get('type', 'unicast') != 'unicast' or not route.get('prefsrc'):
        raise ValueError('server must have a unicast route through the selected uplink')
    if addr.version == 4:
        # Preserve the exact policy and nft receipt of existing IPv4 installations.
        return {}
    return ipv6_path(addr, route['prefsrc'], route.get('gateway', str(addr)))


def ipv6_path(addr, source, neighbor):
    source = ipaddress.IPv6Address(source)
    neighbor = ipaddress.IPv6Address(neighbor)
    if (not routable6(source) or source in (addr, neighbor) or neighbor.scope_id is not None
            or not (neighbor.is_link_local or routable6(neighbor))):
        raise ValueError('invalid IPv6 source or next hop for the selected uplink')
    return {'source': str(source), 'neighbor': str(neighbor)}


def check_endpoint(address, port, protocol, name):
    if not isinstance(address, str) or type(port) is not int:
        raise ValueError('invalid endpoint or port')
    addr = ipaddress.ip_address(address)
    if (addr.is_multicast or addr.is_reserved or addr.is_loopback or addr.is_link_local
            or addr in ipaddress.IPv4Network('0.0.0.0/8') or addr in ipaddress.IPv4Network('172.28.0.0/30')
            or (addr.version == 6 and (not routable6(addr) or port in (546, 547)))
            or not 1 <= port <= 65535 or port in (53, 67, 68, 853, 5353, 5355)
            or protocol not in ('tcp', 'udp')):
        raise ValueError('expected a numeric unicast VPN server and non-DNS transport port')
    if (not isinstance(name, str) or not re.fullmatch('[a-zA-Z][a-zA-Z0-9_.-]{0,14}', name)
            or name in ('lo', 'velum0')):
        raise ValueError('invalid uplink interface name')
    return addr


def valid_index(index):
    return type(index) is int and 1 <= index <= 0x7fffffff


def check_policy(policy, version, *, pending=False):
    # Validate saved values without probing the live path: the uplink or TUN
    # may be gone by the time the administrator needs to remove the guard.
    fields = {'endpoint', 'index', 'interface', 'nonce', 'port', 'protocol', 'tun'}
    if not isinstance(policy, dict) or not fields <= policy.keys():
        raise ValueError('incomplete guard policy')
    addr = check_endpoint(policy['endpoint'], policy['port'], policy['protocol'], policy['interface'])
    if version == 2 and 'profile' in policy:
        if not hex_token(policy['profile'], 64):
            raise ValueError('invalid managed guard profile')
        fields.add('profile')
    if version == 2 and addr.version == 6:
        fields.update(('source', 'neighbor'))
        source, neighbor = policy.get('source'), policy.get('neighbor')
        if (not isinstance(source, str) or not isinstance(neighbor, str)
                or ipv6_path(addr, source, neighbor) != {'source': source, 'neighbor': neighbor}):
            raise ValueError('invalid saved IPv6 path')
    if (set(policy) != fields or str(addr) != policy['endpoint'] or (version == 1 and addr.version != 4)
            or not valid_index(policy['index']) or not hex_token(policy['nonce'], 32)):
        raise ValueError('invalid guard policy')
    tun = policy['tun']
    if tun is None:
        return
    if (not isinstance(tun, dict) or set(tun) - {'group'} != {'index', 'session'}
            or not valid_index(tun['index']) or tun['index'] == policy['index']
            or not hex_token(tun['session'], 32)):
        raise ValueError('invalid guard TUN selection')
    # Interrupted v1 migration can leave the old rule active in a v2 journal.
    if 'group' in tun:
        if version != 2 or type(tun['group']) is not int or not 65536 <= tun['group'] <= 0x7fffffff:
            raise ValueError('invalid guard TUN group')
    elif version == 2 and (pending or addr.version == 6 or 'profile' in policy):
        raise ValueError('legacy TUN cannot be a new selection')


def endpoint(args):
    name = args.interface
    addr = check_endpoint(args.endpoint, args.port, args.protocol, name)
    link, = ip('-d', 'link', 'show', 'dev', name)
    if (link['ifname'] != name or 'UP' not in link['flags'] or 'LOWER_UP' not in link['flags']
            or link['link_type'] != 'ether' or link.get('linkinfo', {}).get('info_kind') not in (None, 'veth')):
        raise RuntimeError('expected active Ethernet or Wi-Fi uplink')
    return {'interface': name, 'index': link['ifindex'], 'endpoint': str(addr), 'protocol': args.protocol,
            'port': args.port, 'tun': None, **uplink_path(addr, name)}


def uplink_present(policy, present):
    name = policy['interface']
    if present.get(policy['index']) != name:
        return False
    if ':' not in policy['endpoint']:
        return True
    try:
        path = uplink_path(ipaddress.IPv6Address(policy['endpoint']), name)
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError):
        # Never strand the owner if the route vanishes. Keep recovery and
        # revocation possible, but refuse to authorize a new tunnel.
        return False
    return path['source'] == policy['source'] and path['neighbor'] == policy['neighbor']


def hold_idle_tun(held):
    """Keep velumd from acquiring the exclusive F2 lease during guard changes."""
    try:
        private_dir(TUN_ROOT)
        folder = TUN_ROOT / ('net-' + namespace())
        private_dir(folder)
        lease = held.enter_context(open_private(folder / 'lock', 0))
    except FileNotFoundError:
        # A guard can be installed before the first connection. Do not
        # create daemon state. Check again once the pending journal is
        # durable, when new TUN preparations must reject it.
        pass
    else:
        try:
            fcntl.flock(lease, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError('disconnect velum0 before changing the network lock (TUN lease in use)') from None
    if any(name == 'velum0' for _, name in socket.if_nameindex()):
        raise RuntimeError('disconnect velum0 before changing the network lock')
    # A renamed device can outlive the daemon lease. Revoking the TUN
    # rule removes its index from the guard journal, but not its DNS routes.
    for link in ip('-d', 'link', 'show', 'type', 'tun'):
        if re.fullmatch('velum:[a-f0-9]{32}', link.get('ifalias', '')):
            raise RuntimeError('disconnect the renamed Velum TUN before changing the network lock')


def velum_tun():
    # Match the nonpersistent FD-backed TUN against velumd's private F2 lease.
    base = TUN_ROOT
    private_dir(base)
    folder = base / ('net-' + namespace())
    private_dir(folder)
    state = json.loads(private_bytes(folder / 'journal.json', 1024 * 1024), object_pairs_hook=unique_fields)
    with open_private(folder / 'lock', 0) as lease:
        try:
            fcntl.flock(lease, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            pass
        else:
            raise RuntimeError('no active Velum TUN lease')
    links = ip('-N', '-d', 'link', 'show')
    link, = [item for item in links if item['ifname'] == 'velum0']
    info = link.get('linkinfo', {})
    data = info.get('info_data', {})
    group = state['Mark']
    # velumd installs resolver rules before creating the link. At that
    # point Attempt can equal len(Objects) even though no TUN route exists.
    objects = state['Objects']
    if (not isinstance(objects, list) or not 1 <= len(objects) <= 2048
            or not all(isinstance(obj, dict) and obj.get('Kind') in ('rule', 'route') for obj in objects)
            or not any(obj['Kind'] == 'route' for obj in objects)):
        raise RuntimeError('expected a Velum TUN route plan')
    # tunPlanHash uses compact Go JSON for Kind and base64 Wire.
    plan = json.dumps(objects, separators=(',', ':')).encode()
    if (type(state['Version']) is not int or state['Version'] != 1
            or state['Boot'] != boot() or state['Namespace'] != namespace()
            or not re.fullmatch('[a-f0-9]{32}', state['Session'])
            or type(state['Attempt']) is not int or state['Attempt'] != len(objects)
            or state['Hash'] != hashlib.sha256(plan).hexdigest()
            or link.get('ifalias') != 'velum:' + state['Session'] or 'UP' not in link['flags']
            or info.get('info_kind') != 'tun' or data.get('type') != 'tun' or data.get('persist') is not False):
        raise RuntimeError('expected active velum0 with matching Velum session')
    if (type(group) is not int or not 65536 <= group <= 0x7fffffff
            or [item for item in links if str(item['group']) == str(group)] != [link]):
        raise RuntimeError('expected a unique device group assigned by a guard-aware Velum daemon')
    return {'index': link['ifindex'], 'session': state['Session'], 'group': group}


def meta(key, value):
    return {'match': {'left': {'meta': {'key': key}}, 'op': '==', 'right': value}}


def payload(protocol, field, value):
    return {'match': {'left': {'payload': {'protocol': protocol, 'field': field}}, 'op': '==', 'right': value}}


def rules(policy):
    if policy is None:
        return []
    shared = {'family': 'inet', 'table': TABLE}

    def allow(*matches):
        return {'rule': dict(shared, chain='output', expr=[*matches, {'accept': None}])}

    uplink = [meta('oifname', policy['interface']), meta('oif', policy['index'])]
    ipv6 = ':' in policy['endpoint']
    source = [payload('ip6', 'saddr', policy['source'])] if ipv6 else []
    objects = [
        {'table': {'family': 'inet', 'name': TABLE, 'comment': 'velum-' + digest(policy)}},
        {'chain': dict(shared, name='output', type='filter', hook='output', prio=10, policy='drop')},
        allow(meta('oifname', 'lo'), payload('ip', 'daddr', {'prefix': {'addr': '127.0.0.0', 'len': 8}})),
        allow(meta('oifname', 'lo'), payload('ip6', 'daddr', '::1')),
        allow(*uplink, meta('skuid', 0), *source, payload('ip6' if ipv6 else 'ip', 'daddr', policy['endpoint']),
              payload(policy['protocol'], 'dport', policy['port'])),
    ]
    if ipv6:
        # The kernel must be able to resolve, probe and answer just this
        # neighbor, including after an idle period or an empty cache. A
        # solicited-node multicast address alone has only 24 identifying bits.
        neighbor = policy['neighbor']
        multicast = ipaddress.IPv6Address('ff02::1:ff00:0') + (int(ipaddress.IPv6Address(neighbor)) & 0xffffff)
        for kind, destination, target in ((135, str(multicast), neighbor), (135, neighbor, neighbor),
                                           (136, neighbor, policy['source'])):
            objects.append(allow(*uplink, payload('ip6', 'daddr', destination), payload('ip6', 'nexthdr', 58),
                                 payload('ip6', 'hoplimit', 255), payload('icmpv6', 'type', kind),
                                 payload('icmpv6', 'code', 0), payload('icmpv6', 'taddr', target)))
    tun = policy['tun']
    if tun is not None:
        selectors = [meta('oifname', 'velum0'), meta('oif', tun['index']), meta('oifkind', 'tun')]
        # Older tables are matched only for status, recovery and removal.
        if 'group' in tun:
            selectors.append(meta('oifgroup', tun['group']))
        objects.append(allow(*selectors))
    return objects


def nft(lock, *args, commands=None):
    batch = None if commands is None else json.dumps({'nftables': commands})
    # Keep the namespace lock through a pending commit even if this process dies.
    result = subprocess.run(['nft', '-jan', *args], input=batch, text=True, capture_output=True,
                            pass_fds=(lock,), env=ENV, check=False, timeout=5)
    if result.returncode:
        raise RuntimeError('nft command failed: ' + result.stderr.strip()[:400])
    if commands is not None:
        return []
    entries = json.loads(result.stdout, object_pairs_hook=unique_fields)['nftables']
    if not entries or 'metainfo' not in entries[0]:
        raise RuntimeError('incomplete nft listing')
    return entries[1:]


def snapshot(lock):
    tables = nft(lock, 'list', 'tables', 'inet')
    if not any(item['table']['name'] == TABLE for item in tables):
        return []
    objects = nft(lock, 'list', 'table', 'inet', TABLE)
    if not objects or objects[0]['table']['name'] != TABLE:
        raise RuntimeError('unconfirmed table identity')
    return normalize_ifindices(objects)


def normalize_ifindices(objects):
    for obj in objects:
        # nft prints an oif name while the interface exists and an index after
        # deletion. Keep a separate oifname selector to constrain both.
        for expr in obj.get('rule', {}).get('expr', []):
            match = expr.get('match', {})
            if match.get('left') == {'meta': {'key': 'oif'}}:
                raw = match['right']
                if isinstance(raw, str):
                    match['right'] = int(raw) if raw.isdecimal() else socket.if_nametoindex(raw)
            elif match.get('left') == {'meta': {'key': 'oifgroup'}}:
                raw = str(match['right'])
                if re.fullmatch('(?:[0-9]+|0x[0-9a-fA-F]+)', raw):
                    match['right'] = int(raw, 16 if raw.startswith('0x') else 10)
    return objects


def matches(objects, policy):
    if policy is None:
        return not objects
    normalized = []
    for obj in objects:
        if len(obj) != 1:
            return False
        key, value = next(iter(obj.items()))
        if type(value.get('handle')) is not int or value['handle'] <= 0:
            return False
        normalized.append({key: {k: v for k, v in value.items() if k != 'handle'}})
    # Python equality conflates integer selectors with booleans and floats.
    return journal_bytes(normalized) == journal_bytes(rules(policy))


def verified(objects, active):
    if active is None:
        return not objects
    return digest(objects) == active['receipt'] and matches(objects, active['policy'])


def generation(journal):
    # Only use a checked or freshly committed v2 journal. The checksum
    # covers the complete policy, random nonce, receipt, boot and namespace.
    return json.loads(journal)['checksum']


def report(policy, journal):
    if policy is None:
        require_journal(journal)
        return {'state': 'disabled'}
    present = dict(socket.if_nameindex())
    tun = policy['tun']
    legacy = tun is not None and 'group' not in tun
    selected = tun is not None and not legacy and present.get(tun['index']) == 'velum0'
    if selected:
        link, = ip('-N', 'link', 'show', 'dev', 'velum0')
        selected = str(link['group']) == str(tun['group'])
        if selected and velum_tun() != tun:
            raise RuntimeError('TUN identity no longer matches the recorded session, use revoke-tun')
    available = uplink_present(policy, present)
    require_journal(journal)
    result = {'state': 'locked', 'interface': policy['interface'], 'endpoint': policy['endpoint'],
              'protocol': policy['protocol'], 'port': policy['port'], 'uplinkPresent': available,
              'tunPresent': selected, 'legacyTunRule': legacy}
    # A plan has no journal and cannot authorize a future unlock.
    if 'profile' in policy and journal is not None:
        result.update(managed=True, generation=generation(journal))
    return result


def resolved(*args):
    # This operation is optional. Do not make unlock depend on D-Bus or DNS.
    try:
        return subprocess.run(['/usr/bin/resolvectl', '--no-pager', '--no-ask-password', *args],
                              check=True, text=True, timeout=3, capture_output=True,
                              env=dict(ENV, SYSTEMD_COLORS='0')).stdout.rstrip('\n')
    except (subprocess.SubprocessError, OSError, UnicodeError):
        raise RuntimeError('cannot confirm systemd-resolved settings, keep the guard and disconnect') from None


def link_values(field, index, name):
    # No global settings. A new resolvectl output format must fail closed.
    line = resolved(field, str(index))
    prefix = f'Link {index} ({name}):'
    if not line.startswith(prefix) or len(line.splitlines()) != 1:
        raise RuntimeError('unexpected resolver link or output format')
    return line[len(prefix):].split()


def route_domain(args, lock, active, original):
    """Tie one explicit uplink route-only suffix to this locked TUN session."""
    if not args.confirm_vpn_dns or not active or not active['policy']['tun']:
        raise RuntimeError('confirm forwarding to VPN DNS and select a guarded TUN first')
    domain = args.domain
    labels = domain.split('.')
    if (len(domain) > 253 or len(labels) < 2 or labels[-1].isdigit()
            or labels[-1] in ('localhost', 'local', 'arpa', 'onion')
            or not all(re.fullmatch('[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', field) for field in labels)):
        raise ValueError('use one lowercase ASCII DNS suffix without a leading tilde or wildcard')
    policy = active['policy']
    tun = policy['tun']
    suffix = '~' + domain

    def checked_status():
        status = report(policy, original)
        if not (status['tunPresent'] and status['uplinkPresent'] and verified(snapshot(lock), active)):
            raise RuntimeError('guard, selected TUN or uplink changed, refusing DNS operation')
        require_journal(original)
        return status

    def installed():
        uplink = link_values('domain', policy['index'], policy['interface'])
        if suffix not in uplink:
            raise RuntimeError('missing route-only domain on the selected uplink')
        # resolved prefers longer matches, including ordinary search domains.
        # A peer for ~corp.example cannot cover ~internal.corp.example.
        if any(item.removeprefix('~').rstrip('.').lower().endswith('.' + domain) for item in uplink):
            raise RuntimeError('more specific domain on the selected uplink, refusing partial DNS coverage')
        index = tun['index']
        servers = link_values('dns', index, 'velum0')
        if (servers not in (['172.28.0.2'], ['172.28.0.2', 'fdfe:7665:6c75::2'])
                or link_values('default-route', index, 'velum0') != ['yes']):
            raise RuntimeError('expected the Velum TUN DNS configuration')
        return tun_domain_installed()

    def tun_domain_installed():
        domains = sorted(link_values('domain', tun['index'], 'velum0'))
        if domains not in (['~.'], ['~.', suffix]):
            raise RuntimeError('TUN routing domains changed, refusing replacement')
        return suffix in domains

    checked_status()
    if not installed():
        checked_status()
        # The guard recheck can take seconds. Re-read the list we would
        # replace and confirm the same session still owns this index.
        # These checks cannot be atomic with the D-Bus write. Never revert
        # on an ambiguous response: settings expire with the TUN.
        if not tun_domain_installed():
            if velum_tun() != tun:
                raise RuntimeError('TUN identity changed during DNS preparation')
            resolved('domain', str(tun['index']), '~.', suffix)
    if not installed():
        raise RuntimeError('DNS route not confirmed, keep the guard and disconnect')
    return dict(checked_status(), domainPresent=True)


def reconcile(objects, active, target, pending):
    # No nft mutation during recovery. Each target has a new random nonce,
    # committed in the private journal before its marker can appear in nft.
    if matches(objects, target):
        committed = None if target is None else {'policy': target, 'receipt': digest(objects)}
    elif verified(objects, active):
        committed = active
    else:
        raise RuntimeError('table differs from both journal states, refusing recovery')
    written = write_journal(committed, expected=pending)
    return report(committed and committed['policy'], written)


def transaction(objects, target):
    if target and target['tun'] is not None and 'group' not in target['tun']:
        raise RuntimeError('refusing to install a legacy TUN rule')
    commands = []
    if objects:
        commands.append({'delete': {'table': {'family': 'inet', 'handle': objects[0]['table']['handle']}}})
    for item in rules(target):
        commands.append({'create' if 'table' in item else 'add': item})
    return commands


def manage(args, lock):
    with ExitStack() as held:
        return manage_locked(args, lock, held)


def manage_locked(args, lock, held):
    state, original = read_journal()
    active = state['active']
    objects = snapshot(lock)
    if 'pending' in state:
        if args.operation != 'recover':
            raise RuntimeError('unfinished transaction, run recover before proceeding')
        return reconcile(objects, active, state['pending'], original)
    if not verified(objects, active):
        raise RuntimeError('missing or altered table or ownership journal, refusing operation')
    current = active and active['policy']
    if args.operation == 'bind-managed':
        if (not current or 'profile' not in current or current['profile'] != args.profile
                or active['receipt'] != args.receipt):
            raise RuntimeError('managed guard profile or receipt mismatch')
    if current and 'profile' in current and args.operation in ('allow-tun', 'set-endpoint'):
        raise RuntimeError('managed guard requires the approved profile and automatic TUN selection')
    if args.operation == 'disable':
        delegated = 'PKEXEC_UID' in os.environ
        expected = getattr(args, 'generation', None)
        if delegated and current and 'profile' not in current:
            raise RuntimeError('use the administrator CLI for a manual guard')
        # Authorization may have taken minutes. Compare under the exclusive
        # namespace lock, even if another user has already removed the guard.
        if (delegated or expected is not None) and (
                not current or 'profile' not in current or generation(original) != expected):
            raise RuntimeError('guard generation changed, refresh status before unlocking')
    if args.operation == 'route-domain':
        if state.get('version') != 2:
            raise RuntimeError('a verified version 2 guard is required')
        return route_domain(args, lock, active, original)
    if args.operation in ('status', 'recover'):
        result = report(current, original)
        if current and state['version'] == 1:
            result['upgradeRequired'] = True
        return result
    if args.operation in ('plan', 'enable', 'set-endpoint'):
        if (args.operation == 'set-endpoint') != bool(active):
            raise RuntimeError('enable requires an empty slot and set-endpoint requires an active guard')
        if any(name == 'velum0' for _, name in socket.if_nameindex()):
            raise RuntimeError('disconnect the current tunnel before changing the endpoint')
        if args.operation != 'plan':
            hold_idle_tun(held)
        target = endpoint(args)
        if args.operation != 'set-endpoint' and getattr(args, 'profile', None) is not None:
            target['profile'] = args.profile
        if current and (current['interface'], current['index']) != (target['interface'], target['index']):
            raise RuntimeError('uplink identity changed')
    elif args.operation in ('allow-tun', 'bind-managed'):
        if not current:
            raise RuntimeError('enable the guard first')
        if state['version'] != 2 or current['tun'] and 'group' not in current['tun']:
            raise RuntimeError('legacy guard, run revoke-tun before connecting')
        if not report(current, original)['uplinkPresent']:
            raise RuntimeError('uplink identity changed')
        if current['tun'] and current['tun']['index'] in dict(socket.if_nameindex()):
            raise RuntimeError('previous TUN index is still present, run revoke-tun first')
        target = dict(current, tun=velum_tun())
        if current['tun'] and current['tun']['group'] == target['tun']['group']:
            raise RuntimeError('previous TUN group reused, refusing selection')
    elif args.operation == 'revoke-tun':
        if not current or (state['version'] == 2 and current['tun'] is None):
            return report(current, original)
        target = dict(current, tun=None)
    else:
        if args.operation != 'disable':
            raise ValueError('unknown operation')
        if not current:
            return report(None, original)
        # Never turn a tied resolver route into an unguarded parallel query.
        # revoke-tun does not remove per-link DNS, so also check the device
        # when the policy no longer selects it.
        hold_idle_tun(held)
        target = None
    if target:
        target['nonce'] = secrets.token_hex(16)
        check_policy(target, 2, pending=True)
    commands = transaction(objects, target)
    nft(lock, '-c', '-f', '-', commands=commands)
    if args.operation == 'plan':
        return dict(report(target, original), state='preview')
    pending = write_journal(active, expected=original, pending=target)
    try:
        # A dry run and durable journal write can both be slow. The table
        # handle alone cannot detect an extra chain added in that interval.
        # nft does not lock out another privileged writer after this read.
        if target and target['tun'] and velum_tun() != target['tun']:
            raise RuntimeError('TUN changed during preparation')
        if target and args.operation != 'revoke-tun' and not uplink_present(target, dict(socket.if_nameindex())):
            raise RuntimeError('uplink changed during preparation')
        if args.operation in ('enable', 'set-endpoint', 'disable'):
            hold_idle_tun(held)
        # Recheck ownership after the potentially slow ip link scan.
        if journal_bytes(snapshot(lock)) != journal_bytes(objects):
            raise RuntimeError('table changed during preparation, refusing operation')
        require_journal(pending)
        # One atomic batch. Deletion is by the verified table handle only.
        nft(lock, '-f', '-', commands=commands)
        actual = snapshot(lock)
        if not matches(actual, target):
            raise RuntimeError('kernel result differs from the requested policy')
        result = reconcile(actual, active, target, pending)
        if args.operation == 'bind-managed' and not (result['tunPresent'] and result['uplinkPresent']):
            raise RuntimeError('managed TUN or uplink disappeared after commit')
        return result
    except JournalChanged:
        raise
    except Exception as error:
        raise RuntimeError(f'unconfirmed change, run recover: {error}') from error


def inherited_lock(fd):
    # ExtraFiles shares the daemon's open file description. Never reopen
    # the namespace or explicitly unlock it: velumd retains its reference.
    if not os.path.samestat(os.fstat(fd), os.stat('/proc/self/ns/net')):
        raise RuntimeError('invalid inherited network namespace')
    lines = Path(f'/proc/self/fdinfo/{fd}').read_text().splitlines()
    locks = [line.split() for line in lines if line.startswith('lock:')]
    if (len(locks) != 1 or len(locks[0]) != 9 or locks[0][2:4] != ['FLOCK', 'ADVISORY']
            or locks[0][4] not in ('READ', 'WRITE') or locks[0][5] != str(os.getppid())):
        raise RuntimeError('missing inherited daemon lock')
    if locks[0][4] == 'READ':
        # Conversion can drop the shared lock. Re-read all guard state
        # under LOCK_EX and compare the prior receipt before any change.
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    sub = parser.add_subparsers(dest='operation', required=True)
    for name in ('plan', 'enable', 'set-endpoint', 'allow-tun', 'revoke-tun', 'status', 'recover', 'disable',
                 'route-domain', 'bind-managed'):
        command = sub.add_parser(name, allow_abbrev=False)
        if name in ('plan', 'enable', 'set-endpoint'):
            command.add_argument('--interface', required=True)
            command.add_argument('--endpoint', required=True)
            command.add_argument('--protocol', choices=('tcp', 'udp'), required=True)
            command.add_argument('--port', type=int, required=True)
        if name in ('enable', 'plan', 'bind-managed'):
            command.add_argument('--profile', required=name == 'bind-managed', help='SHA-256 of the approved profile')
        if name == 'bind-managed':
            command.add_argument('--receipt', required=True)
        if name == 'disable':
            command.add_argument('--confirm-unlock', action='store_true')
            command.add_argument('--generation', help='current managed journal checksum')
        if name == 'enable':
            command.add_argument('--confirm-network-lock', action='store_true', required=True,
                                 help='block all other host IP output, including remote administration')
        if name == 'route-domain':
            command.add_argument('--domain', required=True, help='one existing uplink route-only domain')
            command.add_argument('--confirm-vpn-dns', action='store_true', required=True,
                                 help='send queries for this zone to VPN DNS while the network is locked')
    args = parser.parse_args()
    for key in ('profile', 'receipt', 'generation'):
        value = getattr(args, key, None)
        if value is not None and not hex_token(value, 64):
            parser.error(f'invalid {key} digest')
    if 'PKEXEC_UID' in os.environ:
        flags = [value for value in sys.argv[2:] if value.startswith('--')]
        if (Path(__file__) != INSTALLED or sys.argv[0] != str(INSTALLED)
                or len(set(flags)) != len(flags) or any('=' in flag for flag in flags)
                or args.operation not in ('status', 'recover', 'disable', 'enable')
                or (args.operation == 'enable' and not args.profile)
                or (args.operation == 'disable' and (not args.confirm_unlock or not args.generation))):
            parser.error('expected an explicit installed guard action')
    if args.operation in ('enable', 'set-endpoint', 'route-domain') and any(
            os.environ.get(name) for name in ('SSH_CLIENT', 'SSH_CONNECTION', 'SSH_TTY')):
        parser.error('network lock requires a local console')
    return args


def main():
    args = parse_args()
    os.umask(0o077)
    if args.operation == 'bind-managed':
        inherited_lock(3)
        preflight(binding=True)
        result = manage(args, 3)
    else:
        with open('/proc/self/ns/net', 'rb', buffering=0) as namespace_fd:
            fcntl.flock(namespace_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            # Installation and removal serialize on this same lock.
            preflight(binding=False)
            result = manage(args, namespace_fd.fileno())
    print(json.dumps(result, sort_keys=True))


if __name__ == '__main__':
    try:
        main()
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError, KeyError, TypeError, IndexError,
            AttributeError) as error:
        sys.exit(f'guard: {error}')
