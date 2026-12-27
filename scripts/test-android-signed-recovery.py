#!/usr/bin/env python3
"""Crash the signed VPN service twice without reopening the app.

Run python3 -uIB scripts/test-android-signed-recovery.py --disposable
--previous alpha5.apk --apk candidate.apk --preview 8 --policy normal
in a fresh private English AOSP 34 x86_64 VelumLab as for signed-vpn.
Keep 19080 free. Use a separate fresh guest for always-on and lockdown.
Discard the AVD on any exit. Does not verify continuous leak prevention,
SIGKILL, low memory eviction, or the initiator of an automatic restart.
"""
from pathlib import Path
import re
import runpy
import secrets
import subprocess
import threading
import time
import zipfile
import zlib

VPN = runpy.run_path(str(Path(__file__).with_name('test-android-signed-vpn.py')))
SIGNED, SUB, UPGRADE = VPN['SIGNED'], VPN['SUB'], VPN['UPGRADE']
LAB, PREP, ROUTES = VPN['LAB'], VPN['PREP'], VPN['ROUTES']
LOCK = PREP['LOCK']
require, shell, ui, tap = VPN['require'], VPN['shell'], VPN['ui'], VPN['tap']
peer = VPN['PEER']['peer']
POLICIES = {
    'normal': {(b'null', b'null'), (b'null', b'0')},
    'always-on': {(b'app.velum', b'0')},
    'lockdown': {(b'app.velum', b'1')},
}
BOOT = 'cat /proc/sys/kernel/random/boot_id'
PID = 'pidof app.velum || [ "$?" = 1 ]'
SERVICE = 'dumpsys activity services app.velum/.VelumVpnService'


def configure(policy):
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    SUB['import_file'](data=b'socks5://10.0.2.2:19080#VelumLab', first='VelumLab',
                       preview='Ссылки · новых профилей — 1 из 1')
    VPN['configure_dns']()
    UPGRADE['guard'](installed=True)
    tap(ui('Подключить VPN', 'VelumLab', unique=True))
    system, confirm = PREP['system_ui'], PREP['confirm']
    confirm(system('com.android.vpndialogs', 'Connection request', 'CANCEL',
                   resource='android:id/button1'), 'OK')
    confirm(system('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                   resource=':id/permission_allow_button'), 'Allow')
    LAB['active']('VelumLab')
    if policy == 'lockdown':
        PREP['enable_lockdown']()
    elif policy == 'always-on':
        shell('am start -W -a android.settings.VPN_SETTINGS', timeout=30)
        gear = system(PREP['SETTINGS'], 'Velum', 'Connected', resource=':id/settings_button')
        require(PREP['no_policy'](), 'Unexpected policy before Always-on')
        tap(gear)
        tap(system(PREP['SETTINGS'], 'Always-on VPN', 'Velum', 'Block connections without VPN'))
        LOCK['wait_until'](lambda: PREP['policy']() in POLICIES[policy], 20, 'Always-on missing')
    shell('input keyevent HOME')


def guest(policy, code):
    PREP['PEER']['isolation']()
    require(LAB['adb']('devices').strip().splitlines() ==
            [b'List of devices attached', b'emulator-5560\tdevice'], 'Unexpected devices')
    require(LOCK['policy']() in POLICIES[policy], 'Unexpected VPN policy')
    require(shell('getprop sys.boot_completed').strip() == b'1'
            and shell('getprop ro.product.cpu.abi').strip() == b'x86_64'
            and shell('pm list packages -3 -u').splitlines() == [b'package:app.velum']
            and shell('pm list packages --show-versioncode app.velum').splitlines() ==
            [f'package:app.velum versionCode:{code}'.encode()], 'Unexpected guest or package')
    boot = shell(BOOT).strip()
    match = re.fullmatch(rb'package:app\.velum uid:(1[0-9]{4})',
                         shell('pm list packages -U --user 0 app.velum').strip())
    require(re.fullmatch(rb'[0-9a-f-]{36}', boot) and match, 'Unexpected boot ID or package UID')
    return boot, int(match[1])


def process():
    pid = shell(PID).strip()
    require(not pid or re.fullmatch(rb'[1-9][0-9]*', pid), 'Ambiguous process')
    return pid


def owner(uid):
    # ActivityManager ties the VPN service to its live ProcessRecord. Check
    # the PID and Android u0aN UID against independent package and pid queries.
    pid = process()
    service = shell(SERVICE)
    records = re.findall(rb'(?m)^\s*app=ProcessRecord\{[0-9a-f]+ ([0-9]+):app\.velum/u0a([0-9]+)\}', service)
    require(pid and b'u0 app.velum/.VelumVpnService' in service
            and records == [(pid, str(uid - 10000).encode())], 'Unexpected Velum VPN service owner')
    return pid


def traffic(server, uid, previous=None):
    pid = owner(uid)
    identity, before = ROUTES['connection']()
    if previous:
        require(pid != previous[0] and identity[0] != previous[1][0], 'Stale process or VPN')
    for address in (LAB['IPV4'], LAB['IPV6']):
        server.nonce = secrets.token_hex(16).encode()
        LAB['http'](address, server.nonce)
    current, after = ROUTES['connection']()
    require(owner(uid) == pid and current == identity
            and all(a > b for a, b in zip(after, before, strict=True)),
            'VPN owner changed or TUN counters did not advance')
    return pid, identity


def recover(policy, previous, seconds=90):
    started = time.monotonic()
    last = None
    probed = False
    while True:
        pid = process()
        count = len(LAB['tunnels']())
        require(count <= 1, 'Multiple tunnels during recovery')
        network = LAB['uplinks']().get('VPN')
        elapsed = time.monotonic() - started
        if last != (pid, count, network):
            last = pid, count, network
            print(f'OBSERVED +{elapsed:.1f}s pid={pid.decode() or "absent"} tunnels={count} vpn={network}',
                  flush=True)
        require(elapsed <= seconds, 'No automatic replacement process and VPN within deadline')
        if pid != previous[0] and count == 0 and not probed and policy == 'lockdown':
            require(LOCK['policy']() in POLICIES[policy], 'Policy changed before TCP probe')
            result = LOCK['direct_tcp']()
            LOCK['require_denied'](result)
            require(LOCK['policy']() in POLICIES[policy], 'Policy changed during TCP probe')
            probed = True
            if not LAB['tunnels']():
                print('OBSERVED direct TCP denied between two no-TUN samples', flush=True)
            else:
                print('UNVERIFIED direct TCP denial without TUN, interface returned', flush=True)
        if pid and pid != previous[0] and count and network and network != previous[1][0]:
            if policy == 'lockdown' and not probed:
                print('UNVERIFIED direct TCP denial, missed no-TUN window', flush=True)
            return
        time.sleep(1)


def exercise(server, policy, code, interval):
    original = guest(policy, code)
    uid = original[1]
    previous = traffic(server, uid)
    for cycle in (1, 2):
        if cycle == 2:
            time.sleep(interval)
            require(traffic(server, uid) == previous, 'VPN changed between cycles')
        require(guest(policy, code) == original, 'Guest or UID changed before crash')
        require(owner(uid) == previous[0], 'Process changed before crash')
        # Never pass a sampled PID to am. It could have been reused.
        shell('am crash --user 0 app.velum')
        recover(policy, previous)
        require(guest(policy, code) == original, 'Guest or UID changed after crash')
        previous = traffic(server, uid, previous)
        require(guest(policy, code) == original, 'Guest or UID changed during probes')
        print(f'PASS {policy} crash {cycle} new service PID and VPN, fresh IPv4+IPv6 HTTP', flush=True)


def run(args):
    require(args.disposable and 0 <= args.interval <= 300, 'Requires --disposable and interval 0..300')
    PREP['guard'](disposable_local=True)
    apk, code = SIGNED['candidate'](args)
    require(peer.isolated(), 'Expected private loopback')
    with peer.Server(peer.SOCKS, peer.Peer) as server:
        server.nonce = secrets.token_hex(16).encode()
        thread = threading.Thread(target=server.serve_forever, args=(.1,))
        thread.start()
        try:
            UPGRADE['install'](apk, code, replace=False)
            configure(args.policy)
            print(f'OBSERVED signed versionCode={code} policy={args.policy} interval={args.interval}s',
                  flush=True)
            exercise(server, args.policy, code, args.interval)
        finally:
            server.shutdown()
            thread.join()


if __name__ == '__main__':
    parser = SIGNED['SIGNED']['signed_parser'](__doc__)
    parser.add_argument('--policy', choices=POLICIES, required=True)
    parser.add_argument('--interval', type=int, default=65, help='Seconds after first recovery (0..300)')
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], ROUTES['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
