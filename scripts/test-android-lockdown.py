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
STOP_COMMANDS = {
    'stop-app': 'am stop-app --user 0 app.velum',
    'force-stop': 'am force-stop --user 0 app.velum',
}


def policy():
    lab['isolation']()
    lab['emulator']()
    require(shell('getprop ro.build.version.sdk').strip() == b'34', 'Expected Android 14')
    require(shell('id -u').strip() == b'2000', 'Expected the Android shell UID')
    require(shell('am get-current-user').strip() == b'0', 'Expected Android user 0')
    return (shell('settings get secure always_on_vpn_app').strip(),
            shell('settings get secure always_on_vpn_lockdown').strip())


def ready():
    require(policy() == (b'app.velum', b'1'),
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


def wait_restart(old_pid, seconds=90):
    # A lingering TUN alone does not prove that the restarted service owns it.
    # The CI driver checks that the boot ID changed before passing None.
    event = 'reboot' if old_pid is None else 'crash'
    started = time.monotonic()
    previous = None
    saw_process = False
    while True:
        current = shell('pidof app.velum || true').strip()
        require(not current or current.isdigit(), 'Expected at most one Velum process')
        alive = bool(current and current != old_pid)
        saw_process |= alive
        count = len(lab['tunnels']())
        elapsed = time.monotonic() - started
        if previous != (current, count):
            print(f'{event} +{elapsed:.1f}s newProcess={alive} tunnels={count}', flush=True)
            previous = (current, count)
        require(count <= 1, 'Multiple tunnels during recovery')
        reason = (f'Process seen but no automatic TUN recovery after {event}' if saw_process
                  else f'No replacement Velum process observed after {event}')
        require(elapsed <= seconds, reason)
        if alive and count == 1:
            return
        time.sleep(1)


def ready_networks():
    links = lab['uplinks']()
    return ({'WIFI', 'MOBILE', 'VPN'} <= links.keys() and links.get('under') == '[' + links['WIFI'] + ']')


def after_reboot():
    # The Android shell can read /proc/net/dev even on images that deny
    # route netlink dumps. An unreadable list is an error, never zero TUNs.
    wait_restart(None)
    wait_until(ready_networks, 60, 'Missing VPN on Wi-Fi with emulated mobile after reboot')
    ready()
    both()
    lab['expect_tunnels'](1)
    ready()


def direct_tcp():
    # Keep nc's status separate from failures of adb and the Android shell.
    return shell("toybox nc -w 3 10.0.2.2 19080 2>&1; printf '\\nNC=%s' \"$?\"",
                 data=b'\x05\x01\x00')


def require_denied(result):
    # Only the connect error from API 34 toybox counts. Reject stray output,
    # a failed command, a peer reply, a timeout or a missing exit status.
    output, marker, code = result.rpartition(b'\nNC=')
    require(marker and code == b'1' and output.splitlines() == [b'nc: connect: Permission denied'],
            'Missing explicit Lockdown denial')


def crash():
    # am crash is a framework exception, deliberately distinct from force-stop.
    pid = shell('pidof app.velum').strip()
    require(pid.isdigit(), 'Expected one active Velum process')
    shell('am crash app.velum')
    wait_until(lambda: pid != shell('pidof app.velum || true').strip(), 15,
               'Original process did not exit')
    tunnel_free = not lab['tunnels']()
    if tunnel_free:
        require_denied(direct_tcp())
        tunnel_free = not lab['tunnels']()
    ready()
    if tunnel_free:
        print('PASS direct TCP denied without TUN', flush=True)
    else:
        print('UNVERIFIED direct TCP denial: no tunnel-free window observed', flush=True)
    wait_restart(pid)
    both()
    print('PASS restart after application crash', flush=True)


def reopen():
    # Keep automatic restart as a separate assertion in crash(). Reopening
    # must also work if the OS has declined to restart the process.
    lab['expect_tunnels'](0)
    require(not shell('pidof app.velum || true').strip(), 'Expected the application to be stopped')
    open_gui()


def open_gui():
    shell('am start -n app.velum/.MainActivity --ez enable-software-rendering true')
    wait_until(lambda: len(lab['tunnels']()) == 1, 45, 'No TUN on reopening Velum')
    require(shell('pidof app.velum').strip().isdigit(), 'Expected one Velum process after reopening')
    both()
    print('PASS selected profile on reopening with autoConnect enabled', flush=True)


def stopped(scenario, exiting=None):
    # pidof returns 1 for no match. Do not mask command or transport failures.
    current = shell('pidof app.velum || [ "$?" = 1 ]').strip()
    require(not current or current.isdigit(), 'Expected at most one Velum process')
    count = len(lab['tunnels']())
    require(count <= 1, 'Multiple tunnels during user stop')
    if not current and not count:
        return True
    if exiting and current in (exiting, b''):
        return False  # The original process or its TUN may still be going away.
    print(f'OBSERVED {scenario} before GUI process={bool(current)} tunnels={count}', flush=True)
    raise lab['Failure']('UNVERIFIED user stop: process or TUN returned before reopening. '
                         'Android Always-on may have started it. Initiator unknown.')


def user_stop(scenario, seconds=30):
    ready()
    pid = shell('pidof app.velum').strip()
    require(pid.isdigit(), 'Expected one active Velum process')
    shell(STOP_COMMANDS[scenario])
    wait_until(lambda: stopped(scenario, pid), 15, 'Original process or TUN still present')
    print(f'OBSERVED {scenario} original process and TUN gone', flush=True)
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        time.sleep(1)
        stopped(scenario)

    ready()
    stopped(scenario)
    result = direct_tcp()
    ready()
    stopped(scenario)
    require_denied(result)
    print(f'PASS {scenario} no process or TUN observed for {seconds}s, direct TCP denied', flush=True)
    open_gui()


def forgotten():
    # Keep permission, Always-on and Lockdown independent. Losing the TUN
    # alone can also mean a crash with a pending framework restart.
    return (policy() == (b'null', b'0') and not lab['tunnels']()
            and shell('cmd appops get app.velum ACTIVATE_VPN').startswith(b'ACTIVATE_VPN: ignore;'))


def check_regrant():
    require(policy() == (b'null', b'0')
            and shell('cmd appops get app.velum ACTIVATE_VPN').startswith(b'ACTIVATE_VPN: allow;'),
            'Unexpected OS policy after new grant')


def revoke():
    """Destructive to the preconfigured guest only. Use a fresh clone afterwards."""
    ready()
    require(shell('cmd appops get app.velum ACTIVATE_VPN').startswith(b'ACTIVATE_VPN: allow;'),
            'Expected an existing VPN grant')
    tap, ui = lab['tap'], lab['wait_ui']
    settings = dict(system=True, package='com.android.settings', unique=True)
    consent = dict(system=True, package='com.android.vpndialogs', unique=True)
    shell('am start -W -a android.settings.VPN_SETTINGS', timeout=30)
    # Require exactly one settings gear and the expected owner on this AVD.
    tap(ui('Velum', 'Connected / Always on', resource=':id/settings_button', **settings))
    tap(ui('Forget VPN', 'Velum', 'Always-on VPN', **settings))
    confirm = ui('FORGET', 'Velum', 'DISMISS', resource='android:id/button2', **settings)
    require(lab['label'](confirm) == 'FORGET', 'Unexpected confirmation button')
    ready()
    tap(confirm)
    wait_until(forgotten, 20, 'Android did not revoke VPN and release the TUN')
    # The same shell and fixture must be able to negotiate SOCKS without a VPN.
    require(direct_tcp() == b'\x05\x00\nNC=0', 'Missing direct SOCKS reply after revocation')
    require(forgotten(), 'VPN returned during direct TCP control')
    print('PASS Settings revoked VPN, no TUN and both OS switches off', flush=True)

    # A cold start with autoConnect must not silently recover a revoked grant.
    shell(STOP_COMMANDS['force-stop'])
    shell('am start -W -n app.velum/.MainActivity', timeout=35)
    cancel = ui('Connection request', 'CANCEL', resource='android:id/button2', **consent)
    require(lab['label'](cancel) == 'CANCEL' and forgotten(), 'Unexpected VPN grant')
    tap(cancel)
    connect = ui('Подключить VPN', 'VPN выключен', 'Android не разрешил подключение VPN.',
                 'VelumLab', unique=True)
    require(forgotten(), 'VPN returned despite permission denial')
    print('PASS cancel leaves profile saved and tunnel off', flush=True)
    tap(connect)
    allow = ui('Connection request', 'OK', resource='android:id/button1', **consent)
    require(lab['label'](allow) == 'OK' and forgotten(), 'Unexpected consent state')
    tap(allow)
    lab['active']('VelumLab')
    check_regrant()
    both()
    check_regrant()
    print('PASS manual re-grant restores data without enabling system policies', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('scenario', choices=('handover', 'outage', 'crash', 'verify', 'after-reboot', 'reopen', 'revoke',
                                             *STOP_COMMANDS))
    args = parser.parse_args()
    ready()
    if args.scenario == 'after-reboot':
        after_reboot()
        return
    if args.scenario == 'reopen':
        reopen()
        ready()
        return
    both()
    if args.scenario == 'revoke':
        revoke()
        return
    if args.scenario == 'handover':
        lab['cellular_cycle'](lab['NONCE'])
    elif args.scenario == 'outage':
        outage()
    elif args.scenario == 'crash':
        crash()
    elif args.scenario in STOP_COMMANDS:
        user_stop(args.scenario)
    ready()


if __name__ == '__main__':
    main()
