"""Recover a signed VPN after two crashes or one disposable AVD reboot.

Run python3 -uIB scripts/test-android-signed-recovery.py --disposable
--previous alpha5.apk --apk candidate.apk --preview 8 --policy normal
in a fresh private English AOSP 34 x86_64 VelumLab as for signed-vpn.
Keep 19080 free. Use a separate fresh guest for always-on and lockdown.
Default is am crash. For SIGKILL add --sigkill --ndk "$NDK" with a trusted
local NDK and a userdebug guest with su and pidfd support. For a separate
local test of the official build use --reboot-only with always-on or
lockdown. Never opens or unlocks the UI after the reboot. Discard the AVD
on any exit. Does not verify continuous leak prevention, low memory eviction,
or the initiator of an automatic restart.
"""
import hashlib
import os
import re
import runpy
import secrets
import subprocess
import tempfile
import threading
import time
import xml.etree.ElementTree as ET
import zipfile
import zlib
from pathlib import Path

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
LAB_ERRORS = (LAB['Failure'], SIGNED['LAB']['Failure'], ROUTES['LAB']['Failure'],
              PREP['LAB']['Failure'], PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure'])


class StalledVPN(LAB['Failure']):
    """The original process and VPN are still behind Android's crash dialog."""


class ClosedVPN(LAB['Failure']):
    """Close app was confirmed but the process and tunnel did not restart."""


# Open the pidfd BEFORE reading procfs. If the task disappears during
# validation, the descriptor cannot be redirected to a recycled PID.
KILL_SOURCE = r"""
#if !defined(__ANDROID__) || !defined(__x86_64__) || __ANDROID_API__ != 34
#error Only for the API 34 x86_64 Android lab
#endif
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

static int velum(int pid, unsigned uid) {
    char path[64], line[256], name[sizeof("app.velum")];
    snprintf(path, sizeof(path), "/proc/%d/status", pid);
    FILE *status = fopen(path, "r");
    if (!status) return 0;
    int match = 0;
    while (fgets(line, sizeof(line), status)) {
        unsigned r, e, s, fs;
        if (sscanf(line, "Uid: %u %u %u %u", &r, &e, &s, &fs) == 4) {
            match = r == uid && e == uid && s == uid && fs == uid;
            break;
        }
    }
    fclose(status);
    if (!match) return 0;
    snprintf(path, sizeof(path), "/proc/%d/cmdline", pid);
    FILE *cmd = fopen(path, "r");
    if (!cmd) return 0;
    match = fread(name, 1, sizeof(name), cmd) == sizeof(name)
            && !memcmp(name, "app.velum", sizeof(name));
    fclose(cmd);
    return match;
}

int main(int argc, char **argv) {
    if (argc != 3 || getuid() != 0 || geteuid() != 0) return 1;
    char *end;
    long pid = strtol(argv[1], &end, 10);
    if (*end || pid <= 1 || pid > 4194304) return 2;
    long uid = strtol(argv[2], &end, 10);
    if (*end || uid < 10000 || uid > 19999) return 3;
    int fd = syscall(SYS_pidfd_open, pid, 0);
    if (fd < 0) return 4;
    if (!velum(pid, uid)) return 5;
    if (syscall(SYS_pidfd_send_signal, fd, SIGKILL, NULL, 0)) return 6;
    struct pollfd task = {.fd = fd, .events = POLLIN};
    if (poll(&task, 1, 5000) != 1 || !(task.revents & POLLIN)) return 7;
    printf("SIGKILL %ld %ld exited\n", pid, uid);
    return 0;
}
"""


def kill_fixture(ndk):
    require(shell('getprop ro.build.type').strip() == b'userdebug'
            and shell('getprop ro.debuggable').strip() == b'1', 'Requires AOSP userdebug')
    boot = shell(BOOT).strip()
    require(re.fullmatch(rb'[0-9a-f-]{36}', boot), 'Unexpected boot ID')
    clang = ndk / 'toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android34-clang'
    with tempfile.TemporaryDirectory() as tmp:
        probe = Path(tmp) / 'probe'
        subprocess.run([clang, '-std=c17', '-O2', '-Werror', '-Wall', '-Wextra',
                        '-x', 'c', '-', '-o', probe], input=KILL_SOURCE.encode(),
                       check=True, timeout=60)
        return boot, probe.read_bytes()


def sigkill(fixture, original, pid, *, hosted=False):
    boot, data = fixture
    uid = original[1]
    require(boot == original[0] and 10000 <= uid <= 19999 and 1 < int(pid) <= 4194304,
            'Guest changed or unexpected SIGKILL target')
    if hosted:
        # The hosted AVD lives outside TMPDIR. Recheck the dispatch and
        # namespace guards here, since the guest now contains Velum.
        require(all(os.environ.get(key) == value for key, value in PREP['HOSTED'].items()),
                'Requires the hosted Velum Android dispatch job')
        PREP['PEER']['isolation']()
    else:
        PREP['local_avd'](Path(os.environ['TMPDIR']))
    require(shell(f'pm list packages -U --uid {uid} --user 0').splitlines() ==
            [f'package:app.velum uid:{uid}'.encode()], 'Unexpected package for UID')
    # One ADB session, fixed command and private random file. Recheck the
    # original guest before writing anything or invoking guest-only su.
    path = '/data/local/tmp/velum-recovery-' + secrets.token_hex(16)
    digest = hashlib.sha256(data).hexdigest()
    command = f"""
set -e
[ "$(id -u)" = 2000 ]
[ "$(getprop ro.kernel.qemu)" = 1 ]
[ "$(getprop ro.boot.qemu.avd_name)" = VelumLab ]
[ "$(getprop ro.build.version.sdk)" = 34 ]
[ "$(getprop ro.product.cpu.abi)" = x86_64 ]
[ "$(getprop ro.build.type)" = userdebug ]
[ "$(getprop ro.debuggable)" = 1 ]
[ "$(am get-current-user </dev/null)" = 0 ]
[ "$({BOOT})" = {boot.decode()} ]
umask 077
set -C
cat > {path}
trap 'rm -f {path}' EXIT
sum=$(sha256sum {path})
[ "${{sum%% *}}" = {digest} ]
chmod 700 {path}
[ "$(pidof app.velum)" = {int(pid)} ]
su 0 {path} {int(pid)} {uid}
"""
    result = shell(command, data=data)
    require(result == f'SIGKILL {int(pid)} {uid} exited\n'.encode(),
            'Unconfirmed SIGKILL or process exit')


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


def crash_dialog():
    # Keep the hierarchy private. Only return fixed states and a verified target.
    path = f'/data/local/tmp/velum-crash-{secrets.token_hex(16)}.xml'
    try:
        xml = shell(f'uiautomator dump {path} >/dev/null && cat {path}; rm -f {path}')
        root = ET.fromstring(xml)
    except (ET.ParseError, ValueError, LookupError, LAB['Failure'], OSError, subprocess.SubprocessError):
        return 'unavailable', None
    if root.tag != 'hierarchy' or len(root) != 1 or root[0].tag != 'node':
        return 'unavailable', None
    nodes = list(root.iter('node'))
    titles = [n for n in nodes if n.get('resource-id') == 'android:id/alertTitle']
    buttons = [n for n in nodes if n.get('resource-id') == 'android:id/aerr_close']
    if (any(n.get('package') != 'android' for n in nodes)
            or len(titles) != 1 or titles[0].get('text') != 'Velum keeps stopping'
            or len(buttons) != 1 or buttons[0].get('text') != 'Close app'):
        return 'unmatched', None
    button = buttons[0]
    if button.get('clickable') != 'true':
        return 'not-ready', None
    try:
        return 'velum-close', LAB['control_center'](button)
    except (LAB['Failure'], ValueError):
        return 'not-ready', None


def acknowledge_dialog(policy, code, original, pid, target, deadline):
    PREP['local_avd'](Path(os.environ['TMPDIR']))
    require(guest(policy, code) == original, 'Guest or UID changed before Close app')
    require(crash_dialog()[1] == target, 'Crash dialog changed before Close app')
    require(time.monotonic() <= deadline, 'Deadline expired before Close app')
    x, y = target
    # Recheck the guest and pending process in the very session that taps.
    shell(f"""
set -e
[ "$(id -u)" = 2000 ]
[ "$(getprop ro.kernel.qemu)" = 1 ]
[ "$(getprop ro.boot.qemu.avd_name)" = VelumLab ]
[ "$(getprop ro.build.version.sdk)" = 34 ]
[ "$(am get-current-user </dev/null)" = 0 ]
[ "$({BOOT})" = {original[0].decode()} ]
[ "$(pidof app.velum)" = {int(pid)} ]
input tap {x} {y}
""")
    print('OBSERVED system Close app confirmation sent once, not autonomous', flush=True)


def probe_stalled(server, policy, code, original, previous):
    """Sample the old tunnel after the deadline, without dismissing the dialog."""
    try:
        uid = original[1]
        require(guest(policy, code) == original and owner(uid) == previous[0]
                and ROUTES['connection']()[0] == previous[1], 'Session changed before probe')
        require(traffic(server, uid) == previous and guest(policy, code) == original
                and crash_dialog()[0] == 'velum-close', 'Session or dialog changed during probe')
    except LAB_ERRORS + (OSError, ValueError, subprocess.SubprocessError):
        print('UNVERIFIED original VPN traffic during crash dialog', flush=True)
        return
    print('OBSERVED original VPN served fresh IPv4+IPv6 HTTP during crash dialog, no restart', flush=True)


def probe_reopen(server, policy, code, original, previous):
    """Check a user's next step separately, after the restart has already failed."""
    def idle():
        links = LAB['uplinks']()
        return bool({'WIFI', 'MOBILE'} & links.keys()) and 'VPN' not in links and not LAB['tunnels']()

    try:
        require(guest(policy, code) == original and idle() and not process(), 'Unexpected session')
        shell('am start -W -n app.velum/.MainActivity', timeout=45)
        connect = ui('Подключить VPN', 'VPN выключен', 'VelumLab', unique=True, timeout=45)
        pid = process()
        require(pid and pid != previous[0] and guest(policy, code) == original and idle(),
                'Unexpected state before manual reconnect')
        tap(connect)
        LAB['active']('VelumLab')
        current = traffic(server, original[1], previous)
        require(current[0] == pid and guest(policy, code) == original, 'Changed session after reconnect')
    except LAB_ERRORS + (OSError, ValueError, subprocess.SubprocessError):
        print('UNVERIFIED manual reconnect after Close app', flush=True)
        return
    print('OBSERVED manual reconnect using saved profile, new VPN and fresh IPv4+IPv6 HTTP', flush=True)


def recover(policy, previous, seconds=90, *, confirmation=None):
    started = time.monotonic()
    last = None
    tap_sent = False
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
        if elapsed > seconds:
            state, _ = crash_dialog()
            status = 'original' if pid == previous[0] else ('replacement' if pid else 'absent')
            reason = ('No automatic replacement process and VPN within deadline' if not confirmation
                      else 'No replacement process and VPN within confirmation test deadline')
            stalled = (not confirmation and pid == previous[0] and count == 1
                       and network == previous[1][0] and state == 'velum-close')
            failure = StalledVPN if stalled else LAB['Failure']
            if tap_sent and not pid and count == 0 and not network and state == 'unmatched':
                failure = ClosedVPN
            raise failure(f'{reason}. process={status} systemDialog={state} tapSent={tap_sent}')
        if confirmation and not tap_sent and pid == previous[0]:
            _, target = crash_dialog()
            if target:
                acknowledge_dialog(policy, *confirmation, pid, target, started + seconds)
                tap_sent = True
                continue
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
            require(not confirmation or tap_sent, 'Recovery without required Close app confirmation')
            if policy == 'lockdown' and not probed:
                print('UNVERIFIED direct TCP denial, missed no-TUN window', flush=True)
            return
        time.sleep(1)


def exercise(server, policy, code, interval, *, fixture=None, hosted=False, acknowledge=False, reopen=False):
    mode = 'SIGKILL' if fixture else 'crash'
    original = guest(policy, code)
    uid = original[1]
    previous = traffic(server, uid)
    for cycle in (1, 2):
        if cycle == 2:
            time.sleep(interval)
            require(traffic(server, uid) == previous, 'VPN changed between cycles')
        confirmation = (code, original) if acknowledge and cycle == 2 else None
        if confirmation:
            require(crash_dialog()[0] == 'unmatched', 'Expected no crash dialog before second crash')
        require(guest(policy, code) == original, 'Guest or UID changed before crash')
        require(owner(uid) == previous[0], 'Process changed before crash')
        if fixture:
            sigkill(fixture, original, previous[0], hosted=hosted)
        else:
            shell('am crash --user 0 app.velum')
        try:
            recover(policy, previous, confirmation=confirmation)
        except StalledVPN:
            # Even a successful data sample cannot satisfy the restart check.
            probe_stalled(server, policy, code, original, previous)
            raise
        except ClosedVPN:
            if confirmation and reopen:
                probe_reopen(server, policy, code, original, previous)
            raise
        require(guest(policy, code) == original, 'Guest or UID changed after crash')
        previous = traffic(server, uid, previous)
        require(guest(policy, code) == original, 'Guest or UID changed during probes')
        if confirmation:
            require(crash_dialog()[0] == 'unmatched', 'Could not confirm crash dialog dismissal')
        detail = ' (Close app confirmation required, not autonomous)' if confirmation else ''
        print(f'PASS {policy} {mode} {cycle}{detail} new service PID and VPN, fresh IPv4+IPv6 HTTP', flush=True)


def reboot(server, policy, code):
    """Keep the loopback peer alive, require a new boot and fresh payloads."""
    def local_guest():
        PREP['local_avd'](Path(os.environ['TMPDIR']))
        usb = Path('/dev/bus/usb')
        require(not usb.exists() or not any(usb.iterdir()), 'Hide USB devices in the lab')
        identity = guest(policy, code)
        LAB['emulator']()
        require(shell('id -u').strip() == b'2000' and shell('am get-current-user').strip() == b'0'
                and shell('getprop ro.build.version.sdk').strip() == b'34',
                'Expected Android shell on API 34 with user 0')
        require(shell(f'pm list packages -U --uid {identity[1]} --user 0').splitlines() ==
                [f'package:app.velum uid:{identity[1]}'.encode()], 'Expected a private Velum UID')
        return identity

    pattern = rb'[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}'
    original, uid = local_guest()
    require(re.fullmatch(pattern, original), 'Missing initial boot ID')
    pid, _ = traffic(server, uid)
    require(local_guest() == (original, uid) and owner(uid) == pid, 'Guest changed before reboot')
    LAB['adb']('reboot')

    def restarted():
        try:
            current = shell(BOOT, timeout=5).strip()
            return (current != original and re.fullmatch(pattern, current)
                    and shell('getprop sys.boot_completed', timeout=5).strip() == b'1')
        except (LAB['Failure'], subprocess.TimeoutExpired):
            return False  # adbd is unavailable during the guest restart.

    LOCK['wait_until'](restarted, 180, 'Missing completed reboot with a distinct ID')
    current, installed = local_guest()
    require(current != original and re.fullmatch(pattern, current) and uid == installed,
            'Unexpected boot or package change')
    LOCK['wait_restart'](None)
    LOCK['wait_until'](LOCK['ready_networks'], 60, 'Missing VPN on Wi-Fi with emulated mobile')
    # PIDs and network IDs may legitimately be reused across two kernel boots.
    # A new boot ID, stable service ownership and new nonces prove recovery.
    traffic(server, uid)
    require(local_guest() == (current, uid), 'Guest changed during reboot probes')
    print(f'PASS {policy} reboot new boot ID, same UID, fresh IPv4+IPv6 HTTP before GUI', flush=True)


def run(args):
    require(args.disposable and 0 <= args.interval <= 300, 'Requires --disposable and interval 0..300')
    require(args.sigkill == bool(args.ndk), 'Supply --sigkill and --ndk together')
    require(not (args.sigkill and args.acknowledge_crash_dialog), 'Close app requires am crash')
    require(not args.probe_reopen or args.acknowledge_crash_dialog, 'Reopen requires Close app mode')
    hosted = getattr(args, 'hosted', False)
    reboot_only = getattr(args, 'reboot_only', False)
    require(not reboot_only or (not hosted and args.official and not args.sigkill
                                and not args.acknowledge_crash_dialog
                                and args.policy in ('always-on', 'lockdown')),
            'Reboot requires a local official Always-on or Lockdown test without crash flags')
    require(not hosted or (args.official and args.sigkill), '--hosted requires --official and --sigkill')
    PREP['guard'](disposable_local=not hosted)
    apk, code = SIGNED['candidate'](args)
    fixture = kill_fixture(args.ndk) if args.sigkill else None
    require(peer.isolated(), 'Expected private loopback')
    with peer.Server(peer.SOCKS, peer.Peer) as server:
        server.nonce = secrets.token_hex(16).encode()
        thread = threading.Thread(target=server.serve_forever, args=(.1,))
        thread.start()
        try:
            UPGRADE['install'](apk, code, replace=False)
            configure(args.policy)
            if reboot_only:
                print(f'OBSERVED signed versionCode={code} policy={args.policy} reboot', flush=True)
                return reboot(server, args.policy, code)
            print(f'OBSERVED signed versionCode={code} policy={args.policy} interval={args.interval}s',
                  flush=True)
            exercise(server, args.policy, code, args.interval, fixture=fixture, hosted=hosted,
                     acknowledge=args.acknowledge_crash_dialog, reopen=args.probe_reopen)
        finally:
            server.shutdown()
            thread.join()


def recovery_parser():
    parser = SIGNED['SIGNED']['signed_parser'](__doc__, allow_official=True)
    parser.add_argument('--hosted', action='store_true',
                        help='Require hosted dispatch, --official and --sigkill with --ndk')
    parser.add_argument('--sigkill', action='store_true', help='Use guest su and pidfd SIGKILL (requires --ndk)')
    parser.add_argument('--acknowledge-crash-dialog', action='store_true',
                        help='Require one system Close app confirmation on crash 2 (not autonomous)')
    parser.add_argument('--probe-reopen', action='store_true',
                        help='Diagnose manual reconnect after a failed Close app restart, still exiting nonzero')
    parser.add_argument('--ndk', type=Path, help='Trusted local NDK root for --sigkill')
    parser.add_argument('--policy', choices=POLICIES, required=True)
    parser.add_argument('--reboot-only', action='store_true',
                        help='Reboot only a private local AVD with an official Always-on or Lockdown APK')
    parser.add_argument('--interval', type=int, default=65, help='Seconds after first recovery (0..300)')
    return parser


if __name__ == '__main__':
    parser = recovery_parser()
    try:
        run(parser.parse_args())
    except LAB_ERRORS as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
