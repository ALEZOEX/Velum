#!/usr/bin/env python3
"""Prepare an empty, disposable AOSP 34 VelumLab for the hosted reboot and WG tests.

Run with python3 -IB inside the same private namespaces as the emulator and
test-android-peer.py. The enclosing job discards the entire AVD on any exit.
"""
import argparse
import json
import os
from pathlib import Path
import runpy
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


def guard():
    require(all(os.environ.get(key) == value for key, value in HOSTED.items()),
            'Requires the hosted Velum Android dispatch job')
    PEER['isolation']()  # Includes private PID, mount, user, network and ADB guards.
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


def install(apk):
    with zipfile.ZipFile(apk) as archive:
        manifest = archive.read('AndroidManifest.xml')
        require({'assets/flutter_assets/kernel_blob.bin', 'lib/x86_64/libvelum.so',
                 'lib/x86_64/libflutter.so'} <= set(archive.namelist())
                and any(all(name.encode(codec) in manifest for name in
                            ('app.velum', '.MainActivity', '.VelumVpnService'))
                        for codec in ('utf-8', 'utf-16le')), 'Expected a Velum x86_64 debug APK')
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
    return 'MOBILE' in links and 'WIFI' not in links


def wait_mobile():
    # An early "enable" may do nothing if data is already enabled. Only
    # rearm a stalled request on a still-empty, fully isolated guest.
    deadline = time.monotonic() + 60
    while not mobile_only():
        if time.monotonic() >= deadline:
            links = guard()
            require('WIFI' not in links, 'Guest Wi-Fi did not disconnect')
            if 'MOBILE' in links:
                return
            print('OBSERVED no uplinks, cycling guest data once', radio_state(), flush=True)
            try:
                shell('svc data disable')
                register_modem()
            finally:
                shell('svc data enable')
            LOCK['wait_until'](mobile_only, 60, 'Missing mobile-only guest network')
            return
        time.sleep(1)


def verify_mobile():
    # The SOCKS fixture is on the isolated loopback. A CONNECTED network
    # or a modem acknowledgement alone does not demonstrate a working path.
    before = LAB['counters']().get('eth0')
    require(before, 'Missing guest mobile interface')
    reply = shell('toybox nc -w 3 10.0.2.2 19080', data=b'\x05\x01\x00')
    after = LAB['counters']().get('eth0')
    require(reply == b'\x05\x00', 'Missing SOCKS greeting over mobile data')
    require(after and all(a > b for a, b in zip(after, before)) and mobile_only(),
            'Missing bidirectional traffic on the mobile-only guest network')


def prepare_uplinks():
    # Only the empty hosted AVD. A Wi-Fi connection may otherwise tear
    # down the idle cellular request before the handover test starts.
    guard()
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
            wait_mobile()
            verify_mobile()
        finally:
            shell('svc wifi enable')
        LOCK['wait_until'](lambda: {'WIFI', 'MOBILE'} <= guest_links().keys(), 60,
                           'Missing guest Wi-Fi or mobile data before APK installation')
    finally:
        print('OBSERVED modem before APK', radio_state(), flush=True)
    require({'WIFI', 'MOBILE'} <= guard().keys(), 'Guest uplinks changed before installation')
    print('PASS both emulated uplinks before APK installation', flush=True)


def run(apk):
    prepare_uplinks()
    print('Preparing empty hosted VelumLab', flush=True)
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
    args = parser.parse_args()
    try:
        run(args.apk)
    except (LAB['Failure'], PEER['Failure'], PEER['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except Exception as error:
        parser.exit(1, f'FAIL Android CI setup ({type(error).__name__})\n')
