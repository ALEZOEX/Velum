#!/usr/bin/env python3
"""Exercise the release core or the isolated Windows owner lab on a disposable hosted VM, without Velum's full routes."""
import argparse
from contextlib import ExitStack
import ctypes
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import secrets
import select
import socket
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_runtime as runtime
from windows_runtime import require
import wireguard_runtime as wg


BLOCKED_PORT = 18081
LAB_IMAGE = 'sing-box-owner-lab.exe'
LINKS = ((runtime.LOCAL, runtime.PEER), (runtime.LOCAL6, runtime.PEER6))


def split_processes(link, owner_lab):
    return owner_lab or link[0] == runtime.LOCAL


def selected_policy():
    # BuildConfigForOS constructs a full client. Only accept this exact rule
    # sequence, never import its listeners, DNS, auto-routes or outbounds.
    daemon = Path(__file__).resolve().parents[2] / 'daemon'
    raw = subprocess.check_output(
        ['go', 'run', '-mod=readonly', '../scripts/tests/windows_selected.go'], cwd=daemon,
        env=dict(os.environ, GOPROXY='off', GOTOOLCHAIN='local', GOMAXPROCS='1'),
        text=True, timeout=90)
    policy = json.loads(raw)
    expected = [{'action': 'sniff'}, {'action': 'hijack-dns', 'protocol': 'dns'},
                {'action': 'reject', 'ip_cidr': [f'{runtime.PEER}/32']},
                {'action': 'reject', 'ip_cidr': [f'{runtime.PEER6}/128']},
                {'action': 'route', 'process_name': ['python.exe'], 'outbound': 'proxy'}]
    for proto in ('tcp', 'udp'):
        expected.extend([
            {'type': 'logical', 'mode': 'and', 'action': 'reject', 'rules': [
                {'inbound': 'tun'}, {'process_path_regex': ['^[^:]'], 'invert': True}, {'network': proto}]},
            {'network': proto, 'action': 'route', 'outbound': 'direct'},
        ])
    require(policy == expected, 'Unexpected Windows selected-app policy')
    return policy


def config(relay, keys, ports, *, owner_lab=False, selected=False):
    host, port = relay
    require(host == wg.LOCAL and 1024 <= port <= 65535, 'Unexpected WireGuard relay')
    private, public = keys
    # Explicit gVisor avoids the system stack's Windows Firewall exception.
    inbound = runtime.tun_config(runtime.TEST_PORT)['inbounds'][0]
    inbound.update(stack='gvisor', address=[f'{runtime.LOCAL}/30', f'{runtime.LOCAL6}/126'])
    require(not selected or owner_lab, 'Selected-app policy requires the owner lab')
    rules = []
    if selected:
        # Keep the original guard inbound tag. Omit sniff/DNS in the isolated
        # IP-only lab. Every route is narrowed to the two on-link test ports.
        inbound['tag'] = 'tun'
        _, _, block4, block6, proxy, tcp_guard, tcp_direct, udp_guard, udp_direct = selected_policy()
        # Restrict the provider IP blocks to the negative probe, keeping a
        # positive control through the same address and the same executable.
        rules.extend(dict(block, port=[BLOCKED_PORT]) for block in (block4, block6))
        guarded = {'tcp': [tcp_guard], 'udp': [udp_guard]}
        direct = {'tcp': tcp_direct, 'udp': udp_direct}
    for (source, target), (peer, _, witness, bits), pair in zip(LINKS, wg.HOSTS, ports, strict=True):
        for proto, origin in zip(('tcp', 'udp'), pair, strict=True):
            require(1024 <= origin <= 65535, 'Unexpected origin port')
            rule = {'inbound': 'probe', 'network': proto, 'source_ip_cidr': [f'{source}/{bits}'],
                    'ip_cidr': [f'{target}/{bits}'], 'port': runtime.TEST_PORT,
                    'action': 'route', 'outbound': 'wg', 'override_address': peer,
                    'override_port': origin, 'udp_connect': proto == 'udp'}
            if selected:
                rule.update(inbound='tun', port=[runtime.TEST_PORT, BLOCKED_PORT])
                rules.append(rule | proxy | {'outbound': 'wg'})
                guarded[proto].append(rule | direct[proto] | {'override_address': witness})
                continue
            # Same on-link destination and loopback witness for both images.
            # Missing process attribution must hit reject, never a fallback.
            if split_processes((source, target), owner_lab):
                rules.append(dict(rule, process_name=['pythonw.exe'], outbound='direct', override_address=witness))
                rule['process_name'] = ['python.exe']
            rules.append(rule)
    if selected:
        rules.extend(guarded['tcp'])
        rules.extend(guarded['udp'])
    return {
        'log': {'disabled': True},
        'inbounds': [inbound],
        'outbounds': [{'type': 'direct', 'tag': 'direct'}],
        'endpoints': [{
            'type': 'wireguard', 'tag': 'wg', 'system': False, 'private_key': private,
            'address': [f'{client}/{bits}' for _, client, _, bits in wg.HOSTS],
            'peers': [{'address': host, 'port': port, 'public_key': public,
                       'allowed_ips': [f'{peer}/{bits}' for peer, _, _, bits in wg.HOSTS]}],
        }],
        'route': {'final': 'wg', 'rules': rules + [{'action': 'reject'}]},
    }


def check_owners(core, child, lab, proto, source, origin, *, direct=False):
    # Check live Popen handles on both sides of the OS query. Require both
    # endpoints of the outer path. At the same loopback witness, only the
    # local core may deliver direct traffic and only the peer may deliver WG.
    require(child.poll() is None and lab.server.poll() is None, 'Engine exited before inspection')
    host, client_port = lab.front.getpeername()
    require(host == wg.LOCAL and source[0] == origin.getsockname()[0], 'Nonlocal WireGuard flow')
    witness = 'Get-NetUDPEndpoint' if proto == 'udp' else (
        f'Get-NetTCPConnection -State Established -RemotePort {origin.getsockname()[1]}')
    require(core.name in ('sing-box.exe', LAB_IMAGE), 'Unexpected core name')
    state = runtime.powershell(f"""
        $engines = @(Get-CimInstance Win32_Process -Filter "Name='{core.name}'")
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
    expected = child.pid if direct else lab.server.pid
    require(state['listeners'] == [] and set(state['client']) == {child.pid}
            and set(state['server']) == {lab.server.pid} and set(state['source']) == {expected},
            f'Unexpected listener or socket owner on {"direct" if direct else "WireGuard"} {proto} path')


def check_sender(proto, link, port, image, sender=None):
    local, target = link
    pid = sender.pid if sender else os.getpid()
    require(1024 <= port <= 65535 and (not sender or sender.poll() is None), 'Invalid application socket')
    query = ('Get-NetUDPEndpoint' if proto == 'udp' else
             f'Get-NetTCPConnection -State Established -RemoteAddress {target} -RemotePort {runtime.TEST_PORT}')
    state = runtime.powershell(f"""
        $app = Get-CimInstance Win32_Process -Filter "ProcessId={pid}"
        @{{
          path = $app.ExecutablePath
          parent = [int]$app.ParentProcessId
          owners = @({query} -LocalAddress {local} -LocalPort {port} |
            ForEach-Object {{ [int]$_.OwningProcess }})
        }} | ConvertTo-Json -Compress
    """)
    require(state['owners'] == [pid] and Path(state['path']) == image and
            (not sender or (state['parent'] == os.getpid() and sender.poll() is None)),
            f'Unexpected {proto} application socket or image for {image.name}')


# pythonw has no console. Prefix the nonce with the actual bound port and
# signal successful receipt of the independent reply via the exit status.
DIRECT_CLIENT = f"""
import socket, struct, sys
proto, index, local, target, request, reply = sys.argv[1:]
ipv6 = ':' in local
tcp = proto == 'tcp'
with socket.socket(socket.AF_INET6 if ipv6 else socket.AF_INET, socket.SOCK_STREAM if tcp else socket.SOCK_DGRAM) as client:
    client.settimeout(75)
    client.setsockopt(socket.IPPROTO_IPV6 if ipv6 else socket.IPPROTO_IP, 31,
                      struct.pack('=I' if ipv6 else '!I', int(index)))
    client.bind((local, 0))
    client.connect((target, {runtime.TEST_PORT}))
    payload = struct.pack('!H', client.getsockname()[1]) + bytes.fromhex(request)
    if tcp:
        client.sendall(payload)
        with client.makefile('rb') as response:
            data = response.read(64)
    else:
        if client.send(payload) != len(payload):
            sys.exit(2)
        data = client.recv(1024)
    sys.exit(0 if data == bytes.fromhex(reply) else 3)
"""


def direct_exchange(core, child, lab, index, link, proto, origin, proxy_port):
    image = Path(sys.executable).with_name('pythonw.exe')
    request, reply = secrets.token_bytes(64), secrets.token_bytes(64)
    args = [image, '-IB', '-c', DIRECT_CLIENT, proto, str(index), *link, request.hex(), reply.hex()]
    with subprocess.Popen(args, cwd=core.parent) as sender:
        try:
            with ExitStack() as stack:
                if proto == 'tcp':
                    conn, source = origin.accept()
                    stack.enter_context(conn)
                    conn.settimeout(wg.TIMEOUT)
                    data = wg.read_exact(conn, len(request) + 2)
                else:
                    data, source = origin.recvfrom(1024)
                require(data[2:] == request, f'Direct {proto} origin mismatch')
                port, = struct.unpack('!H', data[:2])
                require(port != proxy_port, 'Application source port reused')
                check_sender(proto, link, port, image, sender)
                check_owners(core, child, lab, proto, source, origin, direct=True)
                if proto == 'tcp':
                    conn.sendall(reply)
                else:
                    require(origin.sendto(reply, source) == len(reply), 'Short direct UDP reply')
            require(sender.wait(timeout=wg.TIMEOUT) == 0, f'Direct {proto} reply mismatch')
        except TimeoutError as error:
            raise RuntimeError(f'No direct {proto} challenge from pythonw.exe (exit={sender.poll()})') from error
        finally:
            if sender.poll() is None:
                sender.kill()
                sender.wait(timeout=10)


def exchange(core, child, lab, index, link, proto, origin, *, owner_lab=False):
    local, target = link
    ipv6 = ':' in local
    split = split_processes(link, owner_lab)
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
        if split:
            proxy_port = client.getsockname()[1]
            check_sender(proto, link, proxy_port, Path(sys.executable))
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
        receipt = {'flow': case, 'sent': lab.data_sent - sent, 'received': lab.data_received - received}
        if split:
            # Keep the first socket bound so the second cannot reuse a UDP mapping.
            direct_exchange(core, child, lab, index, link, proto, origin, proxy_port)
            address = f'[{target}]' if ipv6 else target
            receipt.update(destination=f'{address}:{runtime.TEST_PORT}', direct='pythonw.exe', wireguard='python.exe')
        return receipt


def check_owner_vm():
    # runtime.check_vm deliberately accepts only push workflows. Keep its
    # release gate intact and require the dedicated manual job here.
    expected = {
        'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted',
        'RUNNER_OS': 'Windows', 'RUNNER_ARCH': 'X64', 'GITHUB_EVENT_NAME': 'workflow_dispatch',
        'GITHUB_REF': 'refs/heads/main', 'GITHUB_WORKFLOW': 'Windows owner lab',
        'GITHUB_JOB': 'owner-lab', 'VELUM_OWNER_VM': 'disposable-hosted',
    }
    require(sys.platform == 'win32' and all(os.getenv(k) == v for k, v in expected.items()),
            'Requires the manual hosted Windows owner lab on main')
    require(ctypes.windll.shell32.IsUserAnAdmin(), 'This disposable VM must be elevated')
    clean = runtime.powershell("""
        $model = (Get-CimInstance Win32_ComputerSystem).Model
        $service = Get-Service Velum -ErrorAction SilentlyContinue
        $existing = Get-Process velumd,sing-box,sing-box-owner-lab,sing-box-wfp-lab,xray -ErrorAction SilentlyContinue
        $adapters = Get-NetAdapter -IncludeHidden | Where-Object {
          $_.Name -in @('Velum', 'Velum-CI') -or $_.InterfaceDescription -match 'Wintun'
        }
        ($model -match 'Virtual Machine|VMware|VirtualBox|KVM|QEMU|Virtual Platform|HVM domU' -and
          !$service -and !$existing -and !$adapters) | ConvertTo-Json
    """)
    require(clean is True, 'Refusing an unrecognized VM or pre-existing service, engine or adapter')


def check_host(*, owner_lab=False):
    if owner_lab:
        check_owner_vm()
    else:
        require(os.getenv('GITHUB_JOB') == 'wireguard-tun' and os.getenv('VELUM_WG_VM') == 'disposable-hosted',
                'Requires the disposable Windows WireGuard job')
        runtime.check_vm()
    pattern = 'sing-box*.exe' if owner_lab else 'sing-box.exe'
    firewall = r"""
        $os = Get-CimInstance Win32_OperatingSystem
        $rules = foreach ($store in @('PersistentStore', 'ActiveStore')) {
          Get-NetFirewallApplicationFilter -PolicyStore $store |
            Where-Object { $_.Program -like '*\__IMAGE__' }
        }
        ($os.Caption -match 'Windows Server 2025' -and !$rules) | ConvertTo-Json
    """
    clean = runtime.powershell(firewall.replace('__IMAGE__', pattern))
    require(clean is True, 'Expected Windows Server 2025 without sing-box firewall exceptions')
    image = Path(sys.executable)
    sibling = image.with_name('pythonw.exe')
    require(image.name == 'python.exe' and sibling.is_file() and sibling.resolve() == sibling
            and not sibling.samefile(image), 'Process split requires distinct python.exe and pythonw.exe')


def blocked_tcp(index, link, origin):
    # The same selected image and witness must work on TEST_PORT immediately
    # afterwards. A timeout, routing failure or unexpected accept is not proof.
    local, target = link
    ipv6 = ':' in local
    with socket.socket(socket.AF_INET6 if ipv6 else socket.AF_INET, socket.SOCK_STREAM) as client:
        client.settimeout(wg.TIMEOUT)
        client.setsockopt(socket.IPPROTO_IPV6 if ipv6 else socket.IPPROTO_IP, 31,
                          struct.pack('=I' if ipv6 else '!I', index))
        client.bind((local, 0))
        try:
            client.connect((target, BLOCKED_PORT))
        except (ConnectionRefusedError, ConnectionResetError):
            require(not select.select([origin], [], [], 0)[0], 'Blocked TCP reached the origin')
            return
        raise RuntimeError('Selected application bypassed the port block')


def exercise(core, directory, before, *, owner_lab=False, selected=False):
    with wg.fixture(core, directory, wg.LOCAL, loopback=True) as lab:
        runtime.wait_wireguard_peer(lab)
        require(runtime.snapshot() == before, 'Userspace peer changed the network')
        ports = [[s.getsockname()[1] for s in pair] for pair in lab.origins]
        settings = config(lab.front.getsockname(), lab.keys, ports, owner_lab=owner_lab, selected=selected)
        with runtime.process([core, 'run', '-c', 'stdin'], directory, quiet=True, config=settings) as child:
            index = runtime.wait_for_adapter(child, before, dual=True)
            receipts = []
            for link, pair in zip(LINKS, lab.origins, strict=True):
                for proto, origin in zip(('tcp', 'udp'), pair, strict=True):
                    if selected and proto == 'tcp':
                        blocked_tcp(index, link, origin)
                    receipts.append(exchange(core, child, lab, index, link, proto, origin, owner_lab=owner_lab))
                    if selected and proto == 'tcp':
                        receipts[-1]['rejected_port'] = BLOCKED_PORT
                    active = runtime.snapshot()
                    require(runtime.check_active(before, active, dual=True) == index and f'{index}|2|' in active['dns']
                            and child.poll() is None and lab.server.poll() is None and not lab.failed,
                            'Wintun or WireGuard changed during exchange')
        require(child.returncode == 0, 'Wintun client did not exit cleanly')
    require(lab.server.returncode is not None and not lab.failed, 'WireGuard peer or relay teardown failed')
    require([r['flow'] for r in receipts] == ['tcp4', 'udp4', 'tcp6', 'udp6'], 'Incomplete exchange')
    return receipts


def run(*, owner_lab=False):
    check_host(owner_lab=owner_lab)
    temp = Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    if owner_lab:
        folder, image, hash_key, scope = 'velum-owner-lab', LAB_IMAGE, 'VELUM_OWNER_SHA256', 'owner lab core'
    else:
        folder, image, hash_key, scope = 'velum-wg-runtime', 'sing-box.exe', 'VELUM_WG_SHA256', 'release core'
    core = temp / folder / image
    require(core.resolve(strict=True) == core and core.is_file(), 'Unexpected core path')
    digest = hashlib.sha256(core.read_bytes()).hexdigest()
    require(digest == os.environ[hash_key], 'Core changed after build')
    if owner_lab:
        metadata = subprocess.check_output(['go', 'version', '-m', core], text=True, timeout=10)
        tags = [line.split('=', 1)[1].split(',') for line in metadata.splitlines()
                if line.startswith('\tbuild\t-tags=')]
        require(len(tags) == 1 and 'velum_owner_lab' in tags[0], 'Missing Windows owner lab build tag')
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
            receipts = exercise(core, Path(private), before, owner_lab=owner_lab)
            if owner_lab:
                runtime.wait_for_baseline(before)
                check_host(owner_lab=True)
                require(hashlib.sha256(core.read_bytes()).hexdigest() == digest, 'Core changed between runs')
                selected = exercise(core, Path(private), before, owner_lab=True, selected=True)
    finally:
        try:
            runtime.wait_for_baseline(before)
        finally:
            check_host(owner_lab=owner_lab)
    result = {'commit': os.environ['GITHUB_SHA'], 'run': os.environ['GITHUB_RUN_ID'],
              'attempt': os.environ['GITHUB_RUN_ATTEMPT'], 'core_sha256': digest,
              'scope': f'{scope}, gVisor Wintun on-link only, loopback WireGuard relay, no velumd',
              'flows': receipts, 'baseline_restored': True}
    if owner_lab:
        result['selected_flows'] = selected
    with (temp / f'{folder}.json').open('x', encoding='utf-8') as output:
        json.dump(result, output, indent=2)
    print(json.dumps(result))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable-ci', required=True, action='store_true')
    parser.add_argument('--windows-owner-lab', action='store_true')
    run(owner_lab=parser.parse_args().windows_owner_lab)
