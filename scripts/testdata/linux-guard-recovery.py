"""WireGuard + nftables exercise for test-linux-systemd-vm.py, never the host."""
import base64
import contextlib
import hashlib
import http.client
import json
import os
from pathlib import Path
import runpy
import secrets
import selectors
import socket
import struct
import subprocess
import sys
import urllib.request

ROOT = Path('/mnt/velum-f2')
GUARD_RUNTIME = Path('/run/velum-guard')
PEER = 'velum-lab'
UPLINK = 'f2uplink'
REPLACEMENT = 'f2backup'
BACKUP_DNS = '198.19.0.2'
RENEWED_BACKUP_DNS = '198.19.0.3'
ENDPOINTS = ('198.18.0.2', '198.18.0.3')
DNS_NAME = b'\x05velum\x07invalid\0'
DHCP_COOKIE = b'\x63\x82\x53\x63'
DHCP_RECEIPTS = Path('/run/velum-dhcp-receipts')


def dhcp_reply(packet, gateway, dns, offers):
    """One fresh DHCPv4 lease per veth. Only ACK a matching SELECTING request."""
    if (packet[:3] != b'\x01\x01\x06' or packet[12:28] != bytes(16)
            or packet[236:240] != DHCP_COOKIE):
        return
    fields = {}
    offset = 240
    while offset < len(packet):
        code = packet[offset]
        offset += 1
        if code == 255:
            break
        if code == 0:
            continue
        if offset == len(packet) or code in fields:
            return
        size = packet[offset]
        offset += 1
        fields[code] = packet[offset:offset + size]
        offset += size
    else:
        return

    server = socket.inet_aton(gateway)
    address = server[:3] + b'\x01'
    xid, mac = packet[4:8], packet[28:34]
    key = (gateway, mac, xid)
    if fields.get(53) == b'\x01':
        offers.add(key)
        kind = 2
    elif (fields.get(53) == b'\x03' and key in offers
          and fields.get(54) == server and fields.get(50) == address):
        kind = 5
    else:
        return
    reply = bytearray(240)
    reply[:3] = b'\x02\x01\x06'
    reply[4:8] = xid
    reply[10:12] = packet[10:12]
    reply[16:20] = address
    reply[28:34] = mac
    reply[236:] = DHCP_COOKIE
    for code, data in [(53, bytes([kind])), (54, server), (51, struct.pack('!I', 3600)),
                       (1, b'\xff\xff\xff\x00'), (3, server), (6, socket.inet_aton(dns)),
                       (61, fields.get(61))]:
        if data:
            reply.extend(bytes([code, len(data)]) + data)
    reply.append(255)
    return reply.ljust(300, b'\0'), kind, mac.hex(':'), socket.inet_ntoa(address)


def exchange():
    # Only the second network namespace of this disposable, NIC-less guest.
    managed = (ROOT / 'nm-debs').is_dir()
    interfaces = {'lo', 'peer0', 'peer1'} if managed else {'lo', 'peer0'}
    if (not __debug__ or os.geteuid() != 0 or Path(__file__).parent != ROOT
            or not os.statvfs(ROOT).f_flag & os.ST_RDONLY
            or Path('/run/velum-f2-disposable').read_text().strip() != 'no-host-network'
            or os.path.samefile('/proc/self/ns/net', '/proc/1/ns/net')
            or {n for _, n in socket.if_nameindex()} != interfaces):
        raise SystemExit('Expected the disposable peer')
    resolved = ROOT / 'resolved-qa.py'
    dns_reply = runpy.run_path(str(resolved))['dns_reply'] if resolved.is_file() else None
    with selectors.DefaultSelector() as selector, contextlib.ExitStack() as stack:
        hosts = ['127.0.0.1', '::1', *ENDPOINTS, 'fd00:18::2']
        if managed:
            hosts.extend((BACKUP_DNS, RENEWED_BACKUP_DNS))
        if managed and (ROOT / 'nm-dhcp').is_file():
            offers = set()
            DHCP_RECEIPTS.touch(mode=0o600, exist_ok=False)
            for link, pair in [('peer0', ENDPOINTS), ('peer1', (BACKUP_DNS, RENEWED_BACKUP_DNS))]:
                sock = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, link.encode() + b'\0')
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
                sock.bind(('', 67))
                selector.register(sock, selectors.EVENT_READ, pair)
        for host in hosts:
            for kind, port in ((socket.SOCK_DGRAM, 53), (socket.SOCK_DGRAM, 8081), (socket.SOCK_STREAM, 8080)):
                family = socket.AF_INET6 if ':' in host else socket.AF_INET
                sock = stack.enter_context(socket.socket(family, kind))
                sock.bind((host, port))
                if kind == socket.SOCK_STREAM:
                    sock.listen()
                selector.register(sock, selectors.EVENT_READ, port)
        Path('/run/velum-peer-ready').touch(exist_ok=False)
        while True:
            for key, _ in selector.select():
                sock, port = key.fileobj, key.data
                if port == 8080:
                    conn, _ = sock.accept()
                    with conn:
                        conn.settimeout(4)
                        with conn.makefile('rb') as request:
                            path = request.readline(200).split()[1]
                            while request.readline(2048).strip():
                                pass
                        answer = sock.getsockname()[0].encode() + path
                        conn.sendall(b'HTTP/1.0 200 OK\r\n\r\n' + answer)
                    continue
                request, source = sock.recvfrom(2048)
                if isinstance(port, tuple):
                    if source[1] != 68:
                        continue
                    gateway, dns = port
                    response = dhcp_reply(request, gateway, dns, offers)
                    if response:
                        reply, kind, mac, address = response
                        sock.sendto(reply, ('255.255.255.255', 68))
                        print('DHCP', 'OFFER' if kind == 2 else 'ACK', address, gateway, dns, flush=True)
                        if kind == 5:
                            with DHCP_RECEIPTS.open('a') as log:
                                print(mac, address + '/24', gateway, dns, file=log)
                    continue
                if port == 53 and dns_reply:
                    reply = dns_reply(request, sock.getsockname()[0])
                    if reply is None:
                        continue
                elif port == 53:
                    if request[12:-4] != DNS_NAME:
                        continue
                    size = 4 if request[-4:-2] == b'\0\1' else 16
                    reply = (request[:2] + b'\x81\x80\0\1\0\1\0\0\0\0' + request[12:]
                             + b'\xc0\x0c' + request[-4:] + struct.pack('!IH', 0, size) + b'\x77' * size)
                else:
                    reply = sock.getsockname()[0].encode() + request
                sock.sendto(reply, source)


def proof(target, receiver):
    nonce = secrets.token_hex(16).encode()
    expected = receiver.encode() + b'/' + nonce
    client = http.client.HTTPConnection(target, 8080, timeout=12)
    try:
        client.request('GET', '/' + nonce.decode())
        response = client.getresponse()
        assert response.status == 200 and response.read(200) == expected
    finally:
        client.close()
    family = socket.AF_INET6 if ':' in target else socket.AF_INET
    with socket.socket(family, socket.SOCK_DGRAM) as sock:
        sock.settimeout(8)
        sock.connect((target, 8081))
        sock.send(b'/' + nonce)
        assert sock.recv(200) == expected


def tunnel_proof():
    for ip, origin in [('10.77.0.1', '127.0.0.1'), ('fd20::1', '::1')]:
        proof(ip, origin)
    # This resolver is outside AllowedIPs. The DNS policy has to intercept
    # the request and route it to 10.77.0.1 through WireGuard.
    for qtype, length in [(1, 4), (28, 16)]:
        question = (secrets.token_bytes(2) + b'\x01\0\0\1' + bytes(6)
                    + DNS_NAME + struct.pack('!HH', qtype, 1))
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.settimeout(6)
            sock.connect(('203.0.113.53', 53))
            sock.send(question)
            answer = sock.recv(2048)
            assert answer[:2] == question[:2] and answer[2] & 128 and answer[3] & 15 == 0
            assert answer[6:8] == b'\0\1' and b'\x77' * length in answer[12:]


def blocked(retired=None, *, link=UPLINK, hosts=(ENDPOINTS[0], 'fd00:18::2')):
    # A refused/absent origin or an unanswered ARP request is insufficient.
    for family, host in zip((socket.AF_INET, socket.AF_INET6), hosts, strict=True):
        for port in (53, 8081, *([51820] if host == retired else [])):
            with socket.socket(family, socket.SOCK_DGRAM) as sock:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, link.encode() + b'\0')
                try:
                    sock.sendto(b'direct', (host, port))
                except PermissionError:
                    continue
                raise AssertionError('Physical datagram escaped guard')


def setup(vm, *, managed=False):
    # Extract the pinned binaries only. Do not start nftables.service or
    # run package maintainer scripts. The entire disk overlay is disposable.
    for path in sorted((ROOT / 'nft-debs').glob('*.deb')):
        vm.run('dpkg-deb', '-x', path, '/')
    vm.run('nft', '--version')
    setup_network(vm, managed=managed)


def setup_network(vm, *, managed=False):
    vm.run('ip', 'netns', 'add', PEER)
    vm.run('ip', 'link', 'add', UPLINK, 'type', 'veth', 'peer', 'name', 'peer0', 'netns', PEER)
    for peer, device, suffix in [(False, UPLINK, '1'), (True, 'peer0', '2')]:
        if managed and not peer:
            continue  # Both guest interfaces are configured exclusively by NetworkManager.
        cmd = ['ip', '-n', PEER] if peer else ['ip']
        vm.run(*cmd, 'link', 'set', device, 'up')
        vm.run(*cmd, 'addr', 'add', '198.18.0.' + suffix + '/24', 'dev', device)
        vm.run(*cmd, '-6', 'addr', 'add', 'fd00:18::' + suffix + '/64', 'dev', device, 'nodad')
    vm.run('ip', '-n', PEER, 'addr', 'add', ENDPOINTS[1] + '/24', 'dev', 'peer0')
    vm.run('ip', '-n', PEER, 'link', 'set', 'lo', 'up')
    if managed:
        vm.run('ip', 'link', 'add', REPLACEMENT, 'type', 'veth', 'peer', 'name', 'peer1', 'netns', PEER)
        vm.run('ip', '-n', PEER, 'link', 'set', 'peer1', 'up')
        for address in (BACKUP_DNS, RENEWED_BACKUP_DNS):
            vm.run('ip', '-n', PEER, 'addr', 'add', address + '/24', 'dev', 'peer1')
        vm.run('ip', '-n', PEER, '-6', 'addr', 'add', 'fd00:19::2/64', 'dev', 'peer1', 'nodad')
    for family, gateway in [('-4', ENDPOINTS[0]), ('-6', 'fd00:18::2')]:
        if not managed:
            vm.run('ip', family, 'route', 'add', 'default', 'via', gateway)
        vm.run('ip', family, 'rule', 'add', 'pref', '9000', 'table', '2022')
    vm.wait(lambda: 'tentative' not in vm.run('ip', '-6', 'addr', 'show', 'dev', UPLINK))
    vm.run('nft', 'add', 'table', 'inet', 'other_vpn')
    vm.run('nft', 'add', 'chain', 'inet', 'other_vpn', 'user_rules')


def wg_peer(core, stack, wait):
    def generate():
        output = subprocess.check_output([core, 'generate', 'wg-keypair'], text=True, timeout=5)
        return [line.split(': ', 1)[1] for line in output.splitlines()]

    server, public = generate()
    client, allowed = generate()
    psk = base64.b64encode(secrets.token_bytes(32)).decode()
    config = {
        'log': {'disabled': True},
        'endpoints': [{
            'type': 'wireguard', 'tag': 'peer', 'system': False, 'listen_port': 51820,
            'address': ['10.77.0.1/32', 'fd20::1/128'], 'private_key': server,
            'peers': [{'public_key': allowed, 'pre_shared_key': psk,
                       'allowed_ips': ['10.77.0.2/32', 'fd20::2/128']}],
        }],
        'outbounds': [{'type': 'direct', 'tag': 'local'}], 'route': {'final': 'local'},
    }
    prefix = ['ip', 'netns', 'exec', PEER]
    for args, content in [([sys.executable, '-I', __file__, '--peer'], None),
                          ([core, 'run', '-c', 'stdin'], json.dumps(config).encode())]:
        child = stack.enter_context(subprocess.Popen([*prefix, *args], stdin=subprocess.PIPE, stderr=subprocess.DEVNULL))
        stack.callback(child.kill)
        with child.stdin:
            if content:
                child.stdin.write(content)
    wait(lambda: Path('/run/velum-peer-ready').exists() and
         ':51820 ' in subprocess.check_output([*prefix, 'ss', '-unl'], text=True))

    def profile(ip):
        return (f'[Interface]\nPrivateKey={client}\nAddress=10.77.0.2/32,fd20::2/128\nDNS=10.77.0.1\n'
                f'[Peer]\nPublicKey={public}\nPresharedKey={psk}\nEndpoint={ip}:51820\n'
                'AllowedIPs=10.77.0.1/32,fd20::1/128\n')
    return profile


def install_service(vm, bundle):
    user, original = vm.gui_token()
    vm.POLICY.parent.mkdir(parents=True, exist_ok=True)
    vm.run(bundle / 'scripts/install-linux-service.sh', '--interface', UPLINK,
           '--user', user.pw_name, '--token-file', original)
    assert (vm.CONFIG / 'token').read_bytes() == original.read_bytes()
    return service_clients(vm, bundle, original)


def service_clients(vm, bundle, original):
    auth = {'Authorization': 'Bearer ' + original.read_text().strip(), 'Content-Type': 'application/json'}
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def api(path, body=None):
        request = urllib.request.Request('http://127.0.0.1:27841/v1/' + path,
                                         None if body is None else json.dumps(body).encode(), auth)
        with opener.open(request, timeout=20) as response:
            return json.load(response)

    def guard(*args):
        return json.loads(vm.run(sys.executable, '-I', '-S', bundle / 'scripts/linux-guard/velum_guard.py', *args))

    def ready():
        status = api('status')
        return status['state'] == 'disconnected' and status['serviceMode'] == 'systemd' and status['tunAllowed']

    vm.wait(ready)
    return api, guard, ready


def wireguard_request(api, profile, ip, *, interface=None):
    authority = ip + ':51820'
    conf = profile(ip)
    assert api('wireguard', {'config': conf}) == {'endpoint': authority}
    encoded = base64.urlsafe_b64encode(conf.encode()).decode().rstrip('=')
    uri = 'wireguard://' + authority + '/' + encoded
    settings = {'mode': 'tun', 'ipv6': True}
    if interface:
        settings['interface'] = interface
    return {'uri': uri, 'settings': settings}


def connect(api, profile, ip, *, interface=None):
    request = wireguard_request(api, profile, ip, interface=interface)
    active = hashlib.sha256(request['uri'].encode()).hexdigest()[:16]
    status = api('connect', request)
    assert status['activeProfile'] == active and status['state'] == 'running'


def journal_snapshot(paths):
    # Detect even a rewrite with identical contents, ignoring read access time.
    result = {}
    for path in paths:
        info = path.stat()
        result[path] = (info.st_ino, info.st_ctime_ns, hashlib.sha256(path.read_bytes()).digest())
    return result


def verify_guard(vm, api, state, *, connected=False):
    def snapshot():
        guard = journal_snapshot(GUARD_RUNTIME.glob('net-*.json'))
        tun = journal_snapshot(vm.RUNTIME.glob('net-*/journal.json'))
        assert len(guard) == int(state != 'absent')
        assert vm.TUN.exists() == connected and len(tun) == int(connected)
        # Keep handles, omit traffic counters. Include the foreign table and
        # catch unexpected table creation even before the first enable.
        rules = vm.run('nft', '-jans', 'list', 'ruleset')
        return vm.invocation(), guard, tun, rules, vm.snapshot()

    before = snapshot()
    observed = api('guard/verify')
    assert snapshot() == before, f'Guard verification changed guest state ({state})'
    # The packaged systemd service must be able to read nft itself. A root
    # CLI status check alone would miss a sandbox or capability regression.
    expected = 'unconfirmed' if state == 'absent' else 'match'
    if observed == {'state': state, 'filter': 'unavailable'}:
        raise AssertionError(f'Service could not inspect the guard filter ({state})')
    assert observed == {'state': state, 'filter': expected}, f'Expected guard {state}/{expected}'


def refuse_uninstall(vm, ready):
    before = journal_snapshot([vm.BASE / 'velum_guard.py', vm.UNIT, vm.POLICY, *GUARD_RUNTIME.glob('net-*.json')])
    service = vm.invocation()
    refused = subprocess.run([vm.BASE / 'uninstall-service.sh'], capture_output=True, text=True, timeout=30)
    assert refused.returncode != 0 and 'Kill Switch' in refused.stderr, refused
    assert journal_snapshot(before) == before and vm.invocation() == service and ready()


def peer_reply_address(vm, ip):
    # The wildcard WireGuard socket on a multihomed peer otherwise replies
    # from its first IPv4 address, even for handshakes sent to the second.
    assert ip in ENDPOINTS
    vm.run('ip', '-n', PEER, 'route', 'replace', '198.18.0.1/32', 'dev', 'peer0', 'src', ip)
    route = vm.run('ip', '-n', PEER, 'route', 'get', '198.18.0.1').split()
    assert route[route.index('src') + 1] == ip


def transport_counts(objects):
    counters = {'before_guard': [], 'after_guard': []}
    for item in objects:
        if 'rule' not in item:
            continue
        rule = item['rule']
        values = counters[rule['chain']]
        # Refuse to swap the approved and unapproved observations.
        expression = rule['expr']
        assert expression[-3]['match']['right'] == ENDPOINTS[len(values)]
        packets = expression[-1]['counter']['packets']
        assert type(packets) is int and packets >= 0
        values.append(packets)
    assert all(len(values) == 2 for values in counters.values())
    return counters['before_guard'], counters['after_guard']


def test_unapproved_reply(vm, api, ready, request):
    # Count the actual transport on either side of the priority-10 lock.
    # No accept/drop rule. This is a private table inside the offline guest.
    wrong, approved = ENDPOINTS
    peer_reply_address(vm, wrong)
    name = 'velum_qa_' + secrets.token_hex(8)
    commands = [f'create table inet {name}']
    chains = [('before_guard', 0), ('after_guard', 20)]
    for chain, priority in chains:
        commands.append(f'add chain inet {name} {chain} {{ type filter hook output priority {priority}; }}')
        for address in ENDPOINTS:
            commands.append(f'add rule inet {name} {chain} oifname "{UPLINK}" meta skuid 0 '
                            f'ip daddr {address} udp dport 51820 counter')
    subprocess.run(['nft', '-f', '-'], input='\n'.join(commands) + '\n', text=True, check=True)

    def counts():
        objects = json.loads(vm.run('nft', '-jan', 'list', 'table', 'inet', name))['nftables']
        return transport_counts(objects)

    try:
        assert counts() == ([0, 0], [0, 0])
        assert api('connect', request)['state'] == 'running'
        verify_guard(vm, api, 'selected', connected=True)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
            def observed():
                client.sendto(b'/guard-test', ('10.77.0.1', 8081))
                before, after = counts()
                assert after[0] == 0, 'WireGuard followed an unapproved reply address outside the lock'
                return before[0] > 0 and after[1] > 0

            vm.wait(observed)
        assert api('disconnect', {})['state'] == 'disconnected'
        vm.wait(ready)
        before, after = counts()
        assert before[0] > 0 and after[0] == 0 and before[1] >= after[1] > 0
        verify_guard(vm, api, 'stale')
    finally:
        vm.run('nft', 'delete', 'table', 'inet', name)
        peer_reply_address(vm, approved)


def test_managed(vm, api, ready, profile, authorize=None):
    helper = vm.BASE / 'velum_guard.py'

    def installed(*args):
        return json.loads(vm.run(helper, *args))

    ip = ENDPOINTS[1]
    request = wireguard_request(api, profile, ip, interface=UPLINK)
    plan = api('guard/plan', {'uri': request['uri'], 'settings': {'mode': 'tun', 'interface': UPLINK}})
    assert (plan['interface'], plan['protocol'], plan['endpoint'], plan['port']) == (UPLINK, 'udp', ip, 51820)
    assert len(bytes.fromhex(plan['profile'])) == 32
    enable = ['enable', '--confirm-network-lock', '--profile', plan['profile'], '--interface', UPLINK,
              '--endpoint', ip, '--protocol', 'udp', '--port', '51820']
    if authorize:
        assert authorize(enable, inactive=True) == 127
        assert installed('status')['state'] == 'disabled' and ready()
        authorize(enable)
        state = installed('status')
    else:
        state = installed(*enable)
    assert state['state'] == 'locked' and not state['tunPresent']
    assert state['managed'] and api('guard')['generation'] == state['generation']
    blocked(ENDPOINTS[0])
    test_unapproved_reply(vm, api, ready, request)
    for attempt in range(2):
        assert api('connect', request)['state'] == 'running'
        verify_guard(vm, api, 'selected', connected=True)
        assert installed('status')['tunPresent']
        tunnel_proof()
        blocked(ENDPOINTS[0])
        if attempt == 0:
            previous = vm.invocation()
            vm.kill_cgroup()
            vm.wait(lambda: not vm.TUN.exists())
            blocked(ENDPOINTS[0])
            vm.wait(lambda: vm.invocation() != previous and ready())
            blocked(ENDPOINTS[0])
    assert api('disconnect', {})['state'] == 'disconnected'
    vm.wait(ready)
    blocked(ENDPOINTS[0])
    refuse_uninstall(vm, ready)
    blocked(ENDPOINTS[0])
    generation = api('guard')['generation']
    assert generation != state['generation'] and generation == installed('status')['generation']
    if authorize:
        authorize(['disable', '--confirm-unlock', '--generation', generation])
    else:
        installed('disable', '--confirm-unlock', '--generation', generation)
    assert installed('status')['state'] == 'disabled'
    verify_guard(vm, api, 'absent')
    vm.run(vm.BASE / 'uninstall-service.sh')
    assert not any(path.exists() for path in (vm.BASE, vm.CONFIG, vm.UNIT, vm.POLICY))


def test_guard(vm, bundle):
    vm.require_disposable_vm()
    assert Path(__file__).resolve().parent == ROOT and (bundle / 'bin/xray').is_file()
    setup(vm)
    api, guard, ready = install_service(vm, bundle)
    polkit = ROOT / 'polkit-qa.py'
    authorize = runpy.run_path(str(polkit))['guard_client'](vm, bundle) if polkit.is_file() else None

    def foreign():
        return vm.run('nft', '-jan', 'list', 'table', 'inet', 'other_vpn')

    results = []
    with contextlib.ExitStack() as stack:
        profile = wg_peer(bundle / 'bin/sing-box', stack, vm.wait)
        proof(ENDPOINTS[0], ENDPOINTS[0])
        proof('fd00:18::2', 'fd00:18::2')
        baseline, nft = vm.snapshot(), foreign()
        verify_guard(vm, api, 'absent')
        for ip in ENDPOINTS:
            peer_reply_address(vm, ip)
            cmd = ['enable', '--confirm-network-lock'] if ip == ENDPOINTS[0] else ['set-endpoint']
            state = guard(*cmd, '--interface', UPLINK, '--protocol', 'udp', '--endpoint', ip, '--port', '51820')
            assert state['state'] == 'locked' and state['endpoint'] == ip and not state['tunPresent']
            retired = ENDPOINTS[0] if ip != ENDPOINTS[0] else None
            blocked(retired)
            verify_guard(vm, api, 'pinned')
            connect(api, profile, ip)
            verify_guard(vm, api, 'pinned', connected=True)
            assert guard('allow-tun')['tunPresent']
            verify_guard(vm, api, 'selected', connected=True)
            tunnel_proof()
            blocked(retired)
            results.append('wireguard-' + cmd[0] + '-http-udp-ipv4-ipv6-dns')
            if ip == ENDPOINTS[0]:
                previous = vm.invocation()
                vm.kill_cgroup()
                vm.wait(lambda: not vm.TUN.exists())
                blocked()
                vm.wait(lambda: vm.invocation() != previous and ready())
                verify_guard(vm, api, 'stale')
                assert guard('recover')['state'] == 'locked'
                verify_guard(vm, api, 'stale')
                blocked()
                results.append('lock-survived-cgroup-sigkill-and-restart')
            else:
                assert api('disconnect', {})['state'] == 'disconnected'
                vm.wait(ready)
                verify_guard(vm, api, 'stale')
                results.append('systemd-guard-verify-read-only-across-sessions')
                refuse_uninstall(vm, ready)
                verify_guard(vm, api, 'stale')
                blocked()
            assert vm.snapshot() == baseline and foreign() == nft
        assert guard('disable')['state'] == 'disabled'
        assert guard('status')['state'] == 'disabled'
        test_managed(vm, api, ready, profile, authorize)
        results.append('managed-wireguard-unapproved-reply-blocked')
        results.append('managed-wireguard-sigkill-restart-reconnect-http-udp-ipv4-ipv6-dns')
        proof(ENDPOINTS[0], ENDPOINTS[0])
        proof('fd00:18::2', 'fd00:18::2')
        assert vm.snapshot() == baseline and foreign() == nft
        results.append('uninstall-refused-until-explicit-unlock-and-foreign-resources')
    if authorize:
        results.append('inactive-denied-active-enable-unlock')
        return dict(mode='guard-polkit', passed=results, xray=True, pkexec='real', agent='text',
                    controller='LinuxServiceController', action='app.velum.guard.control',
                    deniedExit=127, session='local-active')
    return {'mode': 'guard-package', 'passed': results, 'xray': True}


if __name__ == '__main__' and sys.argv[1:] == ['--peer']:
    exchange()
