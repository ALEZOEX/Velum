#!/usr/bin/env python3
"""Exercise an already configured disposable API 34 VelumLab with Lockdown.

Never write Android's secure settings or start an arbitrary VPN. The lab must
already route our two fixture addresses and have both emulated uplinks.
"""
import argparse
import runpy
import time
from pathlib import Path

lab = runpy.run_path(str(Path(__file__).with_name('test-android-vpn.py')))
require = lab['require']
shell = lab['shell']


def ready():
    lab['isolation']()
    lab['emulator']()
    require(shell('getprop ro.build.version.sdk').strip() == b'34', 'Expected Android 14')
    require(shell('id -u').strip() == b'2000', 'Expected the Android shell UID')
    require(shell('settings get secure always_on_vpn_app').strip() == b'app.velum'
            and shell('settings get secure always_on_vpn_lockdown').strip() == b'1',
            'First configure Always-on and Lockdown on this disposable AVD')


def both():
    lab['expect_tunnels'](1)
    for address in (lab['IPV4'], lab['IPV6']):
        lab['http'](address)


def wait_until(predicate, seconds, message):
    deadline = time.monotonic() + seconds
    while not predicate():
        require(time.monotonic() < deadline, message)
        time.sleep(1)


def outage():
    before = lab['uplinks']()
    require({'MOBILE', 'WIFI', 'VPN'} <= before.keys(), 'Expected both uplinks')
    try:
        shell('svc data disable')
        shell('svc wifi disable')
        wait_until(lambda: not {'WIFI', 'MOBILE'}.intersection(lab['uplinks']()), 35,
                   'Emulated uplinks still present')
        for address in (lab['IPV4'], lab['IPV6']):
            lab['http'](address, offline_tun=True)
        lab['expect_tunnels'](1)
    finally:
        lab['emulator']()
        shell('svc wifi enable')
        shell('svc data enable')

    def recovered():
        now = lab['uplinks']()
        return ('WIFI' in now and 'MOBILE' in now and now.get('VPN') == before['VPN']
                and now.get('under') == '[' + now['WIFI'] + ']')

    wait_until(recovered, 60, 'Expected Wi-Fi and the same VPN after recovery')
    both()
    print('PASS outage on both uplinks, same VPN after recovery', flush=True)


def crash():
    # am crash is a framework exception, deliberately distinct from force-stop.
    pid = shell('pidof app.velum').strip()
    require(pid.isdigit(), 'Expected one active Velum process')
    shell('am crash app.velum')
    wait_until(lambda: pid != shell('pidof app.velum || true').strip(), 15,
               'Original process did not exit')
    if not lab['tunnels']():
        # A timeout alone cannot distinguish Lockdown from a bad peer.
        result = shell('toybox nc -w 3 10.0.2.2 19080 2>&1 || true', data=b'\x05\x01\x00')
        require(b'Permission denied' in result, 'Missing Lockdown denial during outage')
        print('PASS direct TCP denied without TUN', flush=True)
    ready()
    wait_until(lambda: len(lab['tunnels']()) == 1, 90, 'No automatic TUN recovery after crash')
    both()
    print('PASS restart after application crash', flush=True)


def reopen():
    # Keep automatic restart as a separate assertion in crash(). Reopening
    # must also work if the OS has declined to restart the process.
    lab['expect_tunnels'](0)
    require(not shell('pidof app.velum || true').strip(), 'Expected the application to be stopped')
    shell('am start -n app.velum/.MainActivity --ez enable-software-rendering true')
    wait_until(lambda: len(lab['tunnels']()) == 1, 45, 'No TUN on reopening Velum')
    both()
    print('PASS selected profile on reopening with autoConnect enabled', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('scenario', choices=('handover', 'outage', 'crash', 'verify', 'reopen'))
    args = parser.parse_args()
    ready()
    if args.scenario == 'reopen':
        reopen()
        ready()
        return
    both()
    if args.scenario == 'handover':
        lab['cellular_cycle'](lab['NONCE'])
    elif args.scenario == 'outage':
        outage()
    elif args.scenario == 'crash':
        crash()
    ready()


if __name__ == '__main__':
    main()
