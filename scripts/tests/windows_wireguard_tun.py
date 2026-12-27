#!/usr/bin/env python3
"""Exercise the release core on a disposable hosted VM, without Velum's full routes."""
import argparse
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import secrets
import socket
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_runtime as runtime
from windows_runtime import require
import wireguard_runtime as wg


LINKS = ((runtime.LOCAL, runtime.PEER), (runtime.LOCAL6, runtime.PEER6))


def config(relay, keys, ports):
    host, port = relay
    require(host == wg.LOCAL and 1024 <= port <= 65535, 'Unexpected WireGuard relay')
    private, public = keys
    # Explicit gVisor avoids the system stack's Windows Firewall exception.
    inbound = runtime.tun_config(runtime.TEST_PORT)['inbounds'][0]
    inbound.update(stack='gvisor', address=[f'{runtime.LOCAL}/30', f'{runtime.LOCAL6}/126'])
    rules = []
    for (source, target), (peer, _, _, bits), pair in zip(LINKS, wg.HOSTS, ports, strict=True):
        for proto, origin in zip(('tcp', 'udp'), pair, strict=True):
            require(1024 <= origin <= 65535, 'Unexpected origin port')
            # Only the userspace WireGuard stack sees the translated peer.
            rules.append({'inbound': 'probe', 'network': proto, 'source_ip_cidr': [f'{source}/{bits}'],
                          'ip_cidr': [f'{target}/{bits}'], 'port': runtime.TEST_PORT,
                          'action': 'route', 'outbound': 'wg', 'override_address': peer,
                          'override_port': origin, 'udp_connect': proto == 'udp'})
    return {
        'log': {'disabled': True},
        'inbounds': [inbound],
        'endpoints': [{
            'type': 'wireguard', 'tag': 'wg', 'system': False, 'private_key': private,
            'address': [f'{client}/{bits}' for _, client, _, bits in wg.HOSTS],
            'peers': [{'address': host, 'port': port, 'public_key': public,
                       'allowed_ips': [f'{peer}/{bits}' for peer, _, _, bits in wg.HOSTS]}],
        }],
        'route': {'final': 'wg', 'rules': rules + [{'action': 'reject'}]},
    }


def check_owners(core, child, lab, proto, source, origin):
    # Check live Popen handles on both sides of the OS query. Require both
    # endpoints of the outer path and the peer's socket at the nonce witness.
    require(child.poll() is None and lab.server.poll() is None, 'Engine exited before inspection')
    host, client_port = lab.front.getpeername()
    require(host == wg.LOCAL and source[0] == origin.getsockname()[0], 'Nonlocal WireGuard flow')
    witness = 'Get-NetUDPEndpoint' if proto == 'udp' else (
        f'Get-NetTCPConnection -State Established -RemotePort {origin.getsockname()[1]}')
    state = runtime.powershell(f"""
        $engines = @(Get-CimInstance Win32_Process -Filter "Name='sing-box.exe'")
        $udp = @(Get-NetUDPEndpoint)
        @{{
          processes = @($engines | ForEach-Object {{
            @{{ pid = [int]$_.ProcessId; parent = [int]$_.ParentProcessId; path = $_.ExecutablePath }}
          }})
          listeners = @(Get-NetTCPConnection -State Listen | Where-Object {{
            $_.OwningProcess -in @({child.pid}, {lab.server.pid})
          }} | ForEach-Object {{ [int]$_.LocalPort }})
          client = @($udp | Where-Object LocalPort -eq {client_port} | ForEach-Object {{ [int]$_.OwningProcess }})
          server = @($udp | Where-Object LocalPort -eq {lab.server_port} | ForEach-Object {{ [int]$_.OwningProcess }})
          source = @({witness} -LocalPort {source[1]} | ForEach-Object {{ [int]$_.OwningProcess }})
        }} | ConvertTo-Json -Depth 4 -Compress
    """)
    require(child.poll() is None and lab.server.poll() is None and not lab.failed, 'Lost WireGuard path')
    processes = state['processes']
    require(len(processes) == 2 and {p['pid'] for p in processes} == {child.pid, lab.server.pid}
            and all(p['parent'] == os.getpid() and Path(p['path']) == core for p in processes),
            'Unexpected core image or parent process')
    require(state['listeners'] == [] and set(state['client']) == {child.pid}
            and set(state['server']) == set(state['source']) == {lab.server.pid},
            'Unexpected TCP listener or WireGuard socket owner')


def exchange(core, child, lab, index, link, proto, origin):
    local, target = link
    ipv6 = ':' in local
    case = proto + ('6' if ipv6 else '4')
    sent, received = lab.data_sent, lab.data_received
    request, reply = secrets.token_bytes(64), secrets.token_bytes(64)
    with socket.socket(socket.AF_INET6 if ipv6 else socket.AF_INET,
                       socket.SOCK_STREAM if proto == 'tcp' else socket.SOCK_DGRAM) as client:
        client.settimeout(wg.TIMEOUT)
        # IP_UNICAST_IF uses network order, IPV6_UNICAST_IF uses host order.
        client.setsockopt(socket.IPPROTO_IPV6 if ipv6 else socket.IPPROTO_IP, 31,
                          struct.pack('=I' if ipv6 else '!I', index))
        client.bind((local, 0))
        client.connect((target, runtime.TEST_PORT))
        if proto == 'tcp':
            client.sendall(request)
            conn, source = origin.accept()
            with conn:
                conn.settimeout(wg.TIMEOUT)
                require(wg.read_exact(conn, len(request)) == request, f'{case} origin mismatch')
                check_owners(core, child, lab, proto, source, origin)
                conn.sendall(reply)
                require(wg.read_exact(client, len(reply)) == reply, f'{case} reply mismatch')
        else:
            require(client.send(request) == len(request), 'Short UDP send')
            data, source = origin.recvfrom(1024)
            require(data == request, f'{case} origin mismatch')
            check_owners(core, child, lab, proto, source, origin)
            require(origin.sendto(reply, source) == len(reply), 'Short UDP reply')
            require(client.recv(1024) == reply, f'{case} reply mismatch')
    require(lab.initiation and lab.response and lab.data_sent > sent and lab.data_received > received,
            f'Missing WireGuard handshake or bidirectional transport data for {case}')
    return {'flow': case, 'sent': lab.data_sent - sent, 'received': lab.data_received - received}


def check_host():
    require(os.getenv('GITHUB_JOB') == 'wireguard-tun' and os.getenv('VELUM_WG_VM') == 'disposable-hosted',
            'Requires the disposable Windows WireGuard job')
    runtime.check_vm()
    clean = runtime.powershell(r"""
        $os = Get-CimInstance Win32_OperatingSystem
        $rules = foreach ($store in @('PersistentStore', 'ActiveStore')) {
          Get-NetFirewallApplicationFilter -PolicyStore $store |
            Where-Object { $_.Program -like '*\sing-box.exe' }
        }
        ($os.Caption -match 'Windows Server 2025' -and !$rules) | ConvertTo-Json
    """)
    require(clean is True, 'Expected Windows Server 2025 without sing-box firewall exceptions')


def exercise(core, directory, before):
    with wg.fixture(core, directory, wg.LOCAL, loopback=True) as lab:
        runtime.wait_wireguard_peer(lab)
        require(runtime.snapshot() == before, 'Userspace peer changed the network')
        ports = [[s.getsockname()[1] for s in pair] for pair in lab.origins]
        settings = config(lab.front.getsockname(), lab.keys, ports)
        with runtime.process([core, 'run', '-c', 'stdin'], directory, quiet=True, config=settings) as child:
            index = runtime.wait_for_adapter(child, before, dual=True)
            receipts = []
            for link, pair in zip(LINKS, lab.origins, strict=True):
                for proto, origin in zip(('tcp', 'udp'), pair, strict=True):
                    receipts.append(exchange(core, child, lab, index, link, proto, origin))
                    active = runtime.snapshot()
                    require(runtime.check_active(before, active, dual=True) == index and f'{index}|2|' in active['dns']
                            and child.poll() is None and lab.server.poll() is None and not lab.failed,
                            'Wintun or WireGuard changed during exchange')
        require(child.returncode == 0, 'Wintun client did not exit cleanly')
    require(lab.server.returncode is not None and not lab.failed, 'WireGuard peer or relay teardown failed')
    require([r['flow'] for r in receipts] == ['tcp4', 'udp4', 'tcp6', 'udp6'], 'Incomplete exchange')
    return receipts


def run():
    check_host()
    temp = Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    core = temp / 'velum-wg-runtime' / 'sing-box.exe'
    require(core.resolve(strict=True) == core and core.is_file(), 'Unexpected release core path')
    digest = hashlib.sha256(core.read_bytes()).hexdigest()
    require(digest == os.environ['VELUM_WG_SHA256'], 'Release core changed after build')
    version = subprocess.check_output([core, 'version', '--name'], text=True, timeout=10)
    require(version.strip() == '1.12.12', 'Unexpected sing-box version')
    before = runtime.snapshot()
    runtime.check_baseline(before)
    require(not before['source6'] and not any(
        p.version == 6 and p.prefixlen and p.overlaps(runtime.SUBNET6)
        for p in (ipaddress.ip_network(row.split('|')[1]) for row in before['routes'])),
        'Existing IPv6 test address or route')
    try:
        with tempfile.TemporaryDirectory(dir=temp) as private:
            receipts = exercise(core, Path(private), before)
    finally:
        try:
            runtime.wait_for_baseline(before)
        finally:
            check_host()
    result = {'commit': os.environ['GITHUB_SHA'], 'run': os.environ['GITHUB_RUN_ID'],
              'attempt': os.environ['GITHUB_RUN_ATTEMPT'], 'core_sha256': digest,
              'scope': 'release core, gVisor Wintun on-link only, loopback WireGuard relay, no velumd',
              'flows': receipts, 'baseline_restored': True}
    with (temp / 'velum-wg-runtime.json').open('x', encoding='utf-8') as output:
        json.dump(result, output, indent=2)
    print(json.dumps(result))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--disposable-ci', required=True, action='store_true')
    parser.parse_args()
    run()
