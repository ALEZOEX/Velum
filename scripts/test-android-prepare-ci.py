#!/usr/bin/env python3
"""Prepare an empty, disposable AOSP 34 VelumLab for the reboot and WG tests.

Run with python3 -IB inside the same private namespaces as the emulator and
test-android-peer.py. Discard the entire AVD on any exit. Hosted dispatch
is required unless explicitly preparing a fresh manual lab with
python3 -IB scripts/test-android-prepare-ci.py --disposable-local --apk /absolute/app-debug.apk
Use private TMPDIR/{home,avd} with HOME and ANDROID_AVD_HOME set accordingly.
Create VelumLab inside the PID namespace and boot without snapshots.
"""
import argparse
import json
import os
import re
from pathlib import Path
import runpy
import shutil
import subprocess
import time
import zipfile


HERE = Path(__file__).resolve().parent
LOCK = runpy.run_path(str(HERE / 'test-android-lockdown.py'))
PEER = runpy.run_path(str(HERE / 'test-android-wireguard-peer.py'))
LAB = LOCK['lab']
require, shell = LAB['require'], LAB['shell']
HOSTED = {
    'GITHUB_ACTIONS': 'true', 'RUNNER_ENVIRONMENT': 'github-hosted',
    'GITHUB_REPOSITORY': 'ALEZOEX/Velum', 'GITHUB_EVENT_NAME': 'workflow_dispatch',
    'RUNNER_OS': 'Linux', 'RUNNER_ARCH': 'X64',
}
SETTINGS = 'com.android.settings'
START = 'am start -n app.velum/.MainActivity'


def policy():
    return (shell('settings get secure always_on_vpn_app').strip(),
            shell('settings get secure always_on_vpn_lockdown').strip())


def no_policy():
    return policy() in ((b'null', b'null'), (b'null', b'0'))


def guest_links():
    links = LAB['uplinks']()
    require('VPN' not in links, 'Unexpected VPN before installation')
    return links


def local_environment(env, tmp):
    home = str(tmp / 'home')
    require(not any(key.startswith(('GITHUB_', 'RUNNER_', 'CI_', 'ADB', 'ANDROID_ADB_'))
                    or key in ('CI', 'ANDROID_SERIAL', 'ANDROID_SDK_HOME') for key in env)
            and env.get('HOME') == home and env.get('TMPDIR') == str(tmp)
            and env.get('ANDROID_AVD_HOME') == str(tmp / 'avd')
            and all(env.get(key, home) == home for key in ('ANDROID_USER_HOME', 'ANDROID_EMULATOR_HOME')),
            'Local preparation requires a private HOME and AVD, without CI or ADB overrides')


def local_processes(tmp, proc=Path('/proc')):
    sdk = Path(os.environ['ANDROID_HOME'])
    adb = (sdk / 'platform-tools/adb').resolve(strict=True)
    client = shutil.which('adb')
    require(sdk.is_absolute() and client and Path(client).samefile(adb),
            'Expected adb from the lab SDK')
    qemu = (sdk / 'emulator/qemu/linux-x86_64').resolve(strict=True)
    # Match the actual server and emulator console, not just process names.
    listeners = {int(row[1].split(':')[1], 16): f'socket:[{row[9]}]'
                 for line in (proc / 'net/tcp').read_text().splitlines()[1:]
                 if (row := line.split())[3] == '0A' and row[1].startswith('0100007F:')}
    found = []
    for process in proc.glob('[0-9]*'):
        try:
            exe = (process / 'exe').resolve(strict=True)
        except FileNotFoundError:
            continue  # Exited child.
        if exe == adb:
            kind = 'adb'
        elif exe.parent == qemu and exe.name in ('qemu-system-x86_64', 'qemu-system-x86_64-headless'):
            kind = 'emulator'
        else:
            continue
        require(process.stat().st_uid == os.geteuid()
                and all((process / 'ns' / ns).samefile(proc / 'self/ns' / ns)
                        for ns in ('pid', 'mnt', 'user', 'net')), 'Foreign lab process')
        env = dict(item.split('=', 1) for item in os.fsdecode((process / 'environ').read_bytes()).split('\0')
                   if '=' in item)
        local_environment(env, tmp)
        handles = set()
        for fd in (process / 'fd').iterdir():
            try:
                handles.add(os.readlink(fd))
            except FileNotFoundError:
                continue  # Transient file descriptor.
        port = 5037 if kind == 'adb' else 5560
        listener = listeners.get(port)
        require(listener in handles,
                f'Expected private ADB and emulator console listeners ({kind}, port {port}, '
                f'listener present={listener is not None})')
        if kind == 'emulator':
            images = {str(tmp / 'avd/VelumLab.avd' / name)
                      for name in ('userdata-qemu.img', 'userdata-qemu.img.qcow2')}
            require(images & handles,
                    'Emulator is not using the disposable userdata')
        found.append(kind)
    require(sorted(found) == ['adb', 'emulator'], 'Expected one private adb server and one SDK emulator')


def local_avd(tmp):
    avd = tmp / 'avd'
    guest = avd / 'VelumLab.avd'
    for path in (tmp, tmp / 'home', avd, guest):
        require(path.is_absolute() and path.resolve(strict=True) == path and path.is_dir()
                and path.stat().st_uid == os.geteuid() and not path.stat().st_mode & 0o077,
                'Expected private disposable directories')
    android = tmp / 'home/.android'
    require(not android.is_symlink() and not any((parent / 'adbkey').is_symlink()
            for parent in (tmp / 'home', android)), 'Refusing redirected ADB keys')
    require(set(avd.glob('*.ini')) == {avd / 'VelumLab.ini'} and set(avd.glob('*.avd')) == {guest},
            'Expected only VelumLab in the disposable AVD home')
    # Compare filesystem birth times with namespace init, at whole-second precision.
    boot = next(int(row.split()[1]) for row in Path('/proc/stat').read_text().splitlines()
                if row.startswith('btime '))
    ticks = int(Path('/proc/1/stat').read_text().rsplit(')', 1)[1].split()[19])
    started = boot + ticks // os.sysconf('SC_CLK_TCK')
    files = [avd / 'VelumLab.ini', guest / 'config.ini', guest / 'userdata-qemu.img']
    files.extend(guest.glob('userdata-qemu.img.qcow2'))
    files.extend(path for path in (tmp / 'home/adbkey', android / 'adbkey') if path.exists())
    require(all(path.is_file() and not path.is_symlink() and path.stat().st_nlink == 1
                and path.stat().st_uid == os.geteuid() for path in files),
            'Expected private AVD files')
    births = subprocess.check_output(['/usr/bin/stat', '-c', '%W', guest, *files], timeout=5).split()
    require(len(births) == 1 + len(files) and all(int(value) >= started for value in births),
            'Create VelumLab inside the fresh PID namespace')
    local_processes(tmp)


def guard(disposable_local=False, *, active_ping=False):
    if disposable_local:
        tmp = Path(os.environ.get('TMPDIR', ''))
        local_environment(os.environ, tmp)
    else:
        require(all(os.environ.get(key) == value for key, value in HOSTED.items()),
                'Requires the hosted Velum Android dispatch job')
    PEER['isolation'](active_ping=active_ping)  # Includes private PID, mount, user, network and ADB guards.
    if disposable_local:
        usb = Path('/dev/bus/usb')
        require(not usb.exists() or not any(usb.iterdir()), 'Hide USB devices in the lab mount namespace')
        local_avd(tmp)
    require(LAB['adb']('devices').strip().splitlines() ==
            [b'List of devices attached', b'emulator-5560\tdevice'],
            'Expected one online VelumLab emulator')
    LAB['emulator']()
    require(shell('id -u').strip() == b'2000' and shell('am get-current-user').strip() == b'0'
            and shell('getprop sys.boot_completed').strip() == b'1'
            and shell('getprop ro.build.version.sdk').strip() == b'34'
            and shell('getprop ro.product.cpu.abi').strip() == b'x86_64',
            'Expected Android shell on a booted API 34 x86_64 AVD with user 0')
    packages = set(shell('pm list packages -u').splitlines())
    require({b'package:android', b'package:com.android.settings', b'package:com.android.vpndialogs',
             b'package:com.android.permissioncontroller', b'package:com.android.documentsui'} <= packages
            and not packages.intersection({b'package:app.velum', b'package:com.google.android.gms'})
            and not shell('pm list packages -3 -u').strip(), 'Expected an empty AOSP image')
    require(no_policy() and not LAB['tunnels'](), 'Refusing to replace an existing VPN or policy')
    return guest_links()


def fixture():
    data = json.loads(LAB['profiles'](None)[0])
    data['settings']['autoConnect'] = True
    return json.dumps(data).encode()


def check_apk(apk):
    with zipfile.ZipFile(apk) as archive:
        manifest = archive.read('AndroidManifest.xml')
        require({'assets/flutter_assets/kernel_blob.bin', 'lib/x86_64/libvelum.so',
                 'lib/x86_64/libflutter.so'} <= set(archive.namelist())
                and any(all(name.encode(codec) in manifest for name in
                            ('app.velum', '.MainActivity', '.VelumVpnService'))
                        for codec in ('utf-8', 'utf-16le')), 'Expected a Velum x86_64 debug APK')


def install(apk):
    check_apk(apk)
    result = LAB['adb']('install', '-t', str(apk.resolve(strict=True)), timeout=120)
    require(b'Success' in result.splitlines()
            and shell('pm list packages -3 -u').splitlines() == [b'package:app.velum'],
            'Could not confirm a fresh Velum installation')
    shell("run-as app.velum sh -c 'umask 077; mkdir -p no_backup && "
          "test ! -e no_backup/profiles.json && test ! -e no_backup/vpn-session.json && "
          "cat >no_backup/profiles.json'", data=fixture())


def system_ui(package, *labels, resource=None, timeout=30):
    return LAB['wait_ui'](*labels, package=package, system=True, unique=True,
                          resource=resource, timeout=timeout)


def confirm(button, expected):
    require(LAB['label'](button).casefold() == expected.casefold(), 'Unexpected system action')
    LAB['tap'](button)


def consent():
    # autoConnect requests consent on the very first launch.
    shell(START)
    confirm(system_ui('com.android.vpndialogs', 'Connection request', 'CANCEL',
                      resource='android:id/button1', timeout=90), 'OK')
    confirm(system_ui('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                      resource=':id/permission_allow_button'), 'Allow')
    LAB['active']('VelumLab')
    require(shell('cmd appops get app.velum ACTIVATE_VPN').startswith(b'ACTIVATE_VPN: allow;')
            and b'android.permission.POST_NOTIFICATIONS: granted=true' in
            shell('dumpsys package app.velum'), 'Missing VPN or notification permission')
    LOCK['both']()


def enable_lockdown():
    shell('am start -W -a android.settings.VPN_SETTINGS', timeout=30)
    gear = system_ui(SETTINGS, 'Velum', 'Connected', resource=':id/settings_button')
    require(no_policy(), 'VPN policy changed during setup')
    LAB['tap'](gear)
    LAB['tap'](system_ui(SETTINGS, 'Always-on VPN', 'Velum', 'Block connections without VPN'))
    LOCK['wait_until'](lambda: policy() == (b'app.velum', b'0'), 20, 'Always-on was not enabled')
    LAB['tap'](system_ui(SETTINGS, 'Block connections without VPN', 'Velum', 'Always-on VPN'))
    # AOSP 34 ConfirmLockdownFragment. Never approve replacing a different VPN.
    action = system_ui(SETTINGS, 'Require VPN connection?', resource='android:id/button1')
    require(policy() == (b'app.velum', b'0'), 'Unexpected VPN owner or Lockdown state')
    confirm(action, 'Turn on')
    LOCK['wait_until'](lambda: policy() == (b'app.velum', b'1'), 20, 'Lockdown was not enabled')


def sim_ready():
    return shell('getprop gsm.sim.state').strip() in (b'READY', b'LOADED')


def radio_state():
    # Filter inside the guest, then emit only fixed categories. Never print
    # subscription IDs, phone numbers, operator details or dumpsys text.
    ready = sim_ready()
    service = shell('getprop gsm.network.type').strip().lower() not in (b'', b'unknown')
    devices = shell('cat /proc/net/dev')
    registry = shell("dumpsys telephony.registry | "
                     "grep -E '^ *m(IsDataEnabled|DataConnectionState|ActiveDataSubId)=' || true")
    fields = dict(line.strip().split(b'=', 1) for line in registry.splitlines() if b'=' in line)
    sub_id = fields.get(b'mActiveDataSubId', b'')
    active = 'yes' if sub_id.isdigit() else 'no' if sub_id == b'-1' else 'unknown'
    enabled = {b'true': 'yes', b'false': 'no'}.get(fields.get(b'mIsDataEnabled'), 'unknown')
    # Android DATA_UNKNOWN (-1) is a real observation. Distinguish it
    # from a missing registry field without exposing any raw values.
    states = {b'-1': 'uninitialized', b'0': 'disconnected', b'1': 'connecting', b'2': 'connected',
              b'3': 'suspended', b'4': 'disconnecting', b'5': 'handover'}
    state = states.get(fields.get(b'mDataConnectionState'), 'unknown')
    if b'mDataConnectionState' not in fields:
        state = 'missing'
    # Packet registration can succeed even when no Internet data call
    # was established. Match only the registration code, never the operator.
    registration = shell("dumpsys telephony.registry | "
                         "grep -E '^ *mServiceState=' | grep -oE 'mDataRegState=[0-9]+' || true")
    packet = {b'mDataRegState=0': 'in-service', b'mDataRegState=1': 'out-of-service',
              b'mDataRegState=2': 'emergency', b'mDataRegState=3': 'off'}.get(
                  registration.strip(), 'unknown')
    return (f"simReady={ready} hasRadio={service} ethernet={b'eth0:' in devices} "
            f"activeSubscription={active} dataEnabled={enabled} dataState={state} packetRegistration={packet}")


def register_modem():
    # Request a home network on the disposable emulator console. A console
    # acknowledgement alone never counts as a working Android uplink.
    for kind in ('voice', 'data'):
        status = LAB['adb']('emu', 'gsm', kind, 'home').splitlines()
        require(status and status[-1].strip() == b'OK', 'Guest modem could not register ' + kind)


def mobile_only():
    links = guest_links()
    return links.get('MOBILE') if 'WIFI' not in links else None


class EmptyModemStalled(LAB['Failure']):
    """The SIM registered but an empty AVD never initialized data."""


def registration_only(state):
    return {'simReady=True', 'hasRadio=True', 'ethernet=True', 'activeSubscription=yes',
            'dataEnabled=yes', 'dataState=uninitialized', 'packetRegistration=in-service'} <= set(state.split())


def wait_mobile(disposable_local=False):
    # An early "enable" may do nothing if data is already enabled. Only
    # rearm a stalled request on a still-empty, fully isolated guest.
    deadline = time.monotonic() + 60
    while not (network := mobile_only()):
        if time.monotonic() >= deadline:
            links = guard(disposable_local)
            require('WIFI' not in links, 'Guest Wi-Fi did not disconnect')
            if 'MOBILE' in links:
                return links['MOBILE']
            before = radio_state()
            print('OBSERVED no uplinks, cycling guest data once', before, flush=True)
            try:
                shell('svc data disable')
                register_modem()
            finally:
                shell('svc data enable')
            retry_deadline = time.monotonic() + 60
            while not (network := mobile_only()):
                if time.monotonic() >= retry_deadline:
                    if registration_only(before) and registration_only(radio_state()):
                        raise EmptyModemStalled('Missing mobile-only guest network after registration')
                    raise LAB['Failure']('Missing mobile-only guest network')
                time.sleep(1)
            return network
        time.sleep(1)
    return network


def verify_mobile(network, disposable_local=False):
    # CONNECTED may precede a usable route to the isolated loopback.
    # direct_tcp preserves nc's exit status separately from adb failures.
    pending = {
        b'nc: connect: Network is unreachable': 'network-unreachable',
        b'nc: connect: No route to host': 'no-route',
        b'nc: connect: Connection timed out': 'connect-timeout',
        b'nc: Timeout': 'timeout',
    }
    deadline = time.monotonic() + 30
    while True:
        # A newly registered network can disappear on the next sample.
        # Confirm the same network ID before starting each fresh measurement.
        require(time.monotonic() < deadline, 'Mobile SOCKS path did not become ready')
        time.sleep(1)
        links = guard(disposable_local)
        require(not {'WIFI', 'VPN'}.intersection(links), 'Guest uplinks changed before SOCKS probe')
        require(time.monotonic() < deadline, 'Mobile SOCKS path did not become ready')
        current = links.get('MOBILE')
        if not current or current != network:
            network = current
            continue
        before = LAB['counters']().get('eth0')
        require(before, 'Missing guest mobile interface')
        reply, marker, code = LOCK['direct_tcp']().rpartition(b'\nNC=')
        after = LAB['counters']().get('eth0')
        require(after, 'Missing guest mobile interface after SOCKS probe')
        links = guest_links()
        require('WIFI' not in links, 'Guest Wi-Fi returned during SOCKS probe')
        network = links.get('MOBILE')
        require(marker, 'Missing mobile SOCKS probe status')
        if code == b'0':
            require(reply == b'\x05\x00', 'Missing SOCKS greeting over mobile data')
            require(all(a > b for a, b in zip(after, before)),
                    'Missing bidirectional traffic on the mobile-only guest network')
            if network == current:
                return
            print('OBSERVED mobile network changed during SOCKS probe', flush=True)
            continue
        error = reply.removesuffix(b'\n')
        reason = pending.get(error) if code == b'1' else None
        if not reason:
            category = {b'nc: connect: Permission denied': 'permission-denied',
                        b'nc: connect: Connection refused': 'connection-refused'}.get(error, 'unexpected-nc-result')
            raise LAB['Failure']('Mobile SOCKS probe failed: ' + category)
        print('OBSERVED mobile SOCKS path pending', reason, flush=True)


def prepare_hosted_handoff():
    # Unlike the debug suite, the signed runner starts without a SOCKS
    # server. verify_mobile() needs its greeting before we can install the
    # APK. Close this listener before any traffic is attributed to XHTTP.
    guard()
    routes = runpy.run_path(str(HERE / 'test-android-route-peer.py'))
    with routes['route_peer']():
        prepare_uplinks()


def prepare_uplinks(disposable_local=False):
    try:
        prepare_empty_guest(disposable_local)
    except EmptyModemStalled:
        # A registered AOSP modem can stay at DATA_UNKNOWN even after a
        # data cycle. Reboot only a still-empty, revalidated test guest.
        # Never retry traffic failures, app tests or a second boot failure.
        if 'MOBILE' in guard(disposable_local) or not registration_only(radio_state()):
            raise
        print('OBSERVED registered modem with no data after cycle, restarting empty guest once', flush=True)
        reboot_empty_guest(disposable_local)
        prepare_empty_guest(disposable_local)


def reboot_empty_guest(disposable_local):
    boot_id = 'cat /proc/sys/kernel/random/boot_id'
    pattern = rb'[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}'
    previous = shell(boot_id).strip()
    require(re.fullmatch(pattern, previous), 'Missing initial guest boot ID')
    guard(disposable_local)
    LAB['adb']('reboot')

    def restarted():
        try:
            current = shell(boot_id, timeout=5).strip()
            return (current != previous and re.fullmatch(pattern, current)
                    and shell('getprop sys.boot_completed', timeout=5).strip() == b'1')
        except (LAB['Failure'], subprocess.TimeoutExpired):
            return False  # adbd may not yet be back online.

    LOCK['wait_until'](restarted, 180, 'Missing distinct boot ID for empty AVD')
    guard(disposable_local)
    shell('input keyevent KEYCODE_WAKEUP')
    shell('wm dismiss-keyguard')


def prepare_empty_guest(disposable_local):
    # Only the empty disposable AVD. A Wi-Fi connection may otherwise tear
    # down the idle cellular request before the handover test starts.
    guard(disposable_local)
    print('OBSERVED modem at boot', radio_state(), flush=True)
    LOCK['wait_until'](sim_ready, 30, 'Guest SIM did not become ready')
    register_modem()
    shell('settings put global mobile_data_always_on 1')
    require(shell('settings get global mobile_data_always_on').strip() == b'1',
            'Could not request an always-on emulated modem')

    # A ready SIM and eth0 do not imply a connected cellular network.
    # Establish it as the sole uplink of the empty guest first. Do not
    # reset radios or retry a handover once Velum owns the VPN.
    try:
        try:
            shell('svc wifi disable')
            shell('svc data enable')
            network = wait_mobile(disposable_local)
            verify_mobile(network, disposable_local)
        finally:
            shell('svc wifi enable')
        LOCK['wait_until'](lambda: {'WIFI', 'MOBILE'} <= guest_links().keys(), 60,
                           'Missing guest Wi-Fi or mobile data before APK installation')
    finally:
        print('OBSERVED modem before APK', radio_state(), flush=True)
    require({'WIFI', 'MOBILE'} <= guard(disposable_local).keys(), 'Guest uplinks changed before installation')
    print('PASS both emulated uplinks before APK installation', flush=True)


def run(apk, disposable_local=False):
    if disposable_local:
        require(apk.is_absolute() and apk.is_file() and not apk.is_symlink() and apk.suffix == '.apk',
                'Expected an absolute local debug APK file')
        check_apk(apk)
    prepare_uplinks(disposable_local)
    print('Preparing empty local VelumLab' if disposable_local else 'Preparing empty hosted VelumLab', flush=True)
    install(apk)
    consent()
    enable_lockdown()
    shell(START)
    LAB['active']('VelumLab')
    LOCK['wait_until'](LOCK['ready_networks'], 60, 'Expected Wi-Fi VPN with mobile data available')
    LOCK['both']()
    LOCK['ready']()
    shell("run-as app.velum sh -c 'test -s no_backup/vpn-session.json'")
    print('PASS VelumLab VPN consent, notifications, Always-on, Lockdown and dual-stack HTTP', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--disposable-local', action='store_true',
                        help='confirm a fresh, isolated manual VelumLab that will be discarded on exit')
    args = parser.parse_args()
    try:
        run(args.apk, args.disposable_local)
    except (LAB['Failure'], PEER['Failure'], PEER['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except Exception as error:
        parser.exit(1, f'FAIL Android CI setup ({type(error).__name__})\n')
