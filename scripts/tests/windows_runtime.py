#!/usr/bin/env python3
"""Windows runtime probes for a clean, disposable GitHub-hosted VM only."""
import argparse
from contextlib import contextmanager
import ctypes
import hashlib
import http.client
import http.server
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
import zipfile

LOOPBACK = '127.0.0.1'
API_PORT = 27841
ADAPTER = 'Velum-CI'
SUBNET = ipaddress.ip_network('192.0.2.0/30')
LOCAL, PEER = map(str, SUBNET.hosts())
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
                'GITHUB_REF': 'refs/heads/integration/desktop-alpha', 'GITHUB_WORKFLOW': 'Build' if from_package else 'Windows runtime'}
    require(sys.platform == 'win32' and all(os.getenv(k) == v for k, v in expected.items()),
            'Refusing to run outside the Windows integration workflow')
    require(ctypes.windll.shell32.IsUserAnAdmin(), 'This disposable VM must be elevated')
    clean = powershell("""
        $model = (Get-CimInstance Win32_ComputerSystem).Model
        $service = Get-Service Velum -ErrorAction SilentlyContinue
        $existing = Get-Process velumd,sing-box -ErrorAction SilentlyContinue
        $adapters = Get-NetAdapter -IncludeHidden | Where-Object {
          $_.Name -in @('Velum', 'Velum-CI') -or $_.InterfaceDescription -match 'Wintun'
        }
        ($model -match 'Virtual Machine|VMware|VirtualBox|KVM|QEMU|Virtual Platform|HVM domU' -and
          !$service -and !$existing -and !$adapters) | ConvertTo-Json
    """)
    require(clean, 'Refusing an unrecognized VM or pre-existing service, engine or adapter')


def snapshot():
    # Compare stable fields. DHCP lifetimes and counters change between reads.
    return powershell("""
        @{
          routes = @(Get-NetRoute -PolicyStore ActiveStore | ForEach-Object {
            "$($_.InterfaceIndex)|$($_.DestinationPrefix)|$($_.NextHop)|$($_.RouteMetric)|$($_.InterfaceMetric)"
          } | Sort-Object)
          dns = @(Get-DnsClientServerAddress | ForEach-Object {
            "$($_.InterfaceIndex)|$($_.AddressFamily)|$($_.ServerAddresses -join ',')"
          } | Sort-Object)
          adapter = @(Get-NetAdapter -IncludeHidden | Where-Object Name -eq 'Velum-CI' |
            ForEach-Object { [int]$_.ifIndex })
          source = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
            $_.IPAddress -eq '192.0.2.1' -and $_.PrefixLength -eq 30 -and $_.AddressState -eq 'Preferred'
          } | ForEach-Object { [int]$_.InterfaceIndex })
        } | ConvertTo-Json -Compress
    """)


def check_baseline(state):
    require(state['dns'] and state['routes'] and not state['adapter'] and not state['source'],
            'Incomplete baseline or existing test adapter')
    prefixes = [ipaddress.ip_network(row.split('|')[1]) for row in state['routes']]
    require(ipaddress.ip_network('0.0.0.0/0') in prefixes, 'No IPv4 default route')
    require(not any(p.overlaps(SUBNET) for p in prefixes if p.version == 4 and p.prefixlen),
            'An existing route overlaps the synthetic subnet')


class RoutePending(RuntimeError):
    """Only our on-link route can still be pending after a valid snapshot."""


def check_active(before, active):
    require(len(active['adapter']) == 1 and active['source'] == active['adapter'],
            'Missing or ambiguous Wintun address')
    index = active['adapter'][0]
    require(index > 0, 'Invalid Wintun interface index')
    prefix = f'{index}|'
    for field in ('routes', 'dns'):
        require([r for r in active[field] if not r.startswith(prefix)] == before[field],
                f'Existing {field} changed during Wintun test')
    routes = [r.split('|') for r in active['routes'] if r.startswith(prefix)]
    for row in routes:
        network = ipaddress.ip_network(row[1])
        require((network.version == 4 and network.subnet_of(SUBNET)) or
                network.is_link_local or network.is_multicast or str(network) == '255.255.255.255/32',
                'Wintun added an unexpected route')
    if not any(r[1:3] == [str(SUBNET), '0.0.0.0'] for r in routes):
        raise RoutePending('Missing on-link route')
    return index


def wait_for_adapter(child, before):
    # Get-NetRoute is sampled before Get-NetIPAddress. During startup one
    # PowerShell invocation can observe an address but not its connected route.
    deadline = time.monotonic() + 50
    reason = 'Wintun did not become ready'
    while True:
        require(child.poll() is None, 'Wintun core exited before readiness')
        active = snapshot()
        if active['source'] and active['adapter']:
            try:
                return check_active(before, active)
            except RoutePending as error:
                reason = str(error)
        require(time.monotonic() < deadline, reason)
        time.sleep(0.5)


@contextmanager
def process(args, directory):
    # A private process group lets CTRL_BREAK reach exactly this console child.
    kernel = ctypes.windll.kernel32
    if not kernel.GetConsoleCP():
        require(kernel.AllocConsole(), 'Cannot allocate a console for targeted CTRL_BREAK')
    child = subprocess.Popen(args, cwd=directory, creationflags=subprocess.CREATE_NEW_PROCESS_GROUP,
                             env={**os.environ, 'TEMP': str(directory), 'TMP': str(directory)})
    try:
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
def fixture():
    # Respond locally to the test's HTTP CONNECT. Never dial the requested host.
    nonce = secrets.token_hex(16).encode('ascii')

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        tunnel = False

        def log_message(self, *args):
            pass

        def do_CONNECT(self):
            if self.path != f'{LOOPBACK}:{TEST_PORT}':
                self.send_error(403)
                return
            self.tunnel = True
            self.send_response(200, 'Connection Established')
            self.end_headers()

        def do_GET(self):
            if self.path != ('/proxy' if self.tunnel else '/wintun'):
                self.send_error(403)
                return
            self.send_response(200)
            self.send_header('Content-Length', str(len(nonce)))
            self.send_header('Connection', 'close')
            self.end_headers()
            self.wfile.write(nonce)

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


def test_wintun(core, directory, before, checks):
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
        checks.append('clean Wintun core shutdown')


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


@contextmanager
def proxy_process(daemon, core, port):
    # Keep a process handle, so a recycled PID cannot satisfy the exit check.
    record = powershell(f"""
        $child = @(Get-CimInstance Win32_Process -Filter "ParentProcessId={daemon.pid} AND Name='sing-box.exe'")
        $listeners = @(Get-NetTCPConnection -State Listen | Where-Object OwningProcess -in $child.ProcessId)
        if ($child.Count -ne 1 -or $listeners.LocalAddress -ne '127.0.0.1' -or
            $listeners.LocalPort -notcontains {port}) {{ throw 'Missing or non-loopback proxy' }}
        $child[0] | Select-Object ProcessId,ExecutablePath | ConvertTo-Json -Compress
    """)
    require(Path(record['ExecutablePath']).samefile(core), 'Wrong engine process')
    kernel = ctypes.windll.kernel32
    kernel.OpenProcess.restype = ctypes.c_void_p
    handle = ctypes.c_void_p(kernel.OpenProcess(0x00100000, False, record['ProcessId']))  # SYNCHRONIZE
    require(handle, 'Cannot observe proxy child')
    try:
        require(kernel.WaitForSingleObject(handle, 0) == 258, 'Child already stopped')
        yield
        require(kernel.WaitForSingleObject(handle, 8000) == 0, 'Engine survived daemon shutdown')
    finally:
        kernel.CloseHandle(handle)


def test_proxy(core, daemon, directory, checks):
    token = secrets.token_hex(32)
    token_file = directory / 'token'
    token_file.write_text(token, encoding='ascii')
    with socket.socket() as available:
        available.bind((LOOPBACK, API_PORT))
    with fixture() as (port, nonce), process([daemon, '--core', core, '--token-file', token_file], directory) as owner:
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
        for crash in (False, True):
            with socket.socket() as available:
                available.bind((LOOPBACK, 0))
                local_port = available.getsockname()[1]
            status = api(token, 'connect', {
                'uri': f'http://{LOOPBACK}:{port}',
                'settings': {'mode': 'proxy', 'proxyPort': local_port, 'dns': 'https://127.0.0.1/dns-query'},
            })
            require(status['state'] == 'running' and status['mode'] == 'proxy', 'Proxy not running')
            with proxy_process(owner, core, local_port):
                client = http.client.HTTPConnection(LOOPBACK, local_port, timeout=8)
                client.set_tunnel(LOOPBACK, TEST_PORT)
                request_probe(client, '/proxy', nonce)
                require(owner.poll() is None, 'Daemon already exited')
                if crash:
                    owner.kill()
                    owner.wait(timeout=10)
                else:
                    require(api(token, 'disconnect', {})['state'] == 'disconnected', 'Disconnect failed')
            checks.append('real HTTP proxy and ' + ('job cleanup after daemon kill' if crash else 'normal disconnect'))


def stage_packaged_engines(temp):
    archive = temp / 'velum-package/velum-windows-x64.zip'
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    checksum = archive.with_suffix('.zip.sha256').read_text(encoding='ascii').split()
    require(checksum == [digest, archive.name], 'Unexpected Windows ZIP checksum or filename')
    # Never extract arbitrary paths, GUI code or DLLs into the test directory.
    destination = temp / 'velum-windows-runtime'
    with zipfile.ZipFile(archive) as package:
        members = ('bin/velumd.exe', 'bin/sing-box.exe')
        for name in members:
            require(package.namelist().count(name) == 1, 'Missing or duplicate packaged executable')
        destination.mkdir()
        for name in members:
            with (destination / Path(name).name).open('xb') as output:
                output.write(package.read(name))
    return digest


def run(case, from_package=False):
    check_vm(from_package)
    temp = Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    core = temp / 'velum-windows-runtime/sing-box.exe'
    daemon = core.with_name('velumd.exe')
    checks = []
    evidence = {'case': case, 'checks': checks, 'passed': False, 'commit': os.environ['GITHUB_SHA']}
    try:
        if from_package:
            evidence['archive_sha256'] = stage_packaged_engines(temp)
        version = subprocess.check_output([core, 'version', '--name'], text=True, timeout=10)
        require(version.strip() == '1.12.12', 'Unexpected sing-box version')
        evidence['sha256'] = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in (core, daemon)}
        before = snapshot()
        check_baseline(before)
        try:
            with tempfile.TemporaryDirectory(dir=temp) as private:
                if case == 'proxy':
                    test_proxy(core, daemon, Path(private), checks)
                else:
                    test_wintun(core, Path(private), before, checks)
        finally:
            deadline = time.monotonic() + 45
            while snapshot() != before:
                require(time.monotonic() < deadline, 'Routes, DNS or adapter did not return to baseline')
                time.sleep(1)
            checks.append('final routes, DNS and test adapter match baseline')
        evidence['passed'] = True
    finally:
        result = json.dumps(evidence, indent=2)
        (temp / f'velum-runtime-{case}.json').write_text(result, encoding='utf-8')
        print(result)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--disposable-ci', required=True, action='store_true')
    parser.add_argument('case', choices=('proxy', 'wintun'))
    parser.add_argument('--from-package', action='store_true')
    args = parser.parse_args()
    run(args.case, args.from_package)
