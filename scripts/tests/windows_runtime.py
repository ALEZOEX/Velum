#!/usr/bin/env python3
"""Windows runtime probes for a clean, disposable GitHub-hosted VM only."""
import argparse
from contextlib import contextmanager, ExitStack
import ctypes
import hashlib
import http.client
import http.server
import importlib.util
import ipaddress
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import zipfile

LOOPBACK = '127.0.0.1'
API_PORT = 27841
ADAPTER = 'Velum-CI'
SUBNET = ipaddress.ip_network('192.0.2.0/30')
LOCAL, PEER = map(str, SUBNET.hosts())
SUBNET6 = ipaddress.ip_network('2001:db8:19::/126')
LOCAL6, PEER6 = str(SUBNET6[1]), str(SUBNET6[2])
TEST_PORT = 18080


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def powershell(script):
    command = "$ErrorActionPreference='Stop'; $WarningPreference='SilentlyContinue'; " + script
    result = subprocess.check_output(
        ['pwsh', '-NoLogo', '-NoProfile', '-NonInteractive', '-Command', command],
        encoding='utf-8-sig', timeout=30)
    return json.loads(result)


def check_vm(from_package=False):
    expected = {'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted',
                'RUNNER_OS': 'Windows', 'RUNNER_ARCH': 'X64', 'GITHUB_EVENT_NAME': 'push',
                'GITHUB_REF': 'refs/heads/main', 'GITHUB_WORKFLOW': 'Build' if from_package else 'Windows runtime'}
    require(sys.platform == 'win32' and all(os.getenv(k) == v for k, v in expected.items()),
            'Refusing to run outside the Windows integration workflow')
    require(ctypes.windll.shell32.IsUserAnAdmin(), 'This disposable VM must be elevated')
    clean = powershell("""
        $model = (Get-CimInstance Win32_ComputerSystem).Model
        $service = Get-Service Velum -ErrorAction SilentlyContinue
        $existing = Get-Process velumd,sing-box,xray -ErrorAction SilentlyContinue
        $adapters = Get-NetAdapter -IncludeHidden | Where-Object {
          $_.Name -in @('Velum', 'Velum-CI') -or $_.InterfaceDescription -match 'Wintun'
        }
        ($model -match 'Virtual Machine|VMware|VirtualBox|KVM|QEMU|Virtual Platform|HVM domU' -and
          !$service -and !$existing -and !$adapters) | ConvertTo-Json
    """)
    require(clean, 'Refusing an unrecognized VM or pre-existing service, engine or adapter')


def snapshot(adapter=ADAPTER):
    require(adapter in ('Velum-CI', 'Velum'), 'Unexpected test adapter')
    # Compare stable fields. DHCP lifetimes and counters change between reads.
    return powershell("""
        @{
          routes = @(Get-NetRoute -PolicyStore ActiveStore | ForEach-Object {
            "$($_.InterfaceIndex)|$($_.DestinationPrefix)|$($_.NextHop)|$($_.RouteMetric)|$($_.InterfaceMetric)"
          } | Sort-Object)
          dns = @(Get-DnsClientServerAddress | ForEach-Object {
            "$($_.InterfaceIndex)|$([int]$_.AddressFamily)|$($_.ServerAddresses -join ',')"
          } | Sort-Object)
          adapter = @(Get-NetAdapter -IncludeHidden | Where-Object Name -eq '__TEST_ADAPTER__' |
            ForEach-Object { [int]$_.ifIndex })
          source = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
            $_.IPAddress -eq '192.0.2.1' -and $_.PrefixLength -eq 30 -and $_.AddressState -eq 'Preferred'
          } | ForEach-Object { [int]$_.InterfaceIndex })
          source6 = @(Get-NetIPAddress -AddressFamily IPv6 | Where-Object {
            $_.IPAddress -eq '2001:db8:19::1' -and $_.PrefixLength -eq 126 -and $_.AddressState -eq 'Preferred'
          } | ForEach-Object { [int]$_.InterfaceIndex })
        } | ConvertTo-Json -Compress
    """.replace('__TEST_ADAPTER__', adapter))


def check_baseline(state):
    require(state['dns'] and state['routes'] and not state['adapter'] and not state['source'],
            'Incomplete baseline or existing test adapter')
    prefixes = [ipaddress.ip_network(row.split('|')[1]) for row in state['routes']]
    require(ipaddress.ip_network('0.0.0.0/0') in prefixes, 'No IPv4 default route')
    require(not any(p.overlaps(SUBNET) for p in prefixes if p.version == 4 and p.prefixlen),
            'An existing route overlaps the synthetic subnet')


class RoutePending(RuntimeError):
    """The new adapter is still acquiring its local network settings."""


def is_builtin_dns6(value):
    """Accept the Windows site-local defaults only, in their original order."""
    if not value:
        return True
    try:
        addresses = [ipaddress.IPv6Address(s) for s in value.split(',')]
    except ValueError:
        return False
    if len(addresses) != 3:
        return False
    scope = addresses[0].scope_id
    if scope is not None and not (scope.isascii() and scope.isdigit() and
                                  len(scope) <= 10 and int(scope) <= 0xffffffff):
        return False
    return all(a.scope_id == scope and a.packed == ipaddress.IPv6Address(f'fec0:0:0:ffff::{n}').packed
               for n, a in enumerate(addresses, 1))


def check_active(before, active, *, dual=False):
    require(len(active['adapter']) == 1 and active['source'] == active['adapter'],
            'Missing or ambiguous Wintun address')
    index = active['adapter'][0]
    require(index > 0, 'Invalid Wintun interface index')
    prefix = f'{index}|'
    for field in ('routes', 'dns'):
        require([r for r in active[field] if not r.startswith(prefix)] == before[field],
                f'Existing {field} changed during Wintun test')
    # Windows may report its built-in IPv6 defaults even with no configured servers.
    ipv4 = f'{index}|2|'
    require(all(row == ipv4 for row in active['dns'] if row.startswith(ipv4)),
            'Unexpected Wintun IPv4 DNS servers')
    if dual:
        # Get-DnsClientServerAddress can render site-local IPv6 addresses
        # with or without a numeric zone. A real resolver is never allowed.
        ipv6 = f'{index}|23|'
        own = [r for r in active['dns'] if r.startswith(prefix)]
        rows6 = [r[len(ipv6):] for r in own if r.startswith(ipv6)]
        require(len(rows6) <= 1 and own.count(ipv4) <= 1 and len(own) == own.count(ipv4) + len(rows6)
                and all(is_builtin_dns6(value) for value in rows6),
                f'Unexpected Wintun DNS servers (test adapter only, {len(own)} rows, '
                f'IPv6 server counts: {[len(v.split(",")) if v else 0 for v in rows6]})')
        require(not active['source6'] or active['source6'] == [index], 'Ambiguous Wintun IPv6 address')
    routes = [r.split('|') for r in active['routes'] if r.startswith(prefix)]
    for row in routes:
        network = ipaddress.ip_network(row[1])
        if network.is_link_local or network.is_multicast or str(network) == '255.255.255.255/32':
            continue
        ipv4_route = row[1] in (str(SUBNET), f'{LOCAL}/32', '192.0.2.3/32') and row[2] == '0.0.0.0'
        ipv6_route = row[1] in (str(SUBNET6), f'{LOCAL6}/128') and row[2] == '::'
        require(ipv4_route or (dual and ipv6_route), 'Wintun added an unexpected route')
    if not any(r[1:3] == [str(SUBNET), '0.0.0.0'] for r in routes):
        raise RoutePending('Missing on-link route')
    if dual and not any(r[1:3] == [str(SUBNET6), '::'] for r in routes):
        raise RoutePending('Missing on-link IPv6 route')
    if dual and (not active['source6'] or not any(r.startswith(f'{index}|23|') for r in active['dns'])):
        raise RoutePending('Missing preferred Wintun IPv6 address or DNS snapshot')
    return index


def wait_for_adapter(child, before, *, dual=False):
    # Routes and DNS are sampled before addresses. A single snapshot can
    # observe the address before the connected route or IPv4 DNS row.
    deadline = time.monotonic() + 50
    reason = 'Wintun did not become ready'
    existing = {row.partition('|')[0] for row in before['dns']}
    while True:
        require(child.poll() is None, 'Wintun core exited before readiness')
        active = snapshot()
        if active['source'] and active['adapter']:
            try:
                index = check_active(before, active, dual=dual)
                if f'{index}|2|' in active['dns']:
                    return index
                reason = 'Missing Wintun IPv4 DNS snapshot'
            except RoutePending as error:
                reason = str(error)
        else:
            # DNS may already include the new adapter before we know its index.
            if len(active['adapter']) == 1:
                prefix = f"{active['adapter'][0]}|"
                foreign = [row for row in active['dns'] if not row.startswith(prefix)]
            else:
                foreign = [row for row in active['dns'] if row.partition('|')[0] in existing]
            require(foreign == before['dns'], 'Existing dns changed during Wintun test')
        require(time.monotonic() < deadline, reason)
        time.sleep(0.5)


@contextmanager
def process(args, directory, *, quiet=False, config=None):
    # A private process group lets CTRL_BREAK reach exactly this console child.
    kernel = ctypes.windll.kernel32
    if not kernel.GetConsoleCP():
        require(kernel.AllocConsole(), 'Cannot allocate a console for targeted CTRL_BREAK')
    output = subprocess.DEVNULL if quiet else None
    child = subprocess.Popen(args, cwd=directory, creationflags=subprocess.CREATE_NEW_PROCESS_GROUP,
                             stdout=output, stderr=output,
                             stdin=subprocess.PIPE if config is not None else None,
                             env={**os.environ, 'TEMP': str(directory), 'TMP': str(directory)})
    try:
        if config is not None:
            with child.stdin:
                child.stdin.write(json.dumps(config).encode('ascii'))
        yield child
    finally:
        if child.poll() is None:
            try:
                child.send_signal(signal.CTRL_BREAK_EVENT)
                require(child.wait(timeout=15) == 0, 'Nonzero exit on graceful shutdown')
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=10)


@contextmanager
def fixture(verify_peer=None, *, socks_nonce=None, tunnel_port=TEST_PORT, route_probe=False):
    # Respond locally to the test's HTTP CONNECT. Never dial the requested host.
    nonce = secrets.token_hex(16).encode('ascii')

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        tunnel = False

        def log_message(self, *args):
            pass

        def do_CONNECT(self):
            if verify_peer or tunnel_port is None or self.path != f'{LOOPBACK}:{tunnel_port}':
                self.send_error(403)
                return
            self.tunnel = True
            self.send_response(200, 'Connection Established')
            self.end_headers()

        def do_GET(self):
            expected = '/xhttp' if verify_peer else ('/proxy' if self.tunnel else '/wintun')
            if route_probe:
                if self.tunnel != (tunnel_port is not None):
                    self.send_error(403)
                    return
                expected = '/route'
            body = nonce
            if self.tunnel and socks_nonce and self.path == '/socks5':
                body = socks_nonce
            elif self.path != expected:
                self.send_error(403)
                return
            if verify_peer:
                verify_peer(self.client_address[1], self.server.server_port)
            self.send_response(200)
            self.send_header('Content-Length', str(len(body)))
            self.send_header('Connection', 'keep-alive' if route_probe else 'close')
            self.end_headers()
            self.wfile.write(body)

    with http.server.ThreadingHTTPServer((LOOPBACK, 0), Handler) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield server.server_port, nonce
        finally:
            server.shutdown()
            worker.join(timeout=3)


def request_probe(client, path, nonce):
    try:
        client.request('GET', path)
        response = client.getresponse()
        require(response.status == 200 and response.read(128) == nonce, 'Unexpected fixture response')
    finally:
        client.close()


def tun_config(port):
    # Windows creates its connected route for /30 even when auto_route is off.
    return {
        'inbounds': [{'type': 'tun', 'tag': 'probe', 'interface_name': ADAPTER,
                      'address': [f'{LOCAL}/30'], 'mtu': 1500, 'stack': 'system',
                      'auto_route': False, 'strict_route': False}],
        'outbounds': [{'type': 'direct', 'tag': 'local'}],
        'route': {'rules': [
            {'inbound': ['probe'], 'network': 'tcp', 'port': TEST_PORT, 'action': 'route',
             'outbound': 'local', 'override_address': LOOPBACK, 'override_port': port},
            {'action': 'reject'},
        ]},
    }


def wintun_http(core, directory, before, checks):
    with fixture() as (port, nonce):
        config = directory / 'probe.json'
        config.write_text(json.dumps(tun_config(port)), encoding='utf-8')
        subprocess.run([core, 'check', '-c', config], cwd=directory, check=True, timeout=15)
        with process([core, 'run', '-c', config], directory) as child:
            index = wait_for_adapter(child, before)
            listeners = powershell(f"""
                ConvertTo-Json -InputObject @(Get-NetTCPConnection -State Listen |
                  Where-Object OwningProcess -eq {child.pid} | ForEach-Object {{ $_.LocalAddress }})
            """)
            require(listeners and set(listeners) == {LOCAL}, 'Unexpected Wintun forwarder listener')
            checks.append('isolated on-link route and listener, other routes and DNS unchanged')
            # Pin both the source and outbound interface. No fallback to a default route.
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as stream:
                stream.settimeout(8)
                stream.setsockopt(socket.IPPROTO_IP, 31, struct.pack('!I', index))  # IP_UNICAST_IF
                stream.bind((LOCAL, 0))
                stream.connect((PEER, TEST_PORT))
                client = http.client.HTTPConnection(PEER, TEST_PORT, timeout=8)
                client.sock = stream
                client.auto_open = False
                request_probe(client, '/wintun', nonce)
            checks.append('HTTP nonce through Wintun and sing-box to loopback')
            require(child.poll() is None, 'Wintun core stopped before teardown')
        require(child.returncode == 0, 'Wintun core did not exit cleanly')
        checks.append('clean Wintun core shutdown')


def datagram_config(port4, port6, dns_port):
    config = tun_config(port4)
    # gVisor retains the on-link destination for exact matching. No TCP listener.
    inbound, = config['inbounds']
    inbound.update(stack='gvisor', address=[f'{LOCAL}/30', f'{LOCAL6}/126'])
    peers = [f'{PEER}/32', f'{PEER6}/128']
    config['dns'] = {'servers': [{'type': 'udp', 'tag': 'fixture', 'server': LOOPBACK,
                                  'server_port': dns_port}], 'final': 'fixture', 'disable_cache': True}
    config['route']['rules'] = [
        {'inbound': ['probe'], 'network': 'udp', 'ip_cidr': [peer], 'port': TEST_PORT,
         'action': 'route', 'outbound': 'local', 'override_address': LOOPBACK, 'override_port': port}
        for peer, port in zip(peers, (port4, port6))
    ] + [
        {'inbound': ['probe'], 'network': 'udp', 'ip_cidr': peers, 'port': 53, 'action': 'hijack-dns'},
        {'action': 'reject'},
    ]
    return config


def dns_packets(ipv6):
    # A unique .test question and a documentation address. Never call getaddrinfo.
    name = b'\x20' + secrets.token_hex(16).encode('ascii') + b'\x04test\x00'
    identifier = secrets.token_bytes(2)
    kind = struct.pack('!HH', 28 if ipv6 else 1, 1)
    question = name + kind
    query = identifier + struct.pack('!5H', 0x0100, 1, 0, 0, 0) + question
    address = ipaddress.ip_address(PEER6 if ipv6 else PEER).packed
    answer = kind + struct.pack('!IH', 60, len(address)) + address
    header = identifier + struct.pack('!5H', 0x8180, 1, 1, 0, 0)
    # The DNS router can unpack and repack the answer without name compression.
    return query, (header + question + b'\xc0\x0c' + answer, header + question + name + answer)


def datagram_exchange(client, server, *, ipv6, dns):
    if dns:
        query, answers = dns_packets(ipv6)
    else:
        query, answers = secrets.token_bytes(32), (secrets.token_bytes(32),)
    client.send(query)
    packet, source = server.recvfrom(2048)
    require(source[0] == LOOPBACK, 'Non-loopback datagram source')
    if dns:
        # sing-box allocates an upstream transaction ID and restores the original on return.
        require(packet[2:] == query[2:], 'Unexpected DNS question')
        response = packet[:2] + answers[0][2:]
    else:
        require(packet == query, 'Unexpected UDP challenge')
        response = answers[0]
    server.sendto(response, source)
    require(client.recv(2048) in answers, 'Unexpected datagram response')


def wintun_datagrams(core, directory, before, checks):
    with ExitStack() as stack:
        servers = [stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM)) for _ in range(3)]
        for server in servers:
            server.settimeout(8)
            server.bind((LOOPBACK, 0))
        config = directory / 'datagrams.json'
        settings = datagram_config(*(s.getsockname()[1] for s in servers))
        config.write_text(json.dumps(settings), encoding='utf-8')
        subprocess.run([core, 'check', '-c', config], cwd=directory, check=True, timeout=15)
        with process([core, 'run', '-c', config], directory) as child:
            index = wait_for_adapter(child, before, dual=True)
            for ipv6, local, peer, witness in [(False, LOCAL, PEER, servers[0]), (True, LOCAL6, PEER6, servers[1])]:
                family = socket.AF_INET6 if ipv6 else socket.AF_INET
                for dns, port, server in [(False, TEST_PORT, witness), (True, 53, servers[2])]:
                    with socket.socket(family, socket.SOCK_DGRAM) as client:
                        client.settimeout(8)
                        # Winsock IPV6_UNICAST_IF uses host order, IP_UNICAST_IF uses network order.
                        if ipv6:
                            client.setsockopt(socket.IPPROTO_IPV6, 31, struct.pack('=I', index))
                        else:
                            client.setsockopt(socket.IPPROTO_IP, 31, struct.pack('!I', index))
                        client.bind((local, 0))
                        client.connect((peer, port))
                        datagram_exchange(client, server, ipv6=ipv6, dns=dns)
                    checks.append(f'IPv{6 if ipv6 else 4} {"hijack-dns" if dns else "UDP"} through restarted Wintun')
            active = snapshot()
            require(check_active(before, active, dual=True) == index and f'{index}|2|' in active['dns']
                    and child.poll() is None, 'Wintun changed during datagram probes')
        require(child.returncode == 0, 'dual-stack Wintun core did not exit cleanly')
        checks.append('clean dual-stack Wintun core shutdown')


def wait_for_baseline(before):
    deadline = time.monotonic() + 45
    while snapshot() != before:
        require(time.monotonic() < deadline, 'Routes, DNS or adapter did not return to baseline')
        time.sleep(1)


def test_wintun(core, directory, before, checks):
    require(not before['source6'], 'Existing Wintun IPv6 test address')
    for row in before['routes']:
        route = ipaddress.ip_network(row.split('|')[1])
        require(not (route.version == 6 and route.prefixlen and route.overlaps(SUBNET6)),
                'An existing route overlaps the synthetic IPv6 subnet')
    wintun_http(core, directory, before, checks)
    wait_for_baseline(before)
    checks.append('routes, DNS and test adapter match baseline before Wintun restart')
    wintun_datagrams(core, directory, before, checks)


def api(token, endpoint, payload=None):
    client = http.client.HTTPConnection(LOOPBACK, API_PORT, timeout=15)
    try:
        client.request('GET' if payload is None else 'POST', '/v1/' + endpoint,
                       None if payload is None else json.dumps(payload),
                       {'Authorization': 'Bearer ' + token, 'Content-Type': 'application/json'})
        response = client.getresponse()
        result = json.loads(response.read())
        require(response.status == 200, f'{endpoint} failed with HTTP {response.status}')
        return result
    finally:
        client.close()


def xhttp_config(port, origin_port, identity):
    # Same VLESS transport as TestXrayBridgeHTTPAndCrashCleanup. Only the
    # fixture's specific TCP destination may reach the freedom outbound.
    return {
        'log': {'loglevel': 'warning'},
        'inbounds': [{
            'listen': LOOPBACK, 'port': port, 'protocol': 'vless',
            'settings': {'clients': [{'id': identity}], 'decryption': 'none'},
            'streamSettings': {'network': 'xhttp', 'security': 'none',
                               'xhttpSettings': {'path': '/test-xhttp', 'mode': 'auto'}},
        }],
        'outbounds': [{'protocol': 'blackhole', 'tag': 'deny'},
                      {'protocol': 'freedom', 'tag': 'origin', 'settings': {'finalRules': [
                          {'action': 'allow', 'network': 'tcp', 'ip': [LOOPBACK + '/32'], 'port': str(origin_port)},
                      ]}}],
        'routing': {'rules': [{'type': 'field', 'network': 'tcp', 'ip': [LOOPBACK + '/32'],
                               'port': str(origin_port), 'outboundTag': 'origin'}]},
    }


def verify_xhttp_peer(server, source, destination):
    pid = powershell(f"""
        (Get-NetTCPConnection -State Established -LocalAddress {LOOPBACK} -LocalPort {source} `
          -RemoteAddress {LOOPBACK} -RemotePort {destination}).OwningProcess | ConvertTo-Json
    """)
    require(pid == server.pid and server.poll() is None, 'HTTP origin was not reached by the XHTTP server')


@contextmanager
def proxy_target(xray, directory, socks_nonce=None):
    if not xray:
        with fixture(socks_nonce=socks_nonce) as (port, nonce):
            yield f'http://{LOOPBACK}:{port}', TEST_PORT, '/proxy', nonce
        return

    # Check the client end of the still-open connection before sending the
    # nonce. A direct connection bypassing the XHTTP server must not pass.
    def verify_peer(source, destination):
        verify_xhttp_peer(server, source, destination)

    with fixture(verify_peer) as (origin, nonce):
        with socket.socket() as available:
            available.bind((LOOPBACK, 0))
            port = available.getsockname()[1]
        identity = str(uuid.uuid4())
        config = directory / 'server.json'
        config.write_text(json.dumps(xhttp_config(port, origin, identity)), encoding='utf-8')
        subprocess.run([xray, 'run', '-test', '-config', config], cwd=directory, check=True, timeout=15)
        with process([xray, 'run', '-config', config], directory) as server:
            deadline = time.monotonic() + 20
            while True:
                require(server.poll() is None, 'XHTTP server exited before readiness')
                listeners = powershell(f"""
                    ConvertTo-Json -InputObject @(Get-NetTCPConnection -State Listen |
                      Where-Object OwningProcess -eq {server.pid} | ForEach-Object {{ "$($_.LocalAddress):$($_.LocalPort)" }})
                """)
                if listeners:
                    require(listeners == [f'{LOOPBACK}:{port}'], 'Unexpected XHTTP server listener')
                    break
                require(time.monotonic() < deadline, 'XHTTP server did not become ready')
            uri = f'vless://{identity}@{LOOPBACK}:{port}?type=xhttp&security=none&path=%2Ftest-xhttp&mode=auto'
            yield uri, origin, '/xhttp', nonce
            require(server.poll() is None, 'XHTTP server exited during test')


def check_engine_ports(children, port, xhttp):
    expected = {'sing-box.exe', 'xray.exe'} if xhttp else {'sing-box.exe'}
    require(len(children) == len(expected) and {c['name'] for c in children} == expected,
            'Missing or duplicate daemon child')
    ports = {}
    for child in children:
        require(child['addresses'] and set(child['addresses']) == {LOOPBACK}, 'Non-loopback engine listener')
        ports[child['name']] = set(child['ports'])
    core = ports['sing-box.exe']
    require(port in core, 'Missing mixed proxy listener')
    if xhttp:
        bridge = ports['xray.exe']
        require(len(core) == 2 and len(bridge) == 1 and core.isdisjoint(bridge),
                'Expected distinct mixed, Clash API and Xray bridge ports')


@contextmanager
def proxy_process(daemon, core, port, xray=None):
    records = powershell(f"""
        $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId={daemon.pid}" |
            Where-Object Name -in @('sing-box.exe','xray.exe'))
        $listeners = @(Get-NetTCPConnection -State Listen)
        ConvertTo-Json -Depth 4 -InputObject @(foreach ($child in $children) {{
            $owned = @($listeners | Where-Object OwningProcess -eq $child.ProcessId)
            @{{ name = $child.Name; path = $child.ExecutablePath; pid = $child.ProcessId;
               addresses = @($owned.LocalAddress); ports = @($owned.LocalPort) }}
        }})
    """)
    check_engine_ports(records, port, xray is not None)
    # Hold the exact process instances through the request and teardown.
    kernel = ctypes.windll.kernel32
    kernel.OpenProcess.restype = ctypes.c_void_p
    with ExitStack() as stack:
        handles = {}
        for record in records:
            name = record['name']
            require(Path(record['path']).samefile(core if name == 'sing-box.exe' else xray), 'Wrong engine process')
            handle = ctypes.c_void_p(kernel.OpenProcess(0x00100000, False, record['pid']))  # SYNCHRONIZE
            require(handle, f'Cannot observe {name}')
            stack.callback(kernel.CloseHandle, handle)
            handles[name] = handle

        def check_alive():
            for name, handle in handles.items():
                require(kernel.WaitForSingleObject(handle, 0) == 258, f'{name} already stopped')
            return next(child['pid'] for child in records if child['name'] == 'sing-box.exe')

        check_alive()
        yield check_alive
        for name, handle in handles.items():
            require(kernel.WaitForSingleObject(handle, 8000) == 0, f'{name} survived shutdown')


@contextmanager
def proxy_daemon(core, daemon, directory, *, quiet=False):
    token = secrets.token_hex(32)
    token_file = directory / 'token'
    token_file.write_text(token, encoding='ascii')
    with socket.socket() as available:
        available.bind((LOOPBACK, API_PORT))
    with process([daemon, '--core', core, '--token-file', token_file], directory, quiet=quiet) as owner:
        deadline = time.monotonic() + 20
        while True:
            require(owner.poll() is None, 'Daemon exited before readiness')
            try:
                initial = api(token, 'status')
                break
            except ConnectionRefusedError:
                require(time.monotonic() < deadline, 'Daemon API did not become ready')
                time.sleep(0.1)
        require(initial['state'] == 'disconnected' and not initial['tunAllowed'], 'Expected proxy-only daemon')
        yield token, owner, initial


def socks_probe(local_port, nonce):
    socks = wireguard_helper()
    with socket.create_connection((LOOPBACK, local_port), timeout=8) as stream:
        socks.socks_request(stream, 1, socks.socks_address(LOOPBACK, TEST_PORT))
        client = http.client.HTTPConnection(LOOPBACK, TEST_PORT, timeout=8)
        client.sock = stream
        client.auto_open = False
        request_probe(client, '/socks5', nonce)


def check_disconnected(token, local_port):
    status = api(token, 'status')
    require(status['state'] == 'disconnected' and status['engineState'] == 'stopped'
            and status['activeProfile'] == '' and not status['tunAllowed'], 'Stale proxy state after disconnect')
    try:
        with socket.create_connection((LOOPBACK, local_port), timeout=3):
            raise RuntimeError('Mixed proxy still accepting connections after disconnect')
    except ConnectionRefusedError:
        pass


def test_proxy(core, daemon, directory, checks, xray=None):
    socks_nonce = None if xray else secrets.token_hex(16).encode('ascii')
    with proxy_target(xray, directory, socks_nonce) as target, proxy_daemon(core, daemon, directory) as session:
        token, owner, initial = session
        uri, destination, path, nonce = target
        if xray:
            require(initial['xrayAvailable'], 'Packaged Xray was not discovered')
        for crash in (False, True):
            with socket.socket() as available:
                available.bind((LOOPBACK, 0))
                local_port = available.getsockname()[1]
            status = api(token, 'connect', {
                'uri': uri,
                'settings': {'mode': 'proxy', 'proxyPort': local_port, 'dns': 'https://127.0.0.1/dns-query'},
            })
            require(status['state'] == 'running' and status['mode'] == 'proxy', 'Proxy not running')
            if xray:
                require(status['engine'] == 'sing-box+xray' and
                        status['activeProfile'] == hashlib.sha256(uri.encode()).hexdigest()[:16],
                        'Unexpected XHTTP engine or profile')
            with proxy_process(owner, core, local_port, xray) as check_alive:
                client = http.client.HTTPConnection(LOOPBACK, local_port, timeout=40 if xray else 8)
                client.set_tunnel(LOOPBACK, destination)
                request_probe(client, path, nonce)
                if socks_nonce:
                    socks_probe(local_port, socks_nonce)
                check_alive()
                require(owner.poll() is None, 'Daemon already exited')
                if crash:
                    owner.kill()
                    owner.wait(timeout=10)
                else:
                    require(api(token, 'disconnect', {})['state'] == 'disconnected', 'Disconnect failed')
            if xray:
                checks.append('distinct proxy, Clash and Xray ports; HTTP nonce via local VLESS/XHTTP pair')
            elif not crash:
                check_disconnected(token, local_port)
                checks.append('stopped engine, cleared profile and closed mixed listener after disconnect')
            children = 'sing-box + Xray' if xray else 'HTTP CONNECT and SOCKS5 nonces via mixed proxy'
            checks.append(children + ' and ' + ('job cleanup after daemon kill' if crash else 'normal disconnect'))
            if not crash and not xray:
                test_proxy_rules(core, token, owner, checks)


def test_proxy_rules(core, token, owner, checks):
    # Both rules match the same loopback destination. Only their order changes.
    # The proxy answers CONNECT itself, so the two paths have independent nonces.
    with fixture(route_probe=True, tunnel_port=None) as (origin, direct), \
            fixture(route_probe=True, tunnel_port=origin) as (peer, proxied):
        uri = f'http://{LOOPBACK}:{peer}'
        by_port = dict(type='port', value=str(origin), action='proxy')
        by_ip = dict(type='ip', value=LOOPBACK, action='direct')
        for rules, nonce in (([by_port, by_ip], proxied), ([by_ip, by_port], direct)):
            with socket.socket() as available:
                available.bind((LOOPBACK, 0))
                local_port = available.getsockname()[1]
            status = api(token, 'connect', {
                'uri': uri,
                'settings': {'mode': 'proxy', 'proxyPort': local_port, 'dns': 'https://127.0.0.1/dns-query',
                             'routeMode': 'rules', 'rules': rules},
            })
            require(status['state'] == 'running' and status['mode'] == 'proxy' and not status['tunAllowed']
                    and status['activeProfile'] == hashlib.sha256(uri.encode()).hexdigest()[:16],
                    'Unexpected routing profile or mode')
            with proxy_process(owner, core, local_port) as check_alive:
                first = rules[0]
                client = http.client.HTTPConnection(LOOPBACK, local_port, timeout=8)
                try:
                    client.set_tunnel(LOOPBACK, origin)
                    client.request('GET', '/route')
                    response = client.getresponse()
                    require(response.status == 200 and response.read(128) == nonce, 'Wrong routing peer')
                    # Check the tracker while the HTTP/1.1 connection is still open.
                    expected = dict(kind=first['type'], action=first['action'], count=1)
                    require(api(token, 'routes') == {'entries': [expected]}, 'Unexpected live route')
                finally:
                    client.close()
                check_alive()
                require(api(token, 'disconnect', {})['state'] == 'disconnected', 'Disconnect failed')
            check_disconnected(token, local_port)
            checks.append(f"first matching {first['type']} rule: {first['action']} nonce and live route")


def wireguard_address(wg, before):
    addresses = powershell("""
        ConvertTo-Json -InputObject @(Get-NetIPAddress -AddressFamily IPv4 -PolicyStore ActiveStore |
          ForEach-Object {
            @{ ip = $_.IPAddress; index = [int]$_.InterfaceIndex; bits = [int]$_.PrefixLength;
               state = [string]$_.AddressState; type = [string]$_.Type; skip = $_.SkipAsSource }
          })
    """)
    return wg.local_address(addresses, before['routes'])


def wait_wireguard_peer(lab):
    deadline = time.monotonic() + 20
    while True:
        require(lab.server.poll() is None, 'WireGuard peer exited before readiness')
        ports = powershell(f"""
            ConvertTo-Json -InputObject @(Get-NetUDPEndpoint |
              Where-Object OwningProcess -eq {lab.server.pid} |
              ForEach-Object {{ [int]$_.LocalPort }})
        """)
        if ports:
            require(set(ports) == {lab.server_port}, 'Unexpected WireGuard peer listener')
            return
        require(time.monotonic() < deadline, 'WireGuard peer did not become ready')
        time.sleep(0.1)


def wireguard_helper():
    # -I excludes the source directory from sys.path. Load only this sibling.
    spec = importlib.util.spec_from_file_location('wireguard_runtime', Path(__file__).with_name('wireguard_runtime.py'))
    wg = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(wg)
    return wg


def test_wireguard(core, daemon, directory, before, checks):
    wg = wireguard_helper()
    sessions = []
    with proxy_daemon(core, daemon, directory, quiet=True) as (token, owner, _):
        for shutdown in ('disconnect', 'kill'):
            local = wireguard_address(wg, before)
            with wg.fixture(core, directory, local) as lab:
                wait_wireguard_peer(lab)
                require(api(token, 'wireguard', {'config': lab.config}) == {'endpoint': lab.authority},
                        'WireGuard import returned an unexpected endpoint')
                with socket.socket() as available:
                    available.bind((LOOPBACK, 0))
                    port = available.getsockname()[1]
                status = api(token, 'connect', {
                    'uri': lab.uri, 'settings': {'mode': 'proxy', 'proxyPort': port},
                })
                require(status['state'] == 'running' and status['mode'] == 'proxy' and not status['tunAllowed']
                        and status['proxy'] == f'{LOOPBACK}:{port}' and status['engine'] == 'sing-box'
                        and status['activeProfile'] == hashlib.sha256(lab.uri.encode()).hexdigest()[:16],
                        'Unexpected WireGuard engine, mode or profile')
                core_dirs = list(directory.glob('velum-core-*'))
                require(len(core_dirs) == 1 and not any((core_dirs[0] / name).exists()
                        for name in ('candidate.json', 'config.json')),
                        'Expected WireGuard startup files to be gone after readiness')
                with proxy_process(owner, core, port) as check_alive:
                    require(snapshot() == before and wireguard_address(wg, before) == local,
                            'Network settings changed before WireGuard traffic')
                    traffic = lab.probe(port, recover_udp=shutdown == 'kill')
                    require(traffic == ['http4', 'udp4', 'http6', 'udp6'], 'Incomplete WireGuard traffic test')
                    require(lab.udp_recovery == (['udp4', 'udp6'] if shutdown == 'kill' else []),
                            'Incomplete WireGuard UDP recovery test')
                    client_port = lab.front.getpeername()[1]
                    pids = powershell(f"""
                        ConvertTo-Json -InputObject @(Get-NetUDPEndpoint -LocalPort {client_port} |
                          ForEach-Object {{ [int]$_.OwningProcess }})
                    """)
                    require(set(pids) == {check_alive()} and lab.server.poll() is None,
                            'WireGuard packets did not come from the packaged child')
                    require(snapshot() == before, 'Routes, DNS or adapter changed during WireGuard traffic')
                    require(owner.poll() is None, 'Daemon exited before WireGuard teardown')
                    if shutdown == 'kill':
                        owner.kill()
                        require(owner.wait(timeout=10) != 0, 'Expected forced daemon exit')
                    else:
                        require(api(token, 'disconnect', {})['state'] == 'disconnected', 'Disconnect failed')
            # The pinned handle proves the original child exited. Also reject
            # a replacement spawned between listener discovery and teardown.
            children = powershell(f"""
                ConvertTo-Json -InputObject @(Get-CimInstance Win32_Process -Filter "ParentProcessId={owner.pid}" |
                  ForEach-Object {{ [int]$_.ProcessId }})
            """)
            require(children == [], 'Daemon child survived WireGuard shutdown')
            require(snapshot() == before, 'Routes, DNS or adapter changed after WireGuard shutdown')
            sessions.append({'shutdown': shutdown, 'traffic': traffic, 'child_stopped': True,
                             'udp_recovery': lab.udp_recovery,
                             'outer_sent': lab.sent, 'outer_received': lab.received})
            if shutdown == 'kill':
                checks.append('WireGuard UDP nonces recovered after local packet loss on both SOCKS5 associations')
            checks.append(f'WireGuard proxy-only HTTP and UDP nonces via SOCKS5 IPv4/IPv6, child exited on {shutdown}')
    return sessions


def stage_packaged_engines(temp, include_xray=False):
    archive = temp / 'velum-package/velum-windows-x64.zip'
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    checksum = archive.with_suffix('.zip.sha256').read_text(encoding='ascii').split()
    require(checksum == [digest, archive.name], 'Unexpected Windows ZIP checksum or filename')
    # Never extract arbitrary paths, GUI code or DLLs into the test directory.
    destination = temp / 'velum-windows-runtime'
    with zipfile.ZipFile(archive) as package:
        members = ('bin/velumd.exe', 'bin/sing-box.exe')
        if include_xray:
            members += ('bin/xray.exe',)
        for name in members:
            require(package.namelist().count(name) == 1, 'Missing or duplicate packaged executable')
        destination.mkdir()
        for name in members:
            with (destination / Path(name).name).open('xb') as output:
                output.write(package.read(name))
    return digest


def run(case, from_package=False):
    require(case in ('proxy', 'wintun') or (case in ('xhttp', 'wireguard') and from_package),
            'XHTTP and WireGuard require the packaged Windows executables')
    if case == 'wireguard':
        require(os.getenv('GITHUB_JOB') == 'windows-package-runtime', 'Expected the Windows ZIP runtime job')
    check_vm(from_package)
    temp = Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    core = temp / 'velum-windows-runtime/sing-box.exe'
    daemon = core.with_name('velumd.exe')
    xray = core.with_name('xray.exe') if case == 'xhttp' else None
    checks = []
    evidence = {'case': case, 'checks': checks, 'passed': False, 'commit': os.environ['GITHUB_SHA']}
    try:
        if from_package:
            evidence['archive_sha256'] = stage_packaged_engines(temp, include_xray=xray is not None)
        version = subprocess.check_output([core, 'version', '--name'], text=True, timeout=10)
        require(version.strip() == '1.12.12', 'Unexpected sing-box version')
        if xray:
            version = subprocess.check_output([xray, 'version'], timeout=10)
            require(version.startswith(b'Xray 26.10.31 '), 'Unexpected packaged Xray version')
        evidence['sha256'] = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in (core, daemon, xray) if p}
        before = snapshot()
        check_baseline(before)
        try:
            with tempfile.TemporaryDirectory(dir=temp) as private:
                if case in ('proxy', 'xhttp'):
                    test_proxy(core, daemon, Path(private), checks, xray)
                elif case == 'wireguard':
                    evidence['sessions'] = test_wireguard(core, daemon, Path(private), before, checks)
                else:
                    test_wintun(core, Path(private), before, checks)
        finally:
            wait_for_baseline(before)
            checks.append('final routes, DNS and test adapter match baseline')
        evidence['passed'] = True
    finally:
        result = json.dumps(evidence, indent=2)
        (temp / f'velum-runtime-{case}.json').write_text(result, encoding='utf-8')
        print(result)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--disposable-ci', required=True, action='store_true')
    parser.add_argument('case', choices=('proxy', 'wintun', 'xhttp', 'wireguard'))
    parser.add_argument('--from-package', action='store_true')
    args = parser.parse_args()
    run(args.case, args.from_package)
