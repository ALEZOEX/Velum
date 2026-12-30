"""Split DNS on an actual resolved stub. Only for the offline, disposable guest."""
import contextlib
import errno
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import pwd
import re
import runpy
import secrets
import socket
import struct
import subprocess
import sys
from types import SimpleNamespace

ROOT = Path('/mnt/velum-f2')
RECEIPTS = Path('/run/velum-dns-receipts')
GLOBAL = '198.18.0.2'
SPLIT = 'fd00:18::2'
WG = '127.0.0.1'
CORP = 'corp.velum.example.org'
TUN_DNS = ['172.28.0.2', 'fdfe:7665:6c75::2']
CLOCK = 'systemd-timesyncd.service'
PORT_BASE = 30100
UDP_PROBE = b'velum-dns-probe'
PROBES = tuple((host, proto, port) for host in (GLOBAL, SPLIT)
               for proto in ('udp', 'tcp') for port in (53, 853))
ANSWERS = {
    '198.18.0.3': {1: '192.0.2.55', 28: '2001:db8::55'},
    '198.19.0.3': {1: '192.0.2.66', 28: '2001:db8::66'},
    '198.19.0.2': {1: '192.0.2.44', 28: '2001:db8::44'},
    GLOBAL: {1: '192.0.2.11', 28: '2001:db8::11'},
    SPLIT: {1: '192.0.2.22', 28: '2001:db8::22'},
    WG: {1: '192.0.2.33', 28: '2001:db8::33'},
}


def question(nonce, split, kind):
    domain = b'\x04corp' if split else b''
    return b'\x20' + nonce + domain + b'\x05velum\x07example\x03org\0' + struct.pack('!HH', kind, 1)


def record(receipt):
    with RECEIPTS.open('a') as output:
        output.write(receipt + '\n')


def fingerprint(name):
    return hashlib.sha256(name.lower()).hexdigest()[:16]


def trace_query(packet, host):
    # Attribute background lookups without logging arbitrary names or data.
    labels = []
    offset = 12
    while offset < len(packet):
        size = packet[offset]
        offset += 1
        if not size:
            break
        if size > 63 or offset + size >= len(packet):
            return
        labels.append(packet[offset:offset + size].lower())
        offset += size
    if offset + 4 > len(packet):
        return
    name = b'.'.join(labels)
    if name in (b'', b'_dns.resolver.arpa', b'velum-f2-disposable'):
        scope = name.decode() or '.'
    elif re.fullmatch(rb'[0-3]\.debian\.pool\.ntp\.org', name):
        scope = name.decode()
    elif re.fullmatch(rb'[a-f0-9]{32}\.(corp\.)?velum\.example\.org', name):
        scope = 'split' if len(labels) == 5 else 'default'
    else:
        scope = 'other-' + fingerprint(name)
    print('DNS peer', host, scope, 'type', int.from_bytes(packet[offset:offset + 2], 'big'),
          'id', packet[:2].hex(), 'additional', int.from_bytes(packet[10:12], 'big'), flush=True)


def dns_reply(packet, host, save=record):
    # Accept a single, fresh lab question, even with an EDNS additional
    # section. Do not copy optional data, unrelated names or credentials.
    if save is record:
        trace_query(packet, host)
    nonce = packet[13:45].lower()
    if (host not in ANSWERS or len(packet) < 45 or packet[2] & 0xf8
            or packet[4:10] != b'\0\1' + bytes(4) or not re.fullmatch(b'[0-9a-f]{32}', nonce)):
        return None
    for split in (False, True):
        for kind, address in ANSWERS[host].items():
            query = question(nonce, split, kind)
            original = packet[12:12 + len(query)]
            if original.lower() == query:
                # resolved learns an upstream's EDNS support from its first
                # answer. Return a fresh empty OPT record for EDNS(0) so
                # the resolver can finish without a downgraded retry.
                extra = packet[12 + len(query):]
                if packet[10:12] == b'\0\1':
                    if (len(extra) < 11 or extra[:3] != b'\0\0\x29' or extra[6] != 0
                            or len(extra) != 11 + int.from_bytes(extra[9:11], 'big')):
                        return None
                    opt = b'\0\0\x29\x04\xd0' + bytes(6)
                elif packet[10:12] == bytes(2) and not extra:
                    opt = b''
                else:
                    return None
                data = ipaddress.ip_address(address).packed
                save(host + ' ' + query.hex())
                return (packet[:2] + b'\x81\x80\0\1\0\1\0\0' + packet[10:12] + original
                        + b'\xc0\x0c' + original[-4:] + struct.pack('!IH', 0, len(data)) + data + opt)


def parse_response(request, packet):
    # Expect exactly one IN A or AAAA for our question (or a real SERVFAIL).
    txid, flags, questions, answers, _, _ = struct.unpack_from('!6H', packet)
    assert txid == int.from_bytes(request[:2], 'big') and flags & 0xfa00 == 0x8000
    assert questions == 1 and packet[12:len(request)] == request[12:]
    if flags & 15 == 2 and answers == 0:
        return None
    assert flags & 15 == 0 and answers == 1
    rr = packet[len(request):]
    owner = b'\xc0\x0c' if rr.startswith(b'\xc0\x0c') else request[12:-4]
    assert rr.startswith(owner + request[-4:])
    length = struct.unpack_from('!H', rr, len(owner) + 8)[0]
    data = rr[len(owner) + 10:len(owner) + 10 + length]
    assert len(data) == length
    return str(ipaddress.ip_address(data))


def configure(vm, link):
    deb = ROOT / 'resolved-debs/systemd-resolved.deb'
    version = vm.run('dpkg-deb', '-f', deb, 'Version')
    for package in ('systemd', 'libsystemd-shared'):
        assert vm.run('dpkg-query', '-W', '-f=${Version}', package) == version
    vm.run('dpkg-deb', '-x', deb, '/')
    vm.run('systemd-sysusers', 'systemd-resolve.conf')
    dropin = Path('/run/systemd/resolved.conf.d/99-velum-lab.conf')
    dropin.parent.mkdir(parents=True, exist_ok=True)
    global_dns = GLOBAL if link else ''
    dropin.write_text(f'[Resolve]\nDNS={global_dns}\nFallbackDNS=\nLLMNR=no\nMulticastDNS=no\n'
                      'DNSSEC=no\nDNSOverTLS=no\nCache=no\nDNSStubListener=yes\n')
    vm.run('systemctl', 'daemon-reload')
    vm.run('systemctl', 'reload', 'dbus.service')
    vm.run('systemctl', 'restart', 'systemd-resolved.service')
    if link is None:
        return  # NetworkManager supplies all physical DNS settings.
    vm.run('resolvectl', 'dns', link, SPLIT)
    vm.run('resolvectl', 'domain', link, '~' + CORP)
    vm.run('resolvectl', 'default-route', link, 'no')


def link_values(vm, command, device):
    line = vm.run('resolvectl', command, device)
    name, sep, value = line.partition(':')
    assert sep and name == f'Link {socket.if_nametoindex(device)} ({device})', line
    return value.split()


def check_links(vm, link, tun, *, split=False, server=SPLIT, domain='~' + CORP):
    assert vm.run('systemctl', 'is-active', 'systemd-resolved.service') == 'active'
    assert link_values(vm, 'dns', link) == [server]
    assert link_values(vm, 'domain', link) == [domain]
    assert link_values(vm, 'default-route', link) == ['no']
    check_tun(vm, tun, split=split)


def check_tun(vm, tun, *, split=False):
    if tun:
        assert link_values(vm, 'dns', 'velum0') == TUN_DNS
        domains = ['~.', '~' + CORP] if split else ['~.']
        assert sorted(link_values(vm, 'domain', 'velum0')) == domains
        assert link_values(vm, 'default-route', 'velum0') == ['yes']
    else:
        assert not vm.TUN.exists()
        for command in ('dns', 'domain', 'default-route'):
            status = vm.run('resolvectl', command)
            assert all(value not in status for value in ('velum0', *TUN_DNS)), status


def monitors(vm, link):
    # Guard runs at priority 10. Separate a blocked physical attempt from
    # any successful egress and count both IP families, UDP and TCP.
    vm.run('nft', 'add', 'table', 'inet', 'dns_probe')
    resolver = str(pwd.getpwnam('systemd-resolve').pw_uid)
    both = ['meta', 'l4proto', '{ tcp, udp }', 'th']
    chains = [('attempt', link, -10, both), ('wire', link, 50, both), ('tunnel', 'velum0', 50, both),
              ('wire_resolved', link, 50, ['meta', 'skuid', resolver, *both]),
              ('wire_tcp', link, 50, ['tcp']), ('stub', 'lo', 50, both),
              ('stub_root', 'lo', 50, ['meta', 'skuid', '0', *both])]
    user = vm.run('systemctl', 'show', '-p', 'User', '--value', CLOCK, check=False)
    if user:
        uid = str(pwd.getpwnam(user).pw_uid)
        chains.append(('stub_time', 'lo', 50, ['meta', 'skuid', uid, *both]))
    if vm.run('systemctl', 'is-active', CLOCK, check=False) == 'active':
        for field in ('FallbackNTPServers', 'SystemNTPServers', 'ServerName'):
            servers = vm.run('timedatectl', 'show-timesync', '-p', field, '--value', check=False)
            print('DNS timesync', field, [fingerprint(s.encode()) for s in servers.split()], flush=True)
    for chain, interface, priority, match in chains:
        vm.run('nft', 'add', 'chain', 'inet', 'dns_probe', chain,
               f'{{ type filter hook output priority {priority}; }}')
        vm.run('nft', 'add', 'rule', 'inet', 'dns_probe', chain, 'oifname', interface,
               *match, 'dport', '{ 53, 853 }', 'counter')


def counts(vm, *prefix):
    table = json.loads(vm.run(*prefix, 'nft', '-j', 'list', 'table', 'inet', 'dns_probe'))
    result = {}
    for entry in table['nftables']:
        if 'rule' in entry:
            chain = entry['rule']['chain']
            assert chain not in result
            result[chain], = [expr['counter']['packets'] for expr in entry['rule']['expr'] if 'counter' in expr]
    return result


def resolver_route(host, uid, protocol, port, link=None):
    # RTM_GETROUTE uses the resolver's UID, independent of the test process
    # running as root. No packet is sent and the nft output hook is not run.
    args = ['ip', '-j', '-6' if ':' in host else '-4', 'route', 'get', host,
            'uid', str(uid), 'ipproto', protocol, 'dport', str(port)]
    if link:
        args += ['oif', link]
    reply = subprocess.run(args, text=True, capture_output=True, timeout=3)
    if (reply.returncode == 2 and reply.stderr.strip() == 'RTNETLINK answers: Network is unreachable'
            and reply.stdout.strip() in ('', '[]')):
        return None
    if reply.returncode or reply.stderr.strip():
        raise RuntimeError(f'{args} failed: {reply.returncode} {reply.stderr.strip()}')
    route, = json.loads(reply.stdout)
    assert route['dst'] == host and route.get('uid', uid) == uid and not route.get('error'), route
    return route['dev']


def resolver_routes(link, uid, *, connected):
    # A missing interface or a broken family cannot count as a DNS denial.
    # Check the same physical path on another port, and require a working
    # unbound TUN lookup for every denied combination.
    denied = []
    for host in (GLOBAL, SPLIT):
        for protocol in ('udp', 'tcp'):
            assert resolver_route(host, uid, protocol, 8081, link) == link
            for port in (53, 853):
                bound = resolver_route(host, uid, protocol, port, link)
                if connected:
                    assert resolver_route(host, uid, protocol, port) == 'velum0'
                    if bound is None:
                        denied.append((host, protocol, port))
                        continue
                assert bound == link, (host, protocol, port, bound)
    if connected:
        # A forced IPv4 oif can select the physical device even after an
        # unreachable policy rule. Keep the route-only verdict independent
        # of actual socket delivery with the firewall enabled.
        verdict = 'PASS' if set(denied) == set(PROBES) else 'FAIL'
        print(f'DNS bound route ENETUNREACH {verdict} {len(denied)}/8', link, uid, denied, flush=True)
    return set(denied)


def bound_socket(link, index):
    # This function is called only by the unprivileged guest subprocess.
    host, proto, port = PROBES[index]
    family = socket.AF_INET6 if ':' in host else socket.AF_INET
    kind = socket.SOCK_DGRAM if proto == 'udp' else socket.SOCK_STREAM
    with socket.socket(family, kind) as sock:
        # Setup errors (including an EPERM setting SO_BINDTODEVICE) cannot
        # serve as proof of a blocked connect or send.
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, link.encode() + b'\0')
        assert sock.getsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, 16).rstrip(b'\0') == link.encode()
        sock.bind(('::' if family == socket.AF_INET6 else '0.0.0.0', PORT_BASE + index))
        sock.settimeout(2)
        try:
            if proto == 'udp':
                sock.sendto(UDP_PROBE, (host, port))
            else:
                sock.connect((host, port))
        except TimeoutError:
            return errno.ETIMEDOUT
        except OSError as error:
            return error.errno
        return 0


def probe_child(link, index):
    if (not __debug__ or Path(__file__).resolve().parent != ROOT
            or os.environ.get('VELUM_DISPOSABLE_VM') != '1' or not ROOT.is_mount()
            or not os.statvfs(ROOT).f_flag & os.ST_RDONLY
            or Path('/run/velum-f2-disposable').read_text().strip() != 'no-host-network'
            or {n for _, n in socket.if_nameindex()} != {'lo', 'velum0', link}
            or link != 'f2uplink' or not 0 <= index < len(PROBES)):
        raise SystemExit('Expected the disposable DNS guest')
    user = pwd.getpwnam('systemd-resolve')
    assert 0 < user.pw_uid == os.getuid() == os.geteuid() == Path('/run/systemd/resolve').stat().st_uid
    assert os.getgid() == user.pw_gid and not os.getgroups()
    print(bound_socket(link, index))


def probe_result(link, uid, index):
    user = pwd.getpwnam('systemd-resolve')
    assert user.pw_uid == uid and uid > 0
    result = subprocess.run([sys.executable, '-IBS', __file__, '--resolver-probe', link, str(index)],
                            user=uid, group=user.pw_gid, extra_groups=(), cwd='/',
                            env={'VELUM_DISPOSABLE_VM': '1', 'LC_ALL': 'C'}, timeout=5,
                            text=True, capture_output=True)
    if result.returncode or result.stderr.strip():
        raise RuntimeError(f'Resolver probe setup failed for {PROBES[index]}: {result.stderr.strip()}')
    return int(result.stdout.strip())


# Linux UAPI netfilter/{nfnetlink,nf_tables}.h. Listen only in the
# disposable guest, for a single source-port-scoped probe at a time.
NETLINK_NETFILTER, NFNLGRP_NFTRACE = 12, 9
NFT_MSG_TRACE = (10 << 8) | 17
TRACE_TABLE, TRACE_CHAIN, TRACE_TYPE, TRACE_ID = 1, 2, 4, 6
TRACE_IP, TRACE_TRANSPORT, TRACE_OIF, TRACE_POLICY = 8, 9, 12, 16
TRACE_VERDICT, VERDICT_CODE = 5, 1
SESSION_TABLE = r'velum_dns_[0-9a-f]{32}'


def matches_probe_drop(data, ifindex, host, proto, sport, dport, pending, session_table=None):
    # nf_tables emits one nlmsghdr + nfgenmsg + attributes per trace
    # datagram. Reject partial messages, duplicate fields and other tables.
    if len(data) < 20 or struct.unpack_from('=IH', data) != (len(data), NFT_MSG_TRACE):
        return False
    attrs = {}
    offset = 20
    while offset < len(data):
        if offset + 4 > len(data):
            return False
        length, key = struct.unpack_from('=HH', data, offset)
        if length < 4 or offset + length > len(data) or key in attrs:
            return False
        attrs[key] = data[offset + 4:offset + length]
        offset += (length + 3) & ~3
    identity = attrs.get(TRACE_ID, b'')
    if offset != len(data) or len(identity) != 4:
        return False
    if session_table is not None:
        # The session chain has an ACCEPT policy. Require its explicit
        # rule verdict and packet together, never a later policy trace.
        # Linux 6.12 uses nla_nest_start_noflag for NFTA_TRACE_VERDICT.
        if (not re.fullmatch(SESSION_TABLE, session_table)
                or attrs.get(TRACE_TABLE) != session_table.encode() + b'\0'
                or attrs.get(TRACE_CHAIN) != b'out\0' or TRACE_POLICY in attrs
                or attrs.get(TRACE_TYPE) != struct.pack('!I', 3)
                or attrs.get(TRACE_VERDICT) != struct.pack('=HH', 8, VERDICT_CODE) + bytes(4)):
            return False
    elif attrs.get(TRACE_TABLE) != b'velum_guard\0' or attrs.get(TRACE_CHAIN) != b'output\0':
        return False
    # Linux dumps the packet only once per base chain. A prior rule trace
    # can carry the tuple while the subsequent policy has just the trace
    # ID. Consume it once, in order, within this one probe's subscription.
    policy = attrs.get(TRACE_TYPE) == struct.pack('!I', 1)
    if not any(key in attrs for key in (TRACE_IP, TRACE_TRANSPORT, TRACE_OIF)):
        if not policy:
            return False
        matched = identity in pending
        pending.discard(identity)
        return matched and attrs.get(TRACE_POLICY) == bytes(4)
    pending.discard(identity)
    ip, transport = attrs.get(TRACE_IP, b''), attrs.get(TRACE_TRANSPORT, b'')
    if proto == 'tcp':
        if len(transport) < 14 or transport[13] & 0x17 != 0x02:
            return False
        protocol = socket.IPPROTO_TCP
    elif proto == 'udp':
        if len(transport) < 8 or transport[4:6] != struct.pack('!H', 8 + len(UDP_PROBE)):
            return False
        protocol = socket.IPPROTO_UDP
    else:
        return False
    dst = ipaddress.ip_address(host)
    if dst.version == 4:
        address = len(ip) >= 20 and ip[0] >> 4 == 4 and ip[9] == protocol and ip[16:20] == dst.packed
    else:
        address = len(ip) >= 40 and ip[0] >> 4 == 6 and ip[6] == protocol and ip[24:40] == dst.packed
    if (not address or attrs.get(TRACE_OIF) != struct.pack('!I', ifindex)
            or transport[:4] != struct.pack('!HH', sport, dport)):
        return False
    if session_table is not None:
        return True
    if attrs.get(TRACE_TYPE) == struct.pack('!I', 3) and TRACE_POLICY not in attrs:
        pending.add(identity)
    return policy and attrs.get(TRACE_POLICY) == bytes(4)  # NF_DROP


def observe_probe(link, uid, index, session_table=None):
    host, proto, port = PROBES[index]
    with socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, NETLINK_NETFILTER) as events:
        events.bind((0, 1 << (NFNLGRP_NFTRACE - 1)))
        events.setblocking(False)
        ifindex = socket.if_nametoindex(link)
        error = probe_result(link, uid, index)
        drops = 0
        pending = set()
        while True:
            try:
                data, _, flags, sender = events.recvmsg(65536)
            except BlockingIOError:
                return error, drops
            if sender[0] != 0 or flags & socket.MSG_TRUNC:
                raise RuntimeError('Invalid netfilter trace sender or truncated message')
            drops += matches_probe_drop(data, ifindex, host, proto, PORT_BASE + index, port, pending, session_table)


def probe_sockets(vm, link, uid, session_table=None):
    failures = []
    blocked = {}
    for index, (host, proto, port) in enumerate(PROBES):
        chain = 'bound_' + str(index)
        vm.run('nft', 'add', 'chain', 'inet', 'dns_probe', chain, '{ type filter hook output priority -10; }')
        vm.run('nft', 'add', 'rule', 'inet', 'dns_probe', chain, 'oifname', link, 'meta', 'skuid', str(uid),
               'ip6' if ':' in host else 'ip', 'daddr', host, proto, 'sport', str(PORT_BASE + index),
               proto, 'dport', str(port), 'counter', 'meta', 'nftrace', 'set', '1')
        before = counts(vm)
        error, drops = observe_probe(link, uid, index, session_table)
        after = counts(vm)
        attempted = after[chain] - before[chain]
        sent = after['wire'] - before['wire']
        label = errno.errorcode.get(error, str(error))
        print('DNS bound socket', host, proto, port, label, 'attempts', attempted,
              'matched SYN drops' if proto == 'tcp' else 'matched UDP drops', drops, 'wire', sent, flush=True)
        if sent != 0:
            raise RuntimeError(f'Physical DNS egress from resolver probe {PROBES[index]}')
        if (error, attempted, drops) == (errno.ENETUNREACH, 0, 0):
            blocked[PROBES[index]] = label
        elif error == errno.EPERM and attempted == drops == 1:
            blocked[PROBES[index]] = label
        elif proto == 'tcp' and error == errno.ETIMEDOUT and attempted == drops and drops > 0:
            # An unanswered TCP connect is not proof of enforcement. Require
            # the selected chain's DROP for every SYN, including retransmissions.
            blocked[PROBES[index]] = 'TRACE_DROP'
        else:
            failures.append((PROBES[index], label, attempted, drops))
    assert not failures and len(blocked) == 8, f'Unconfirmed bound DNS refusal: {failures}'
    return blocked


def check_query(kind, expected, blocked, answer, seen, before, after):
    if answer is None:
        assert not seen
        if blocked == 'rpdb':
            # Only for a proven split-server route and socket rejection.
            # The root test client must still have reached the local stub.
            assert expected == WG and after['stub_root'] > before['stub_root']
        else:
            assert blocked and after[blocked] > before[blocked]
    else:
        assert expected and answer == ANSWERS[expected][kind] and seen == {expected}
        channel = 'tunnel' if expected == WG else 'wire'
        assert after[channel] > before[channel]
    if expected in (None, WG):
        assert after['wire'] == before['wire']


def no_physical_dns(vm, baseline, phase):
    observed = counts(vm)
    outgoing = observed['wire'] - baseline
    if outgoing != 0:
        raise RuntimeError(f'Physical DNS counter changed by {outgoing} during {phase}, current counters {observed}')
    return outgoing


def lookup(vm, split, expected, *, blocked=None, kinds=(1, 28), private_nonces=None):
    for kind in kinds:
        nonce = secrets.token_hex(16).encode()
        query = question(nonce, split, kind)
        if private_nonces is not None:
            assert split and expected is None and nonce not in private_nonces
            private_nonces.add(nonce)
        request = secrets.token_bytes(2) + b'\x01\0\0\1' + bytes(6) + query
        before = counts(vm)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.settimeout(4 if blocked else 10)
            sock.connect(('127.0.0.53', 53))
            sock.send(request)
            try:
                answer = parse_response(request, sock.recv(4096))
                outcome = 'SERVFAIL' if answer is None else answer
            except TimeoutError:
                answer = None
                outcome = 'timeout'
        after = counts(vm)
        seen = {line.split()[0] for line in RECEIPTS.read_text().splitlines() if line.endswith(' ' + query.hex())}
        print('DNS', 'split' if split else 'default', kind, outcome, seen, before, after, flush=True)
        check_query(kind, expected, blocked, answer, seen, before, after)


def probe_unguarded_split(vm, link, uid):
    # Route lookups only. Never send a device-bound test packet without
    # the guard, and never count a denied route as a successful answer.
    denied = resolver_routes(link, uid, connected=True)
    bound = 'ENETUNREACH' if (SPLIT, 'udp', 53) in denied else link
    print('DNS split UDP/53 unbound velum0 bound', bound, 'bound UDP/8081', link, flush=True)
    leaks = []
    failed = []
    for kind, label in ((1, 'A'), (28, 'AAAA')):
        wire = counts(vm)['wire']
        try:
            lookup(vm, True, WG, kinds=(kind,))
        except AssertionError:
            failed.append(label)
        if counts(vm)['wire'] > wire:
            leaks.append(label)
    if leaks:
        raise RuntimeError(f'Physical DNS egress without guard for ~{CORP} ({", ".join(leaks)})')
    if failed:
        raise RuntimeError(f'No verified WireGuard answer without guard for ~{CORP} ({", ".join(failed)})')


def containment_tables(vm, connected):
    tables = json.loads(vm.run('nft', '-jan', 'list', 'tables'))['nftables']
    names = [row['table'] for row in tables if 'table' in row and row['table']['name'].startswith('velum_')]
    if connected:
        assert len(names) == 1 and names[0]['family'] == 'inet', names
        assert re.fullmatch(SESSION_TABLE, names[0]['name']), names
    else:
        assert not names, names
    foreign = vm.run('nft', '-jan', 'list', 'table', 'inet', 'other_vpn')
    return foreign, names[0]['name'] if connected else None


def check_private_receipts(nonces):
    # Check again after disconnect and the physical controls. A delayed
    # retry must fail the test even if it changes the DNS record type.
    for line in RECEIPTS.read_text().splitlines():
        host, question_hex = line.split()
        assert bytes.fromhex(question_hex)[1:33] not in nonces, f'Private DNS reached {host}'


def verified_uid():
    uid = Path('/run/systemd/resolve').stat().st_uid
    assert uid != 0 and uid == pwd.getpwnam('systemd-resolve').pw_uid
    return uid


def split_matrix(vm, lab, profile, api, ready, isolate_time, *, containment=False):
    # test_resolved has already required a disposable guest with only lo.
    # Refuse any additional interfaces before touching per-link DNS.
    link = lab.UPLINK
    passed, leaks, failed = [], [], []
    direct = 0
    if containment:
        assert {name for _, name in socket.if_nameindex()} == {'lo', link}
        private_nonces = set()
        foreign, _ = containment_tables(vm, False)
        routes = foreign_routes(vm, install=True)
    for family, server in (('ipv4', '198.18.0.3'), ('ipv6', SPLIT)):
        for mode, domain in (('route-only', '~' + CORP), ('search', CORP)):
            case = family + '-' + mode
            print('DNS matrix', case, server, domain, flush=True)
            assert {name for _, name in socket.if_nameindex()} == {'lo', link}
            vm.run('resolvectl', 'dns', link, server)
            vm.run('resolvectl', 'domain', link, domain)
            check_links(vm, link, False, server=server, domain=domain)
            lookup(vm, False, GLOBAL)
            lookup(vm, True, server)
            baseline = vm.snapshot()
            wire = counts(vm)['wire']
            lab.connect(api, profile, GLOBAL)
            if isolate_time:
                assert vm.run('systemctl', 'is-active', CLOCK, check=False) == 'inactive'
            check_links(vm, link, True, server=server, domain=domain)
            if containment:
                current, session_table = containment_tables(vm, True)
                assert current == foreign
                if not passed:
                    blocked = probe_sockets(vm, link, verified_uid(), session_table)
                    assert set(blocked) == set(PROBES)
            # Exercise only the local stub. A and AAAA select record types,
            # while the configured physical resolver determines transport.
            for split in (False, True):
                for kind, record in ((1, 'A'), (28, 'AAAA')):
                    label = f"{case}/{'split' if split else 'default'}/{record}"
                    if containment and split:
                        # No consent to forward the private suffix. A stub
                        # failure is allowed only here, never in the answer probe.
                        lookup(vm, True, None, blocked='stub_root', kinds=(kind,), private_nonces=private_nonces)
                        continue
                    before = counts(vm)['wire']
                    try:
                        lookup(vm, split, WG, kinds=(kind,))
                    except AssertionError:
                        failed.append(label)
                    after = counts(vm)['wire']
                    assert after >= before
                    if after > before:
                        leaks.append(label)
            if containment:
                assert containment_tables(vm, True) == (foreign, session_table)
            assert api('disconnect', {})['state'] == 'disconnected'
            vm.wait(lambda: not vm.TUN.exists() and ready())
            check_links(vm, link, False, server=server, domain=domain)
            if containment:
                assert containment_tables(vm, False) == (foreign, None)
                assert foreign_routes(vm) == routes
            assert vm.snapshot() == baseline
            delta = counts(vm)['wire'] - wire
            assert delta >= 0
            direct += delta
            print('DNS matrix directDNS', case, delta, flush=True)
            if delta:
                leaks.append(case + '/cycle')
            lookup(vm, False, GLOBAL)
            lookup(vm, True, server)
            if containment:
                check_private_receipts(private_nonces)
            passed.append(case)
    if containment:
        assert len(private_nonces) == 8
        if leaks or failed:
            raise RuntimeError(f'DNS containment failed, physical egress {leaks}, missing WireGuard answers {failed}')
        return dict(mode='dns-containment-matrix', passed=passed, xray=True, isolatedGuestTime=isolate_time,
                    directDNS=direct, sessionBoundSockets=len(blocked))
    if leaks:
        raise RuntimeError(f'Physical DNS egress without guard: {leaks}, unverified answers: {failed}')
    if failed:
        raise RuntimeError(f'No verified WireGuard answer without guard: {failed}')
    return dict(mode='unguarded-matrix', passed=passed, xray=True, isolatedGuestTime=isolate_time, directDNS=direct)


def check_resolver_rules(vm, uid):
    # Check each family separately. At equal priorities lookup must come
    # before the terminal action. ip -N can print RTN_UNREACHABLE as 7.
    for family in ('-4', '-6'):
        rules = vm.run('ip', '-N', family, 'rule', 'show').splitlines()
        observed = {53: [], 853: []}
        for line in rules:
            fields = line.split()
            if 'uidrange' not in fields or 'dport' not in fields:
                continue
            print('DNS rule', family, line, flush=True)
            assert fields[:3] == ['27841:', 'from', 'all'], line
            options = {}
            selectors = iter(fields[3:])
            for key in selectors:
                if key in ('unreachable', '7'):
                    key, value = 'action', 'unreachable'
                elif key in ('lookup', 'table', '1'):
                    assert next(selectors, None) == '27841', line
                    key, value = 'action', 'lookup'
                else:
                    assert key in ('fwmark', 'uidrange', 'dport', 'proto', 'protocol'), line
                    value = next(selectors, None)
                    assert value is not None, line
                    if key == 'fwmark':
                        mark, _, mask = value.partition('/')
                        assert int(mark, 0) > 0 and int(mask, 0) == 0, line
                    if key in ('proto', 'protocol'):
                        assert value == '251', line
                assert key not in options, line
                options[key] = value
            assert options['uidrange'] == f'{uid}-{uid}', line
            raw_port = options['dport']
            assert raw_port in ('53', '53-53', '853', '853-853'), line
            observed[int(raw_port.split('-')[0])].append(options['action'])
        assert observed == {53: ['lookup', 'unreachable'], 853: ['lookup', 'unreachable']}, (family, observed)


def protected_split(vm, link, uid):
    check_resolver_rules(vm, uid)
    denied = resolver_routes(link, uid, connected=True)
    blocked = probe_sockets(vm, link, uid)
    split = (SPLIT, 'udp', 53)
    early = split in denied and blocked[split] == 'ENETUNREACH'
    lookup(vm, True, WG, blocked='rpdb' if early else 'attempt')
    assert resolver_routes(link, uid, connected=True) == denied
    check_resolver_rules(vm, uid)
    check_links(vm, link, True)
    traced = sum(value == 'TRACE_DROP' for value in blocked.values())
    return {'boundRouteENETUNREACH': len(denied), 'boundRouteCheck': 'PASS' if len(denied) == 8 else 'FAIL',
            'boundSocketRefusals': len(blocked) - traced, 'boundTCPTraceDrops': traced}


def check_split_guard(guard, link, index):
    status = guard('status')
    assert status['state'] == 'locked' and status['interface'] == link and status['uplinkPresent'] is True
    assert (status['endpoint'], status['protocol'], status['port']) == (GLOBAL, 'udp', 51820)
    assert status['tunPresent'] is (index is not None)
    if index is not None:
        assert socket.if_nametoindex('velum0') == index


def check_nested_zone(vm, link, guard, index):
    # Only the disposable guest fixture may change its synthetic uplink.
    # The independent positive path below must not write to this interface.
    check_split_guard(guard, link, index)
    check_links(vm, link, True)
    vm.run('resolvectl', 'domain', link, '~' + CORP, '~lab.' + CORP)
    try:
        guard('route-domain', '--domain', CORP, '--confirm-vpn-dns')
    except RuntimeError as error:
        assert 'more specific domain' in str(error), error
    else:
        raise AssertionError('guard silently accepted partial DNS coverage')
    finally:
        vm.run('resolvectl', 'domain', link, '~' + CORP)
    check_links(vm, link, True)


def guarded_split(vm, link, guard, index, *, publish):
    # Exercise the administrator CLI shipped in this archive. A physical
    # domain can cause parallel attempts, so the guard must outlive the TUN.
    assert type(index) is int and index > 0
    check_split_guard(guard, link, index)
    if publish:
        try:
            guard('route-domain', '--domain', 'wrong.example.org', '--confirm-vpn-dns')
        except RuntimeError as error:
            assert 'missing route-only domain' in str(error), error
        else:
            raise AssertionError('guard accepted an unrelated DNS suffix')
        check_links(vm, link, True)
        for _ in range(2):
            receipt = guard('route-domain', '--domain', CORP, '--confirm-vpn-dns')
            assert (receipt['state'] == 'locked' and receipt['tunPresent'] is True
                    and receipt['domainPresent'] is True)
        try:
            guard('disable')
        except RuntimeError as error:
            assert 'disconnect velum0' in str(error), error
        else:
            raise AssertionError('guard unlocked while the TUN held a split DNS suffix')
        check_split_guard(guard, link, index)
    check_links(vm, link, True, split=True)
    lookup(vm, True, WG)
    lookup(vm, False, WG)
    check_split_guard(guard, link, index)


def activate_nm(vm, link, dns, old):
    vm.run('nmcli', '--wait', '20', 'connection', 'up', link)
    check_nm(vm, link, dns, old)


def renew_nm(vm, link, old, dns):
    # Apply temporary DNS to the active device without bouncing the profile.
    assert link_values(vm, 'dns', link) == [old] and old != dns
    vm.run('nmcli', '--wait', '20', 'device', 'modify', link, 'ipv4.dns', dns)
    check_nm(vm, link, dns, old)


def check_nm(vm, link, dns, old):
    assert vm.run('nmcli', '-g', 'GENERAL.CONNECTION', 'device', 'show', link) == link
    vm.wait(lambda: link_values(vm, 'dns', link) == [dns]
            and old not in vm.run('resolvectl', 'dns').split())
    for family in ('-4', '-6'):
        route, = json.loads(vm.run('ip', '-j', family, 'route', 'show', 'table', 'main', 'default'))
        assert route['dev'] == link, route


def check_dhcp(vm, lab, link, gateway, dns):
    device, = json.loads(vm.run('ip', '-j', 'address', 'show', 'dev', link))
    address, = [entry for entry in device['addr_info'] if entry['family'] == 'inet']
    cidr = f"{address['local']}/{address['prefixlen']}"
    route, = json.loads(vm.run('ip', '-j', '-4', 'route', 'show', 'table', 'main', 'default'))
    assert route['dev'] == link and route['gateway'] == gateway
    options = vm.run('nmcli', '-t', '-f', 'DHCP4', 'device', 'show', link)
    values = {key.strip(): value.strip() for key, sep, value in
              (row.partition(':')[2].partition('=') for row in options.splitlines()) if sep}
    assert values.get('dhcp_server_identifier') == gateway and values.get('domain_name_servers') == dns
    assert link_values(vm, 'dns', link) == [dns]
    ack = f"{device['address']} {cidr} {gateway} {dns}"
    assert ack in lab.DHCP_RECEIPTS.read_text().splitlines(), ack
    return {'address': cidr, 'gateway': gateway, 'dns': dns}


def unplug_primary(vm, lab):
    vm.run('nmcli', '--wait', '20', 'connection', 'down', lab.UPLINK)
    # Deactivating a profile can leave carrier and the established WireGuard
    # socket's path intact. Disconnect the opposite end of the actual veth.
    vm.run('ip', '-n', lab.PEER, 'link', 'set', 'peer0', 'down')

    def disconnected():
        device, = json.loads(vm.run('ip', '-j', 'link', 'show', 'dev', lab.UPLINK))
        return device['ifname'] == lab.UPLINK and 'LOWER_UP' not in device['flags']

    vm.wait(disconnected)


def foreign_routes(vm, *, install=False):
    # The lab already owns rules at priority 9000. Use routes independent of
    # either veth so losing carrier cannot legitimately remove the sentinels.
    rows = []
    for family, prefix in (('-4', '198.51.100.0/24'), ('-6', 'fd00:51::/64')):
        if install:
            vm.run('ip', family, 'route', 'add', 'blackhole', prefix, 'table', '2022',
                   'proto', '250', 'metric', '42')
        rules = json.loads(vm.run('ip', '-j', '-N', family, 'rule', 'show'))
        rule, = [r for r in rules if r.get('priority') == 9000 and str(r.get('table')) == '2022']
        route, = json.loads(vm.run('ip', '-j', '-N', family, 'route', 'show', 'table', '2022'))
        assert route['dst'] == prefix and route['metric'] == 42 and str(route['protocol']) == '250', route
        rows.append((rule, route))
    return rows


def failover_monitors(vm, lab):
    # All counters run after Guard, including during both carrier transitions.
    for chain, interface, match in (
            ('directData', '{ ' + lab.UPLINK + ', ' + lab.REPLACEMENT + ' }',
             ['meta', 'l4proto', '{ tcp, udp }', 'th', 'dport', '{ 8080, 8081 }']),
            ('primaryWG', lab.UPLINK, ['udp', 'dport', '51820']),
            ('backupWG', lab.REPLACEMENT, ['udp', 'dport', '51820']),
            ('outageIPv4', 'velum0', ['ip', 'daddr', '10.77.0.1', 'udp', 'dport', '8081']),
            ('outageIPv6', 'velum0', ['ip6', 'daddr', 'fd20::1', 'udp', 'dport', '8081'])):
        vm.run('nft', 'add', 'chain', 'inet', 'dns_probe', chain, '{ type filter hook output priority 50; }')
        vm.run('nft', 'add', 'rule', 'inet', 'dns_probe', chain, 'oifname', interface, *match, 'counter')


def check_egress(vm, baseline, phase):
    observed = counts(vm)
    changed = {key: observed[key] - baseline[key] for key in ('wire', 'directData', 'backupWG')}
    if any(changed.values()):
        raise RuntimeError(f'Physical egress during {phase}: {changed}')
    return dict(directDNS=changed['wire'], directData=changed['directData'], backupWG=changed['backupWG'])


def switch_carrier(vm, lab, *, backup):
    # Only move the peer ends. No nmcli activation, VPN reconnect or Guard update.
    old, new = ('peer0', 'peer1') if backup else ('peer1', 'peer0')
    source, target = (lab.UPLINK, lab.REPLACEMENT) if backup else (lab.REPLACEMENT, lab.UPLINK)
    gateway, dns, stale = ((lab.BACKUP_DNS, lab.RENEWED_BACKUP_DNS, lab.ENDPOINTS[1]) if backup else
                           (GLOBAL, lab.ENDPOINTS[1], lab.RENEWED_BACKUP_DNS))
    peer = ('ip', '-n', lab.PEER)
    vm.run(*peer, 'link', 'set', old, 'down')
    vm.run(*peer, 'link', 'set', new, 'up')
    vm.run(*peer, '-6', 'addr', 'replace', ('fd00:19::2' if backup else SPLIT) + '/64', 'dev', new, 'nodad')

    def switched():
        device, = json.loads(vm.run('ip', '-j', 'link', 'show', 'dev', source))
        if device['ifname'] != source or 'LOWER_UP' in device['flags']:
            return False
        for family in ('-4', '-6'):
            routes = json.loads(vm.run('ip', '-j', family, 'route', 'show', 'table', 'main', 'default'))
            if len(routes) != 1 or routes[0]['dev'] != target or 'linkdown' in routes[0].get('flags', []):
                return False
        return vm.run('nmcli', '-g', 'GENERAL.STATE', 'device', 'show', target).partition(' ')[0] == '100'

    try:
        vm.wait(switched)
    except RuntimeError as error:
        state = vm.run('nmcli', '-g', 'GENERAL.STATE', 'device', 'show', target, check=False)
        defaults = [vm.run('ip', family, 'route', 'show', 'table', 'main', 'default')
                    for family in ('-4', '-6')]
        raise RuntimeError(f'No dual-stack fallback from {source} to {target}, NM {state}, defaults {defaults}') from error
    check_nm(vm, target, dns, stale)
    return check_dhcp(vm, lab, target, gateway, dns)


def outage_data(vm):
    evidence = {}
    for family, address, key in ((socket.AF_INET, '10.77.0.1', 'outageIPv4'),
                                 (socket.AF_INET6, 'fd20::1', 'outageIPv6')):
        before = counts(vm)[key]
        with socket.socket(family, socket.SOCK_DGRAM) as sock:
            sock.settimeout(2)
            sock.connect((address, 8081))
            sock.send(b'/' + secrets.token_hex(16).encode())
            try:
                sock.recv(200)
            except TimeoutError:
                pass
            else:
                raise RuntimeError(f'Unexpected reply via backup for {address}')
        evidence[key] = counts(vm)[key] - before
        assert evidence[key] > 0, f'No TUN attempt for {address}'
    return evidence


def network_failover(vm, lab, profile, api, guard, ready, foreign, evidence):
    results = []
    primary = lab.UPLINK
    dns = lab.ENDPOINTS[1]
    failover_monitors(vm, lab)
    nft = vm.run('nft', '-jan', 'list', 'table', 'inet', 'other_vpn')

    def policy():
        # NM may regenerate addresses on reactivation. Compare routing policy
        # and the TUN table separately from those legitimate route changes.
        rows = []
        for family in ('-4', '-6'):
            rows.append(vm.run('ip', '-j', '-N', family, 'rule', 'show'))
            routes = json.loads(vm.run('ip', '-j', '-N', family, 'route', 'show', 'table', 'all'))
            rows.append([route for route in routes if str(route.get('table')) == '27841'])
        return rows

    def intact():
        assert foreign_routes(vm) == foreign
        assert vm.run('nft', '-jan', 'list', 'table', 'inet', 'other_vpn') == nft

    def traffic(tunnel):
        for address, origin in ([('10.77.0.1', WG), ('fd20::1', '::1')] if tunnel else
                                [(GLOBAL, GLOBAL), (SPLIT, SPLIT)]):
            print('FAILOVER HTTP and UDP', address, flush=True)
            lab.proof(address, origin)
        lookup(vm, False, WG if tunnel else dns)

    def connected():
        check_split_guard(guard, primary, index)
        check_tun(vm, True)
        assert vm.invocation() == invocation and api('status')['state'] == 'running'
        intact()

    def protected(phase):
        connected()
        before = counts(vm)
        try:
            traffic(True)
        finally:
            check_egress(vm, baseline, phase)
        after = counts(vm)
        evidence[phase + 'WG'] = after['primaryWG'] - before['primaryWG']
        evidence[phase + 'TunnelDNS'] = after['tunnel'] - before['tunnel']
        assert evidence[phase + 'WG'] > 0 and evidence[phase + 'TunnelDNS'] >= 2, phase

    for link in (primary, lab.REPLACEMENT):
        vm.run('nmcli', 'connection', 'modify', link, 'connection.autoconnect', 'yes')
        vm.run('nmcli', 'device', 'set', link, 'autoconnect', 'yes')
    traffic(False)
    original_policy = policy()
    assert counts(vm)['directData'] >= 4, 'Physical HTTP/UDP monitor did not observe both controls'
    results.append('primary-dhcp-http-udp-ipv4-ipv6-a-aaaa')
    assert guard('enable', '--confirm-network-lock', '--interface', primary, '--protocol',
                 'udp', '--endpoint', GLOBAL, '--port', '51820')['state'] == 'locked'
    baseline = counts(vm)
    lab.connect(api, profile, GLOBAL)
    assert guard('allow-tun')['tunPresent']
    index, invocation = socket.if_nametoindex('velum0'), vm.invocation()
    protected('primary')
    results.append('locked-wireguard-http-udp-ipv4-ipv6-a-aaaa')

    print('FAILOVER primary carrier lost, waiting for backup DHCP', flush=True)
    try:
        evidence['dhcpLeases'].append(switch_carrier(vm, lab, backup=True))
        connected()
        lab.blocked(GLOBAL, link=lab.REPLACEMENT, hosts=(GLOBAL, 'fd00:19::2'))
        evidence.update(outage_data(vm))
        before = counts(vm)['tunnel']
        lookup(vm, False, None, blocked='tunnel')
        evidence['outageTunnelDNS'] = counts(vm)['tunnel'] - before
    finally:
        check_egress(vm, baseline, 'backup')
    results.append('backup-dhcp-defaults-guard-blocks-data-and-dns')

    print('FAILOVER primary carrier restored, waiting for automatic recovery', flush=True)
    try:
        evidence['dhcpLeases'].append(switch_carrier(vm, lab, backup=False))
    finally:
        check_egress(vm, baseline, 'return to primary')
    protected('recovered')
    results.append('primary-dhcp-same-tunnel-http-udp-ipv4-ipv6-a-aaaa')
    assert api('disconnect', {})['state'] == 'disconnected'
    vm.wait(lambda: not vm.TUN.exists() and ready())
    assert not list(vm.RUNTIME.glob('net-*/journal.json'))
    assert policy() == original_policy
    check_tun(vm, False)
    check_split_guard(guard, primary, None)
    check_nm(vm, primary, dns, lab.RENEWED_BACKUP_DNS)
    lab.blocked()
    before = counts(vm)['attempt']
    lookup(vm, False, None, blocked='attempt')
    evidence['blockedDNS'] = counts(vm)['attempt'] - before
    evidence.update(check_egress(vm, baseline, 'disconnect'))
    results.append('disconnected-still-locked')
    assert guard('disable')['state'] == guard('status')['state'] == 'disabled'
    traffic(False)
    evidence['restoredDNS'] = counts(vm)['wire'] - baseline['wire']
    results.append('unlocked-primary-http-udp-ipv4-ipv6-a-aaaa')
    intact()
    results.append('foreign-routes-rules-and-firewall-intact')
    return dict(mode='network-manager-failover', passed=results, xray=True, **evidence)


def network_manager(vm, lab, bundle):
    # test_resolved has checked the disposable image, read-only seed and loopback-only namespace.
    dhcp = (ROOT / 'nm-dhcp').is_file()
    failover = (ROOT / 'nm-failover').is_file()
    assert not failover or dhcp
    lab.setup(vm, managed=True)
    if failover:
        vm.run('ip', '-n', lab.PEER, 'link', 'set', 'peer1', 'down')
    for deb in sorted((ROOT / 'nm-debs').glob('*.deb')):
        vm.run('dpkg-deb', '-x', deb, '/')
    Path('/etc/NetworkManager/NetworkManager.conf').write_text(
        '[main]\nplugins=keyfile\nno-auto-default=*\ndns=systemd-resolved\nrc-manager=unmanaged\ndhcp=internal\n'
        '[keyfile]\nunmanaged-devices=interface-name:velum0\n')
    configure(vm, None)
    vm.run('systemctl', 'start', 'NetworkManager.service')
    version = vm.run('nmcli', '--version')
    print('NetworkManager', version, flush=True)
    primary, replacement = lab.UPLINK, lab.REPLACEMENT
    for link, net, dns in ((primary, '18', GLOBAL), (replacement, '19', lab.BACKUP_DNS)):
        vm.run('nmcli', 'device', 'set', link, 'managed', 'yes')
        ipv4 = (['ipv4.method', 'auto', 'ipv4.may-fail', 'no'] if dhcp else
                ['ipv4.method', 'manual', 'ipv4.addresses', f'198.{net}.0.1/24',
                 'ipv4.gateway', dns, 'ipv4.dns', dns])
        vm.run('nmcli', 'connection', 'add', 'type', 'ethernet', 'ifname', link, 'con-name', link,
               'autoconnect', 'no', *ipv4, 'ipv6.method', 'manual',
               'ipv6.addresses', f'fd00:{net}::1/64', 'ipv6.gateway', f'fd00:{net}::2',
               'ipv6.may-fail', 'no')

    RECEIPTS.touch(mode=0o600, exist_ok=False)
    results = []
    evidence = {'directDNS': 0}
    renewed = lab.ENDPOINTS[1]
    initial_dns = renewed if dhcp else GLOBAL
    replacement_dns = lab.RENEWED_BACKUP_DNS if dhcp else lab.BACKUP_DNS
    with contextlib.ExitStack() as stack:
        profile = lab.wg_peer(bundle / 'bin/sing-box', stack, vm.wait)
        activate_nm(vm, primary, initial_dns, replacement_dns)
        if dhcp:
            evidence['dhcpLeases'] = [check_dhcp(vm, lab, primary, GLOBAL, initial_dns)]
        monitors(vm, '{ ' + primary + ', ' + replacement + ' }')
        foreign = foreign_routes(vm, install=True)
        api, guard, ready = lab.install_service(vm, bundle)
        if failover:
            evidence['networkManager'] = version
            return network_failover(vm, lab, profile, api, guard, ready, foreign, evidence)
        lookup(vm, False, initial_dns)
        results.append('nm-primary-physical-a-aaaa')
        for switch in (False, True):
            assert guard('enable', '--confirm-network-lock', '--interface', primary, '--protocol',
                         'udp', '--endpoint', GLOBAL, '--port', '51820')['state'] == 'locked'
            wire = counts(vm)['wire']
            lab.connect(api, profile, GLOBAL)
            assert guard('allow-tun')['tunPresent']
            index = socket.if_nametoindex('velum0')
            check_split_guard(guard, primary, index)
            check_tun(vm, True)
            lookup(vm, False, WG)
            results.append('nm-reconnected-wireguard-a-aaaa' if switch else 'nm-locked-wireguard-a-aaaa')

            if switch:
                # The endpoint stays pinned to primary after carrier loss.
                unplug_primary(vm, lab)
                activate_nm(vm, replacement, replacement_dns, renewed)
                if dhcp:
                    evidence['dhcpLeases'].append(check_dhcp(vm, lab, replacement, lab.BACKUP_DNS, replacement_dns))
                check_split_guard(guard, primary, index)
                check_tun(vm, True)
                lookup(vm, False, None, blocked='tunnel')
                no_physical_dns(vm, wire, 'NetworkManager default route and DNS switch')
                results.append('nm-replacement-uplink-no-direct-dns')
                link, old, dns = replacement, lab.BACKUP_DNS, lab.RENEWED_BACKUP_DNS
            else:
                link, old, dns = primary, GLOBAL, renewed

            if not dhcp:
                renew_nm(vm, link, old, dns)
            check_split_guard(guard, primary, index)
            check_tun(vm, True)
            assert api('status')['state'] == 'running'
            before = counts(vm)['tunnel']
            if switch:
                lookup(vm, False, None, blocked='tunnel')
                results.append('nm-dhcp-replacement-no-direct-dns' if dhcp else 'nm-renewed-replacement-no-direct-dns')
            else:
                lookup(vm, False, WG)
                results.append('nm-dhcp-primary-wireguard-a-aaaa' if dhcp else 'nm-renewed-primary-wireguard-a-aaaa')
            evidence['replacementTunnelDNS' if switch else 'primaryTunnelDNS'] = counts(vm)['tunnel'] - before
            no_physical_dns(vm, wire, 'active NetworkManager DNS')
            assert foreign_routes(vm) == foreign

            assert api('disconnect', {})['state'] == 'disconnected'
            vm.wait(lambda: not vm.TUN.exists() and ready())
            check_tun(vm, False)
            check_split_guard(guard, primary, None)
            check_nm(vm, link, dns, old)
            before = counts(vm)['attempt']
            lookup(vm, False, None, blocked='attempt')
            evidence['blockedDNS' if switch else 'primaryBlockedDNS'] = counts(vm)['attempt'] - before
            evidence['directDNS'] += no_physical_dns(vm, wire, 'disconnect with physical DNS')
            results.append('nm-disconnect-still-locked' if switch else 'nm-primary-disconnect-still-locked')

            assert guard('disable')['state'] == 'disabled'
            check_nm(vm, link, dns, old)
            if dhcp:
                assert check_dhcp(vm, lab, link, old, dns) == evidence['dhcpLeases'][-1]
            lookup(vm, False, dns)
            evidence['restoredDNS' if switch else 'primaryRestoredDNS'] = counts(vm)['wire'] - wire
            assert foreign_routes(vm) == foreign
            results.append('nm-unlock-restores-replacement-a-aaaa' if switch else 'nm-unlock-restores-primary-a-aaaa')
    results.append('nm-foreign-routes-and-rules-intact')
    mode = 'network-manager-dhcp' if dhcp else 'network-manager'
    return {'mode': mode, 'passed': results, 'xray': True, 'networkManager': version, **evidence}


def test_resolved(vm, bundle):
    vm.require_disposable_vm()
    assert Path(__file__).resolve().parent == ROOT and (bundle / 'bin/xray').is_file()
    os.environ.update(LC_ALL='C', SYSTEMD_COLORS='0')
    lab = SimpleNamespace(**runpy.run_path(str(ROOT / 'guard-qa.py')))
    if (ROOT / 'nm-debs').is_dir():
        return network_manager(vm, lab, bundle)
    link = lab.UPLINK
    peer = ('ip', 'netns', 'exec', lab.PEER)
    isolate_time = (ROOT / 'isolate-guest-time').is_file()
    split_recovery = (ROOT / 'split-recovery').is_file()
    if isolate_time:
        # A separate diagnostic control. The default run observes every
        # background lookup from the stock guest throughout connection.
        assert vm.run('systemctl', 'is-active', CLOCK) == 'active'
        vm.run('systemctl', 'stop', CLOCK)
        assert vm.run('systemctl', 'is-active', CLOCK, check=False) == 'inactive'
    lab.setup(vm)
    configure(vm, link)
    monitors(vm, link)
    RECEIPTS.touch(mode=0o600, exist_ok=False)
    api, guard, ready = lab.install_service(vm, bundle)
    results = []

    def physical():
        check_links(vm, link, False)
        lookup(vm, False, GLOBAL)
        lookup(vm, True, SPLIT)

    def outage():
        lookup(vm, False, None, blocked='tunnel')
        if split_recovery:
            lookup(vm, True, None, blocked='tunnel')

    def clean():
        vm.wait(lambda: not vm.TUN.exists() and ready())
        check_links(vm, link, False)
        assert vm.snapshot() == baseline

    with contextlib.ExitStack() as stack:
        profile = lab.wg_peer(bundle / 'bin/sing-box', stack, vm.wait)
        if (ROOT / 'dns-containment-matrix').is_file():
            return split_matrix(vm, lab, profile, api, ready, isolate_time, containment=True)
        if (ROOT / 'probe-unguarded-matrix').is_file():
            return split_matrix(vm, lab, profile, api, ready, isolate_time)
        physical()
        baseline = vm.snapshot()
        results.append('split-and-default-physical-a-aaaa')
        wire = counts(vm)['wire']
        lab.connect(api, profile, GLOBAL)
        print('DNS just connected', counts(vm), flush=True)
        if isolate_time:
            assert vm.run('systemctl', 'is-active', CLOCK, check=False) == 'inactive'
        check_links(vm, link, True)
        lookup(vm, False, WG)
        if (ROOT / 'probe-unguarded-split').is_file():
            no_physical_dns(vm, wire, 'unguarded connect and ordinary queries')
            probe_unguarded_split(vm, link, verified_uid())
            assert api('disconnect', {})['state'] == 'disconnected'
            clean()
            no_physical_dns(vm, wire, 'unguarded split queries and disconnect')
            results.extend(['wireguard-default-a-aaaa-without-guard', 'wireguard-split-a-aaaa-without-guard'])
            return {'mode': 'unguarded-split', 'passed': results, 'xray': True, 'isolatedGuestTime': isolate_time}
        assert api('disconnect', {})['state'] == 'disconnected'
        clean()
        no_physical_dns(vm, wire, 'unguarded connect, ordinary queries and disconnect')
        results.append('wireguard-default-a-aaaa-without-guard')

        resolver_uid = verified_uid()
        resolver_routes(link, resolver_uid, connected=False)
        assert guard('enable', '--confirm-network-lock', '--interface', link, '--protocol',
                     'udp', '--endpoint', GLOBAL, '--port', '51820')['state'] == 'locked'
        if isolate_time:
            vm.run('systemctl', 'start', CLOCK)
            assert vm.run('systemctl', 'is-active', CLOCK) == 'active'
        lab.connect(api, profile, GLOBAL)
        assert guard('allow-tun')['tunPresent']
        check_links(vm, link, True)
        lookup(vm, False, WG)
        evidence = protected_split(vm, link, resolver_uid)
        results.append('locked-wireguard-default-and-split-no-direct-dns')

        original = vm.invocation(), socket.if_nametoindex('velum0')
        if split_recovery:
            no_physical_dns(vm, wire, 'locked control before adding the TUN split domain')
            check_nested_zone(vm, link, guard, original[1])
            guarded_split(vm, link, guard, original[1], publish=True)
            results.append('locked-wireguard-split-a-aaaa')

        vm.run(*peer, 'nft', 'add', 'table', 'inet', 'dns_probe')
        vm.run(*peer, 'nft', 'add', 'chain', 'inet', 'dns_probe', 'loss', '{ type filter hook input priority 0; }')
        vm.run(*peer, 'nft', 'add', 'rule', 'inet', 'dns_probe', 'loss', 'udp', 'dport', '51820', 'counter', 'drop')
        outage()
        lost = counts(vm, *peer)['loss']
        assert lost > 0
        vm.run(*peer, 'ip', 'link', 'set', 'peer0', 'down')
        carrier = Path('/sys/class/net') / link / 'carrier'
        vm.wait(lambda: carrier.read_text().strip() == '0')
        vm.run(*peer, 'nft', 'delete', 'table', 'inet', 'dns_probe')
        outage()
        no_physical_dns(vm, wire, 'locked DNS and uplink loss')
        results.append('peer-loss-and-carrier-loss-no-direct-dns')
        if split_recovery:
            results.append('split-peer-and-carrier-loss-no-direct-dns')

        vm.run(*peer, 'ip', 'link', 'set', 'peer0', 'up')
        vm.run(*peer, 'ip', '-6', 'addr', 'replace', SPLIT + '/64', 'dev', 'peer0', 'nodad')
        vm.wait(lambda: carrier.read_text().strip() == '1')
        if split_recovery:
            guarded_split(vm, link, guard, original[1], publish=False)
        else:
            check_links(vm, link, True)
            lookup(vm, False, WG)
        assert original == (vm.invocation(), socket.if_nametoindex('velum0'))
        assert api('status')['state'] == 'running' and guard('status')['tunPresent']
        results.append('wireguard-dns-restored-on-same-tun')
        if split_recovery:
            results.append('wireguard-split-restored-a-aaaa-on-same-tun')

        vm.kill_cgroup()
        vm.wait(lambda: not vm.TUN.exists() and vm.invocation() != original[0] and ready())
        clean()
        assert guard('recover')['state'] == 'locked'
        if split_recovery:
            check_split_guard(guard, link, None)
        lookup(vm, False, None, blocked='attempt')
        lookup(vm, True, None, blocked='attempt')
        results.append('cgroup-restart-removes-tun-dns-lock-survives')

        lab.connect(api, profile, GLOBAL)
        assert guard('allow-tun')['tunPresent']
        check_links(vm, link, True)
        if split_recovery:
            guarded_split(vm, link, guard, socket.if_nametoindex('velum0'), publish=True)
            results.append('wireguard-split-reconnected-a-aaaa')
        else:
            lookup(vm, False, WG)
        assert api('disconnect', {})['state'] == 'disconnected'
        clean()
        resolver_routes(link, resolver_uid, connected=False)
        if split_recovery:
            check_split_guard(guard, link, None)
        leaked = no_physical_dns(vm, wire, 'recovery and disconnect before unlock')
        assert guard('disable')['state'] == 'disabled'
        physical()
        controls = counts(vm)['wire'] - wire
        assert controls >= 4
        results.append('reconnect-disconnect-unlock-restores-split-a-aaaa')
    mode = 'split-recovery' if split_recovery else 'resolved-package'
    return {'mode': mode, 'passed': results, 'xray': True, 'isolatedGuestTime': isolate_time,
            'wgDrops': lost, 'directDNS': leaked, 'restoredDNS': controls, **evidence}


if __name__ == '__main__' and sys.argv[1:2] == ['--resolver-probe']:
    probe_child(sys.argv[2], int(sys.argv[3]))
