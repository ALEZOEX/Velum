#!/usr/bin/env python3
"""Optional dual-stack WFP/Wintun fixture for the disposable hosted wfp job."""
import argparse
from contextlib import contextmanager, ExitStack
import ipaddress
import json
import os
from pathlib import Path
import secrets
import socketserver
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_runtime as runtime
from windows_runtime import require

ADAPTER = 'Velum'
V6 = ipaddress.ip_network('2001:db8:19::/126')
PHASES = ('before', 'guard', 'after')


def config(port4, port6):
    result = runtime.tun_config(port4)
    inbound, = result['inbounds']
    inbound.update(interface_name=ADAPTER, address=['192.0.2.1/30', f'{V6[1]}/126'])
    rules = result['route']['rules']
    forward, reject = rules
    result['route']['rules'] = [
        {**forward, 'network': ['tcp', 'udp'], 'ip_cidr': [peer], 'override_port': port}
        for peer, port in [('192.0.2.2/32', port4), (f'{V6[2]}/128', port6)]
    ] + [reject]
    return result


def baseline(state):
    runtime.check_baseline(state)
    for row in state['routes']:
        route = ipaddress.ip_network(row.split('|')[1])
        require(not (route.version == 6 and route.prefixlen and route.overlaps(V6)),
                'An existing route overlaps the synthetic IPv6 subnet')


def active_index(before, state):
    require(len(state['adapter']) == 1, 'Expected exactly one virtual adapter')
    index, = state['adapter']
    # Share the IPv4, DNS and foreign-route checks, allowing only our extra IPv6 subnet.
    keep = []
    connected = False
    for row in state['routes']:
        interface, prefix, hop, *_ = row.split('|')
        route = ipaddress.ip_network(prefix)
        if interface == str(index) and route.version == 4 and route.subnet_of(runtime.SUBNET):
            require(hop == '0.0.0.0' and prefix in ('192.0.2.0/30', '192.0.2.1/32', '192.0.2.3/32'),
                    'Unexpected IPv4 next hop or peer override')
        if interface == str(index) and route.version == 6 and route.subnet_of(V6):
            require(hop == '::' and route in (V6, ipaddress.ip_network(f'{V6[1]}/128')),
                    'Unexpected IPv6 next hop or peer override')
            connected |= route == V6
        else:
            keep.append(row)
    runtime.check_active(before, {**state, 'routes': keep})
    if not connected:
        raise runtime.RoutePending('Missing on-link IPv6 route')
    return index


def ready(before, child):
    deadline = time.monotonic() + 50
    while time.monotonic() < deadline:
        require(child.poll() is None, 'Wintun exited during setup')
        state = runtime.snapshot(ADAPTER)
        if state['adapter'] and state['source']:
            try:
                index = active_index(before, state)
            except runtime.RoutePending:
                pass
            else:
                preferred = runtime.powershell("""
                    ConvertTo-Json -InputObject @(Get-NetIPAddress -AddressFamily IPv6 |
                      Where-Object { $_.IPAddress -eq '2001:db8:19::1' -and $_.PrefixLength -eq 126 -and
                        $_.AddressState -eq 'Preferred' } | ForEach-Object { [int]$_.InterfaceIndex })
                """)
                if preferred == [index]:
                    return index
        time.sleep(0.5)
    raise RuntimeError('Dual-stack virtual adapter not ready')


@contextmanager
def witness(nonce, family):
    # Each destination has a separate local endpoint. Never forward a request.
    expected = {f'{nonce}:{phase}:{proto}{family}\n'.encode() for phase in PHASES for proto in ('tcp', 'udp')}
    seen = []

    def answer(data, proto):
        if data in expected and data.endswith(f':{proto}{family}\n'.encode()):
            seen.append(data)
            return b'ack:' + data
        return b'rejected'

    class TCP(socketserver.StreamRequestHandler):
        timeout = 5

        def handle(self):
            self.wfile.write(answer(self.rfile.readline(128), 'tcp'))

    class UDP(socketserver.DatagramRequestHandler):
        def handle(self):
            self.wfile.write(answer(self.packet, 'udp'))

    with ExitStack() as stack:
        tcp = stack.enter_context(socketserver.TCPServer((runtime.LOOPBACK, 0), TCP))
        udp = stack.enter_context(socketserver.UDPServer(tcp.server_address, UDP))
        for server in (tcp, udp):
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            stack.callback(thread.join, 5)
            stack.callback(server.shutdown)
        yield tcp.server_address[1]
    require(sorted(seen) == sorted(expected), f'Missing or duplicate IPv{family} witness receipts')


def wait_listeners(child):
    # Windows may publish the connected routes before sing-tun finishes
    # retrying bind(). Only missing listeners can be transient.
    expected = {'192.0.2.1', '2001:db8:19::1'}
    deadline = time.monotonic() + 30
    while True:
        require(child.poll() is None, 'Wintun exited before binding')
        addresses = runtime.powershell(f"""
            ConvertTo-Json -InputObject @(Get-NetTCPConnection -State Listen |
              Where-Object OwningProcess -eq {child.pid} | ForEach-Object {{ $_.LocalAddress }})
        """)
        require(isinstance(addresses, list) and len(addresses) == len(set(addresses))
                and set(addresses) <= expected, 'Unexpected Wintun system stack listeners')
        if set(addresses) == expected:
            return
        require(time.monotonic() < deadline, 'Missing Wintun system stack listeners')
        time.sleep(0.5)


def exercise(temp, directory, before, nonce):
    core = temp / 'sing-box-wfp-lab.exe'
    probe = temp / 'velum-wfp-probe.exe'
    # Never run the normal system-stack binary in this test. It may add a
    # persistent inbound Windows Firewall exception when starting the TUN.
    build = subprocess.check_output(['go', 'version', '-m', core], text=True, timeout=15)
    require(any(line.split() == ['=>', './velum-wfp-lab-tun', '(devel)'] for line in build.splitlines()),
            'The Windows lab requires a core with firewall autoconfiguration disabled')
    version = subprocess.check_output([core, 'version', '--name'], text=True, timeout=10)
    require(version.strip() == '1.12.12', 'Unexpected sing-box version')
    with witness(nonce, 4) as port4, witness(nonce, 6) as port6:
        path = directory / 'probe.json'
        path.write_text(json.dumps(config(port4, port6)), encoding='utf-8')
        subprocess.run([core, 'check', '-c', path], cwd=directory, check=True, timeout=15)
        with runtime.process([core, 'run', '-c', path], directory) as child:
            index = ready(before, child)
            wait_listeners(child)
            env = dict(os.environ, VELUM_WFP_VIRTUAL='on-link', VELUM_WFP_VIRTUAL_NONCE=nonce,
                       VELUM_WFP_VIRTUAL_INDEX=str(index))
            result = subprocess.run([probe, '-test.run=^TestHostedVirtualProbe$', '-test.v', '-test.timeout=2m'],
                                    env=env, cwd=directory, stdout=subprocess.PIPE, text=True, timeout=135)
            print(result.stdout)
            result.check_returncode()
            require(result.stdout.splitlines().count('WFP_VIRTUAL_RESTORED') == 1, 'Missing restoration receipt')
            require(child.poll() is None and active_index(before, runtime.snapshot(ADAPTER)) == index,
                    'Lost Wintun fixture during probe')


def check_no_firewall_exceptions():
    # Do not adopt or delete even an exact name match. The disposable VM
    # is the cleanup boundary if an unexpected persistent rule is observed.
    safe = runtime.powershell(r"""
        $found = foreach ($store in @('PersistentStore', 'ActiveStore')) {
            Get-NetFirewallApplicationFilter -PolicyStore $store |
                Where-Object { $_.Program -like '*\sing-box-wfp-lab.exe' }
        }
        (!$found) | ConvertTo-Json
    """)
    require(safe is True, 'Unexpected firewall policy for the WFP lab core')


def run():
    require(os.getenv('GITHUB_JOB') == 'wfp' and os.getenv('VELUM_WFP_TEST_VM') == 'disposable-hosted',
            'Requires the hosted wfp job and explicit VM approval')
    runtime.check_vm()
    check_no_firewall_exceptions()
    temp = Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    before = runtime.snapshot(ADAPTER)
    baseline(before)
    try:
        with tempfile.TemporaryDirectory(dir=temp) as directory:
            exercise(temp, Path(directory), before, secrets.token_hex(16))
    finally:
        try:
            check_no_firewall_exceptions()
        finally:
            deadline = time.monotonic() + 45
            while runtime.snapshot(ADAPTER) != before:
                require(time.monotonic() < deadline, 'Routes, DNS or adapter did not return to baseline')
                time.sleep(1)
    print('WFP_VIRTUAL_WITNESSED_AND_CLEAN')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--disposable-ci', required=True, action='store_true')
    parser.parse_args()
    run()
