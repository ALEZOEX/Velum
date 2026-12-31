"""Upgrade a pinned service to the Build job's verified Windows ZIP on an empty hosted VM."""
import argparse
from contextlib import ExitStack
import ctypes
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_runtime as runtime
from windows_runtime import require

SCRIPTS = Path(__file__).resolve().parents[1]
inspect = runpy.run_path(str(SCRIPTS / 'verify-windows-f12.py'))['inspect']
PREVIOUS_COMMIT = Path(__file__).with_name('windows-upgrade-baseline.txt').read_text(encoding='ascii').rstrip('\n')
IMAGES = ('velumd.exe', 'sing-box.exe', 'xray.exe')


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def scm_state():
    # Query the service and the actual listener independently. A process name
    # or a 200 on an occupied loopback port cannot identify the installed API.
    return runtime.powershell(r"""
        $service = Get-CimInstance Win32_Service -Filter "Name='Velum'"
        $owners = @()
        if ($service.ProcessId -gt 0) {
            $owners = @(Get-CimInstance Win32_Service -Filter "ProcessId=$($service.ProcessId)" |
                        ForEach-Object { $_.Name })
        }
        $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\Velum'
        $event = 'HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\Velum'
        $images = @(Get-CimInstance Win32_Process -Filter "Name='velumd.exe' OR Name='sing-box.exe' OR Name='xray.exe' OR Name='velum.exe'")
        $ports = @(Get-NetTCPConnection -State Listen | Where-Object LocalPort -eq 27841)
        @{
          registered = [bool]$service
          key = Test-Path -LiteralPath $key
          event = Test-Path -LiteralPath $event
          running = ($service.State -eq 'Running' -and $service.StartName -eq 'LocalSystem' -and
                     $service.StartMode -eq 'Auto' -and (Get-ItemPropertyValue -LiteralPath $key -Name Type) -eq 16 -and
                     (Get-ItemPropertyValue -LiteralPath $key -Name DelayedAutoStart) -eq 1)
          owners = $owners
          command = $service.PathName
          process = [int]$service.ProcessId
          images = @($images | ForEach-Object { @{ pid = [int]$_.ProcessId; path = $_.ExecutablePath } })
          listeners = @($ports | ForEach-Object { "$($_.LocalAddress)|$($_.OwningProcess)" })
        } | ConvertTo-Json -Depth 4 -Compress
    """)


def absent(state):
    return (all(state[key] is False for key in ('registered', 'key', 'event'))
            and state['images'] == [] and state['listeners'] == [])


def check_host():
    require(os.getenv('GITHUB_JOB') == 'windows-package-runtime'
            and os.getenv('VELUM_SCM_VM') == 'disposable-hosted', 'Requires the hosted ZIP SCM case')
    runtime.check_vm(from_package=True)
    data = runtime.powershell("""
        if ((Get-CimInstance Win32_OperatingSystem).Caption -notmatch 'Windows Server 2025') {
            throw 'Windows Server 2025 required'
        }
        [Environment]::GetFolderPath('CommonApplicationData') | ConvertTo-Json
    """)
    parent = Path(data)
    require(parent.is_absolute() and re.fullmatch('[a-zA-Z]:', parent.drive)
            and parent.resolve(strict=True) == parent, 'Unexpected service data location')
    inspect(parent, True)
    root = parent / 'Velum'
    try:
        root.lstat()
    except FileNotFoundError:
        require(absent(scm_state()), 'Existing SCM objects, process or API listener')
        return root
    raise RuntimeError('Existing service tree')


def check_images(directory, hashes):
    inspect(directory, True)
    require({p.name for p in directory.iterdir()} == set(IMAGES), 'Unexpected image directory')
    identities = []
    for name in IMAGES:
        path = directory / name
        info = inspect(path)
        require(info.st_ino and digest(path) == hashes[name] and os.path.samestat(info, inspect(path)),
                'Service executable mismatch')
        identities.append((info.st_dev, info.st_ino))
    return identities


def check_service(root, state, interface):
    daemon, core, xray = (root / 'bin' / name for name in IMAGES)
    command = subprocess.list2cmdline([daemon, '--service', 'run', '--core', core,
                                      '--token-file', root / 'token', '--xray', xray, '--interface', interface])
    pid = state['process']
    require(all(state[key] is True for key in ('registered', 'key', 'event', 'running'))
            and state['owners'] == ['Velum'] and state['command'] == command
            and type(pid) is int and 0 < pid <= 0xffffffff
            and state['images'] == [{'pid': pid, 'path': str(daemon)}]
            and state['listeners'] == [f'{runtime.LOOPBACK}|{pid}'],
            'Unexpected service registration, images or listener owner')


def retained(root, installed):
    # Only open token data after rejecting links, unexpected children and ACLs.
    info = inspect(root, True)
    expected = {'token', 'bin'} if installed else {'token'}
    require({p.name for p in root.iterdir()} == expected, 'Unexpected service tree')
    token = root / 'token'
    file = inspect(token)
    require(info.st_ino and file.st_ino and file.st_size == 65, 'Invalid service identities or token size')
    helper = str(SCRIPTS / 'tests/windows_service_acl.ps1').replace("'", "''")
    acl = runtime.powershell(f". '{helper}'\n" + r"""
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $root = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'Velum'
        $token = Join-Path $root 'token'
        Assert-ACL $root $true $false -Quiet
        Assert-ACL $token $false $true -Quiet
        $bin = Join-Path $root 'bin'
        if (Test-Path -LiteralPath $bin) {
            Assert-ACL $bin $true $false -Quiet
            foreach ($name in 'velumd.exe','sing-box.exe','xray.exe') {
                Assert-ACL (Join-Path $bin $name) $false $false -Quiet
            }
        }
        (Get-Acl -LiteralPath $token).Sddl | ConvertTo-Json
    """)
    require(isinstance(acl, str) and acl, 'Missing token ACL')
    again = inspect(token)
    require(os.path.samestat(again, file) and again.st_mtime_ns == file.st_mtime_ns
            and again.st_size == file.st_size, 'Credential changed before verification')
    value = token.read_bytes()
    require(re.fullmatch(rb'[0-9a-f]{64}\n', value), 'Unexpected credential format')
    # Never serialize or log this tuple, including failed comparisons.
    return (info.st_dev, info.st_ino, file.st_dev, file.st_ino, file.st_mtime_ns, acl, value[:-1].decode('ascii'))


def check_idle(token, state, observer):
    for headers in ({}, {'Authorization': 'Bearer ' + secrets.token_hex(32)}):
        client = http.client.HTTPConnection(runtime.LOOPBACK, runtime.API_PORT, timeout=10)
        try:
            client.request('GET', '/v1/status', headers=headers)
            require(client.getresponse().status == 401, 'Missing or wrong token was not rejected')
        finally:
            client.close()
    require(scm_state() == state and ctypes.windll.kernel32.WaitForSingleObject(observer, 0) == 258,
            'Listener owner changed before API authentication')
    status = runtime.api(token, 'status')
    require(status.get('serviceMode') == 'windows-service' and status.get('state') == 'disconnected'
            and status.get('engineState') == 'stopped' and status.get('connectionPending') is False
            and status.get('tunAllowed') is False and status.get('xrayAvailable') is True,
            'Expected the packaged service disconnected with Xray available and TUN disabled')


def file_time():
    # Windows FILETIME ticks since 1601, for comparison with GetProcessTimes.
    return time.time_ns() // 100 + 116444736000000000


def pin_process(processes, root, state, window, interface, *, terminate=False):
    check_service(root, state, interface)
    pid = state['process']
    # SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION. PROCESS_TERMINATE
    # only for the second handle on the verified ZIP process.
    kernel = ctypes.windll.kernel32
    kernel.OpenProcess.restype = ctypes.c_void_p
    process = ctypes.c_void_p(kernel.OpenProcess(0x101000 | int(terminate), False, pid))
    require(process, 'Cannot open ZIP service process with requested access')
    processes.callback(kernel.CloseHandle, process)
    image = ctypes.create_unicode_buffer(32768)
    size = ctypes.c_uint32(len(image))
    times = [ctypes.c_uint64() for _ in range(4)]
    require(kernel.GetProcessId(process) == pid
            and kernel.QueryFullProcessImageNameW(process, 0, image, ctypes.byref(size))
            and image.value == str(root / 'bin' / IMAGES[0])
            and kernel.GetProcessTimes(process, *(ctypes.byref(t) for t in times))
            and window[0] <= times[0].value <= window[1],
            'Unexpected process instance or creation time')
    require(kernel.WaitForSingleObject(process, 0) == 258, 'ZIP service instance no longer running')
    return process


def verify_restart(root, hashes, identities, original, initial, processes, observer, install_window, interface):
    # No target selection, process enumeration fallback, privilege adjustment,
    # service control or start command. Only the first install from the new ZIP.
    check_service(root, initial, interface)
    kernel = ctypes.windll.kernel32
    scm = ctypes.windll.advapi32
    for func in (kernel.CreateFileW, scm.OpenSCManagerW, scm.OpenServiceW):
        func.restype = ctypes.c_void_p

    with ExitStack() as stack:
        def keep(raw, close):
            require(raw and raw != ctypes.c_void_p(-1).value, 'Cannot pin ZIP service fixture')
            handle = ctypes.c_void_p(raw)
            stack.callback(close, handle)
            return handle

        # SC_MANAGER_CONNECT and SERVICE_QUERY_STATUS. Holding this handle
        # prevents deletion and re-registration under the same name.
        manager = keep(scm.OpenSCManagerW(None, None, 1), scm.CloseServiceHandle)
        service = keep(scm.OpenServiceW(manager, 'Velum', 4), scm.CloseServiceHandle)

        def status():
            # SERVICE_STATUS_PROCESS consists of nine DWORDs.
            fields = (ctypes.c_uint32 * 9)()
            needed = ctypes.c_uint32()
            require(scm.QueryServiceStatusEx(service, 0, fields, ctypes.sizeof(fields),
                                             ctypes.byref(needed)) and fields[0] == 16,
                    'Expected a dedicated service process')
            return fields[1], fields[7]  # current state, process ID

        # Deny rename/deletion and file writes through both process lifetimes.
        # OPEN_EXISTING, OPEN_REPARSE_POINT, BACKUP_SEMANTICS for directories.
        for path in (root, root / 'bin', root / 'token', *(root / 'bin' / name for name in IMAGES)):
            directory = path in (root, root / 'bin')
            inspect(path, directory)
            keep(kernel.CreateFileW(str(path), 0x80000000, 3 if directory else 1, None,
                                    3, 0x02200000, None), kernel.CloseHandle)

        def verify_fixture(state):
            require(retained(root, True) == original, 'Service credential changed during check')
            require(check_images(root / 'bin', hashes) == identities, 'Installed images replaced')
            require(scm_state() == state, 'Changed ZIP service or listener')

        verify_fixture(initial)
        pid = initial['process']
        # Reopen only this PID for termination. Both handles must name a
        # live process with the same PID at the final SCM ownership check.
        old = pin_process(stack, root, initial, install_window, interface, terminate=True)
        require(kernel.GetProcessId(observer) == pid and status() == (4, pid)
                and kernel.WaitForSingleObject(observer, 0) == 258
                and kernel.WaitForSingleObject(old, 0) == 258, 'Original service instance changed')
        start = file_time()
        require(kernel.TerminateProcess(old, 1) and kernel.WaitForSingleObject(old, 10000) == 0,
                'Could not confirm unexpected exit of the ZIP service')
        # The installed first recovery action has a five second delay.
        deadline = time.monotonic() + 30
        while True:
            current, pid = status()
            if current == 4 and pid != initial['process']:
                break
            require(current in (1, 2, 3, 4) and time.monotonic() < deadline,
                    'SCM did not restart the ZIP service')
            time.sleep(0.25)

        recovered = scm_state()
        require(recovered['process'] == pid, 'SCM restarted a different instance')
        new = pin_process(processes, root, recovered, (start, file_time()), interface)
        verify_fixture(recovered)
        require(status() == (4, pid) and kernel.WaitForSingleObject(new, 0) == 258,
                'Recovered service changed before authentication')
        check_idle(original[-1], recovered, new)
        verify_fixture(recovered)
        require(status() == (4, pid) and kernel.WaitForSingleObject(new, 0) == 258,
                'Recovered service changed during authentication')
        return recovered, new


def previous_package(temp, directory, hashes):
    # Only the daemon comes from the pinned checkout. Both installations
    # use the same verified ZIP engines so the comparison isolates the daemon.
    source = temp / 'velum-previous.exe'
    inspect(source)
    previous = digest(source)
    require(re.fullmatch('[0-9a-f]{40}', PREVIOUS_COMMIT) and os.getenv('VELUM_PREVIOUS_COMMIT') == PREVIOUS_COMMIT
            and previous == os.getenv('VELUM_PREVIOUS_SHA256') and previous != hashes[IMAGES[0]],
            'Expected the distinct pinned previous service')
    check_images(directory, hashes)
    package = temp / 'velum-previous'
    package.mkdir()
    for name in IMAGES:
        shutil.copyfile(source if name == IMAGES[0] else directory / name, package / name)
    expected = hashes | {IMAGES[0]: previous}
    check_images(package, expected)
    return package, expected


def installer(directory, hashes, action, interface=None, *, expect_refusal=False):
    check_images(directory, hashes)
    # The shipped PowerShell wrapper enables TUN. Use sibling discovery in
    # the packaged daemon instead. Never pass a credential on the command line.
    args = [directory / IMAGES[0], '--service', action]
    if interface:
        args.extend(['--interface', interface])
    result = subprocess.run(args, cwd=directory, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                            stderr=subprocess.PIPE if expect_refusal else subprocess.DEVNULL,
                            check=not expect_refusal, timeout=60)
    if expect_refusal:
        require(result.returncode == 1 and b'Velum service is already installed; no files were changed' in result.stderr,
                'Expected explicit in-place installation refusal')


def exercise(root, package, hashes, checks, interface, previous):
    original = None
    verified_previous = False
    removed = False
    try:
        stages = [('install', package, hashes), ('reinstall', package, hashes)]
        if previous is not None:
            stages.insert(0, ('previous', *previous))
        for phase, directory, expected in stages:
            if original is None:
                require(check_host() == root, 'Changed service data location')
            else:
                require(absent(scm_state()) and retained(root, False) == original,
                        'Unexpected service or changed recovery token before reinstall')
            removed = False
            started = file_time()
            installer(directory, expected, 'install', interface)
            install_window = (started, file_time())
            inspect(root, True)
            identities = check_images(root / 'bin', expected)
            state = scm_state()
            with ExitStack() as processes:
                observer = pin_process(processes, root, state, install_window, interface)
                current = retained(root, True)
                if original is None:
                    original = current
                try:
                    require(original == current, 'Service identity or credential changed during reinstall')
                    check_idle(original[-1], state, observer)
                    if phase == 'previous':
                        # Omit --interface deliberately. Refusal must leave the running
                        # instance and its explicit setting intact before removal.
                        initial, state = state, None
                        installer(package, hashes, 'install', expect_refusal=True)
                        require(scm_state() == initial and retained(root, True) == original
                                and check_images(root / 'bin', expected) == identities,
                                'In-place attempt changed the previous service')
                        check_idle(original[-1], initial, observer)
                        state = initial
                    else:
                        checks.append(f'{phase}: exact ZIP images, idle API with initial token and two HTTP 401 responses')
                    if phase == 'install':
                        # Any ambiguous recovery leaves the VM intact for disposal.
                        initial, state = state, None
                        state, observer = verify_restart(root, hashes, identities, original, initial,
                                                         processes, observer, install_window, interface)
                        checks.append('SCM automatically restarted the ZIP service: new process, idle API '
                                      'with initial token and two HTTP 401 responses')
                finally:
                    # Never stop an unknown or replaced service. The real uninstaller
                    # additionally pins the tree and rechecks SCM before deletion.
                    if state is not None:
                        require(scm_state() == state and retained(root, True) == original, 'Service changed during check')
                        require(check_images(root / 'bin', expected) == identities, 'Installed images replaced')
                        require(ctypes.windll.kernel32.WaitForSingleObject(observer, 0) == 258,
                                'Refusing to uninstall a replaced service process')
                        installer(directory, expected, 'uninstall')
                        if phase == 'previous':
                            require(ctypes.windll.kernel32.WaitForSingleObject(observer, 10000) == 0,
                                    'Previous service process survived uninstall')
                        deadline = time.monotonic() + 30
                        while not absent(scm_state()):
                            require(time.monotonic() < deadline, 'SCM, event source, process or listener survived removal')
                            time.sleep(0.5)
                        require(retained(root, False) == original, 'Expected only the original protected token')
                        removed = True
                        if phase == 'previous':
                            verified_previous = True
                        else:
                            checks.append(f'{phase}: verified uninstall with retained token')
    finally:
        # Never delete an unconfirmed partial install. The disposable VM is
        # discarded on failure. No recursive cleanup or registry edits.
        if removed:
            require(absent(scm_state()) and retained(root, False) == original, 'Refusing fixture cleanup')
            (root / 'token').unlink()
            root.rmdir()
    return verified_previous


def run():
    root = check_host()
    temp = Path(os.environ['RUNNER_TEMP']).resolve(strict=True)
    directory = temp / 'velum-windows-runtime'
    evidence = {'case': 'scm', 'commit': os.environ['GITHUB_SHA'], 'passed': False, 'checks': []}
    try:
        evidence['archive_sha256'] = runtime.stage_packaged_engines(temp, include_xray=True)
        hashes = {name: digest(directory / name) for name in IMAGES}
        evidence['sha256'] = hashes
        previous = previous_package(temp, directory, hashes)
        evidence['previous_commit'] = PREVIOUS_COMMIT
        evidence['previous_daemon_sha256'] = previous[1][IMAGES[0]]
        interface = runtime.powershell("""
            [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
                Where-Object { $_.NetworkInterfaceType -eq [Net.NetworkInformation.NetworkInterfaceType]::Loopback } |
                Select-Object -First 1 -ExpandProperty Name | ConvertTo-Json
        """)
        require(isinstance(interface, str) and interface.strip(), 'Missing loopback interface')
        before = runtime.snapshot()
        runtime.check_baseline(before)
        try:
            require(exercise(root, directory, hashes, evidence['checks'], interface, previous),
                    'Previous service checks did not complete')
            require(check_host() == root, 'Incomplete service cleanup')
        finally:
            runtime.wait_for_baseline(before)
        evidence['checks'].append('service tree absent, final routes, DNS and test adapter match baseline')
        evidence['upgrade_verified'] = True
        evidence['passed'] = True
    finally:
        with (temp / 'velum-runtime-scm.json').open('x', encoding='utf-8') as output:
            json.dump(evidence, output, indent=2)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--disposable-ci', required=True, action='store_true')
    parser.add_argument('--from-package', required=True, action='store_true')
    parser.parse_args()
    run()
