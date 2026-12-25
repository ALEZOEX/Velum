#!/usr/bin/env python3
"""Exercise Android WireGuard via SAF, an unprivileged traffic probe and a local peer.

For a fresh disposable AOSP 34 VelumLab clone with VelumLab SOCKS, both
emulated uplinks, AutoConnect and Android Lockdown. See docs/android-vpn-test.md.
"""
import argparse
import contextlib
import json
import os
import runpy
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
LOCK = runpy.run_path(str(HERE / 'test-android-lockdown.py'))
PEER = runpy.run_path(str(HERE / 'test-android-wireguard-peer.py'))
LAB = LOCK['lab']
require, shell = LAB['require'], LAB['shell']
PROBE = '/data/local/tmp/velum-wg-client'
DOWNLOAD = '/sdcard/Download/Velum-Test.conf'
NAME = 'WireGuard · 10.0.2.2'
TRAFFIC = ('HTTP4', 'HTTP6', 'UDP4', 'UDP6', 'DNS4-A', 'DNS4-AAAA', 'DNS6-A', 'DNS6-AAAA')


def guard():
    PEER['isolation']()
    LOCK['ready']()
    require(shell('am get-current-user').strip() == b'0'
            and shell('getprop ro.product.cpu.abi').strip() == b'x86_64',
            'Expected the disposable x86_64 AVD with Android user 0')


def witness(mode=''):
    choices = {
        '': tuple(label + ' PASS' for label in TRAFFIC),
        'system-dns': ('SYSTEM-DNS PASS',),
        'lockdown-udp': ('LOCKDOWN-UDP PASS EPERM',),
    }
    require(mode in choices or mode in ('outage', 'early-http4'), 'Unknown guest probe')
    # Do not echo arbitrary subprocess or guest output, even on failure.
    result = shell(f"{PROBE} {mode}; printf '\\nRC=%s' \"$?\"", timeout=135)
    raw, sep, code = result.rpartition(b'\nRC=')
    lines = tuple(raw.decode('ascii').splitlines())
    if mode in ('outage', 'early-http4'):
        labels = TRAFFIC[:4] if mode == 'outage' else ('HTTP4',)
        require(sep and code == b'0' and len(lines) == len(labels),
                'Guest outage probe failed or did not complete')
        for label, line in zip(labels, lines):
            silence = (f'{label} NO-REPLY ' + reason
                       for reason in ('timeout', 'closed', 'unreachable', 'denied'))
            require(line in silence or (mode == 'early-http4' and line == 'HTTP4 PASS'),
                    'Unexpected guest response during ' + mode + ': ' + label)
        # All values above have been matched against fixed, public strings.
        return lines
    expected = choices[mode]
    if mode == 'lockdown-udp' and lines == ('LOCKDOWN-UDP PASS EACCES',):
        expected = lines
    if not sep or code != b'0' or lines != expected:
        failed = [label.split()[0] for label in expected if label not in lines]
        raise LAB['Failure']('Guest probe failed: ' + (', '.join(failed) or 'unexpected response'))
    print('PASS guest', mode or 'HTTP, UDP and DNS over IPv4 and IPv6', flush=True)


def changes(before, after):
    keys = ('http4', 'http6', 'udp4', 'udp6', 'dnsA', 'dnsAAAA')
    for sample in before, after:
        require(all(type(sample[k]) is int and sample[k] >= 0 for k in keys)
                and type(sample['peerPid']) is int and sample['peerPid'] > 0
                and type(sample['rejected']) is int and sample['rejected'] == 0,
                'Invalid counters or rejected direct traffic')
    require(before['peerPid'] == after['peerPid'], 'WireGuard peer restarted')
    require(all(after[k] >= before[k] for k in keys), 'Decreasing peer counter')
    return {k: after[k] - before[k] for k in keys}


def check_counters(before, after, *, require_dns):
    for key, delta in changes(before, after).items():
        if require_dns or not key.startswith('dns'):
            require(delta > 0, 'No peer traffic for ' + key)


def counters(folder):
    return json.loads((folder / 'counters.json').read_bytes())


def transmit(folder, *, require_dns=False):
    guard()
    LAB['expect_tunnels'](1)
    before = counters(folder)
    witness()
    witness('system-dns')
    # The mobile resolver and Android can cache answers on later requests.
    after = counters(folder)
    check_counters(before, after, require_dns=require_dns)
    LAB['expect_tunnels'](1)
    print('PASS responses from the same WireGuard peer', flush=True)
    return after


def outage(folder):
    guard()
    initial = LAB['uplinks']()
    original = LAB['tunnels']()

    def ready(links):
        return ('MOBILE' in links and 'WIFI' in links
                and links.get('under') == '[' + links['WIFI'] + ']')

    def observe():
        links = LAB['uplinks']()
        require(links.get('VPN') == initial['VPN'] and LAB['tunnels']() == original,
                'WireGuard VPN number or TUN changed during outage')
        return links

    require('VPN' in initial and len(original) == 1 and ready(initial),
            'Expected one VPN on Wi-Fi with both emulated uplinks')
    baseline = transmit(folder)
    require(ready(observe()), 'Initial uplinks changed before outage')
    guard()
    uplinks = {'WIFI', 'MOBILE'}
    try:
        shell('svc data disable')
        shell('svc wifi disable')
        LOCK['wait_until'](lambda: not uplinks.intersection(observe()), 35,
                           'Emulated uplinks still present')
        guard()
        before = counters(folder)
        changes(baseline, before)
        lines = witness('outage')
        require(not uplinks.intersection(observe()), 'Uplink returned during offline probes')
        offline = counters(folder)
        require(not any(changes(before, offline).values()), 'Peer received traffic during outage')
        print('OBSERVED offline, unchanged peer counters:', ', '.join(lines), flush=True)
    finally:
        guard()
        restore_started = time.monotonic()
        try:
            shell('svc wifi enable')
        finally:
            shell('svc data enable')

    early = False
    missed_bound_http = False

    def recovered():
        nonlocal early, missed_bound_http
        links = observe()
        if ready(links):
            return True
        # Capture one transition attempt if observable. Never count that
        # response or a delayed offline request towards post-recovery data.
        if not early and uplinks.intersection(links):
            early = True
            start = counters(folder)
            started = time.monotonic()
            print(f'OBSERVED before transition HTTP4 +{started - restore_started:.3f}s',
                  LAB['uplink_state'](links), flush=True)
            line, = witness('early-http4')
            elapsed = time.monotonic() - started
            sent = changes(start, counters(folder))['http4']
            print('OBSERVED transition', line, 'peer HTTP4 requests', sent,
                  f'duration={elapsed:.3f}s', flush=True)
            require(line != 'HTTP4 PASS' or sent > 0, 'No peer evidence for early HTTP4')
            after = observe()
            # Android can already expose a physical network while the VPN
            # has no underlying network or is still switching to Wi-Fi.
            same = any(name in links and links[name] == after.get(name)
                       and links.get('under') == after.get('under') == '[' + links[name] + ']'
                       for name in uplinks)
            print('OBSERVED after transition HTTP4', LAB['uplink_state'](after),
                  'same VPN uplink at both samples:', same, flush=True)
            missed_bound_http = same and line != 'HTTP4 PASS'
            return ready(after)
        return False

    LOCK['wait_until'](recovered, 60, 'No Wi-Fi recovery with both uplinks')
    if not early:
        print('UNVERIFIED early HTTP4: no intermediate uplink observed', flush=True)
    delta = changes(offline, counters(folder))
    print('OBSERVED peer requests before the recovery check', delta,
          f'+{time.monotonic() - restore_started:.3f}s', flush=True)
    after = transmit(folder)
    changes(offline, after)
    require(ready(observe()), 'Uplinks changed during recovery traffic')
    require(not missed_bound_http, 'First HTTP4 failed with the same VPN uplink at both samples')
    print('PASS WireGuard outage, same VPN and TUN, data restored on Wi-Fi', flush=True)


@contextlib.contextmanager
def stage(root, core, guest_probe):
    guard()
    for path in (DOWNLOAD, PROBE):
        shell(f'test ! -e {path} && test ! -L {path}')
    folder = root / 'peer'
    process = subprocess.Popen([sys.executable, '-IB', str(HERE / 'test-android-wireguard-peer.py'),
                                '--core', str(core), '--out', str(folder)])
    try:
        profile = folder / PEER['PROFILE']

        def started():
            require(process.poll() is None, 'Peer did not start')
            return profile.is_file()

        LOCK['wait_until'](started, 20, 'No WireGuard profile')
        with contextlib.ExitStack() as stack:
            for src, dest in ((profile, DOWNLOAD), (guest_probe, PROBE)):
                LAB['adb']('push', str(src), dest)
                stack.callback(remove_fixture, dest)
            shell(f'chmod 0700 {PROBE}')
            shell('am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE '
                  f'-d file://{DOWNLOAD} >/dev/null')
            yield folder
            require(process.poll() is None, 'Peer stopped during the test')
    finally:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
                raise
            require(process.returncode == 0 and not (folder / PEER['PROFILE']).exists(),
                    'Disposable peer did not clean up')


def remove_fixture(path):
    guard()
    require(path in (DOWNLOAD, PROBE), 'Unexpected guest file')
    shell(f'rm -f {path} && test ! -e {path}')


def select_download():
    # A clean Android 14 DocumentsUI can open Recent. Never select the
    # fixture there. Require the exact Downloads window and a single title.
    ui, tap = LAB['wait_ui'], LAB['tap']
    picker = dict(system=True, package='com.android.documentsui')
    root = ui('Downloads', alternative_targets=('Recent',), **picker)
    if LAB['label'](root) == 'Recent':
        tap(ui('Show roots', 'Recent', unique=True, **picker))
        tap(ui('Downloads', unique=True, **picker))
    target = ui('Velum-Test.conf', 'Downloads', 'Files in Downloads', unique=True, timeout=45, **picker)
    require(target.get('resource-id', '').endswith(':id/title'), 'Not a Downloads file')
    tap(target)


def select_profile(target):
    # The AOSP fixture also contains Rejected and VelumBackup. The new
    # WireGuard row sorts last and can be below the 360 x 640 dp viewport.
    # Swipe from a known row and require both names in the resulting
    # hierarchy. Never use a coordinate as a substitute for the target.
    require(target in (NAME, 'VelumLab'), 'Unexpected fixture selection')
    tap, ui = LAB['tap'], LAB['wait_ui']
    tap(ui('Серверы', unique=True))
    anchor = ui('VelumLab', unique=True)
    x, y = LAB['control_center'](anchor)
    shell(f'input swipe {x} {y} {x} {y // 2} 400')
    other = 'VelumLab' if target == NAME else NAME
    tap(ui(target, other, unique=True))
    LAB['active'](target)


def import_from_downloads():
    tap, ui = LAB['tap'], LAB['wait_ui']
    print('Opening Velum after confirming the original SOCKS5 path', flush=True)
    shell('am start -W -n app.velum/.MainActivity', timeout=40)
    LAB['active']('VelumLab')
    original = LAB['uplinks']()['VPN']
    tap(ui('Добавить сервер или подписку', unique=True))
    tap(ui('WireGuard · .conf', unique=True))
    tap(ui('Выбрать .conf', 'WireGuard', unique=True))
    print('Selecting the single Downloads fixture in DocumentsUI', flush=True)
    select_download()
    LAB['active']('VelumLab')
    require(LAB['uplinks']().get('VPN') == original, 'Import restarted the active profile')
    LOCK['both']()
    print('PASS SAF import preserved the original tunnel and data', flush=True)
    select_profile(NAME)


def crash(folder):
    guard()
    pid = shell('pidof app.velum').strip()
    require(pid.isdigit(), 'Expected one active Velum process')
    shell('am crash app.velum')
    LOCK['wait_until'](lambda: pid != shell('pidof app.velum || true').strip(), 15,
                       'Original process did not exit')
    LOCK['wait_restart'](pid)
    transmit(folder, require_dns=True)
    print('PASS WireGuard restarted after application crash with GUI closed', flush=True)


def force_stop(folder):
    guard()
    pid = shell('pidof app.velum').strip()
    require(pid.isdigit(), 'Expected one active Velum process')
    shell(LOCK['STOP_COMMANDS']['force-stop'])
    stopped = LOCK['stopped']
    LOCK['wait_until'](lambda: stopped('force-stop', pid), 15, 'Previous process or TUN still present')
    guard()
    witness('lockdown-udp')
    stopped('force-stop')
    result = shell("toybox nc -w 3 10.0.2.2 19080 2>&1; printf '\\nNC=%s' \"$?\"",
                   data=b'\x05\x01\x00')
    out, marker, code = result.rpartition(b'\nNC=')
    require(marker and code.isdigit() and 0 < int(code) < 126
            and b'Permission denied' in out and b'\x05' not in out,
            'No explicit TCP denial')
    stopped('force-stop')
    guard()
    print('Reopening the saved WireGuard profile after force-stop', flush=True)
    shell('am start -W -n app.velum/.MainActivity', timeout=40)
    LAB['active'](NAME)
    transmit(folder, require_dns=True)
    print('PASS Lockdown TCP/UDP denial and manual reopening after force-stop', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--core', type=Path, required=True, help='Pinned desktop sing-box fixture binary')
    parser.add_argument('--ndk', type=Path, required=True, help='Pinned NDK root')
    parser.add_argument('--handover', action='store_true')
    parser.add_argument('--outage', action='store_true', help='Temporarily disable both guest uplinks')
    parser.add_argument('--crash', action='store_true')
    parser.add_argument('--force-stop', action='store_true')
    args = parser.parse_args()
    guard()
    LOCK['both']()
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='velum-android-wg.') as tmp:
        root = Path(tmp)
        guest = root / 'wgc'
        clang = args.ndk / 'toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android34-clang'
        subprocess.run([clang, '-std=c17', '-O2', '-Werror', '-Wall', '-Wextra',
                        HERE / 'testdata/android-wireguard-client.c', '-o', guest], check=True)
        with stage(root, args.core.resolve(strict=True), guest) as folder:
            import_from_downloads()
            transmit(folder, require_dns=True)
            if args.handover:
                LAB['cellular_cycle'](None, traffic=lambda: transmit(folder))
            if args.outage:
                outage(folder)
            if args.crash:
                crash(folder)
            if args.force_stop:
                force_stop(folder)
            else:
                shell('am start -W -n app.velum/.MainActivity', timeout=40)
                LAB['active'](NAME)
            print('Returning to the original SOCKS5 fixture', flush=True)
            select_profile('VelumLab')
            LOCK['both']()
            guard()
    print('PASS WireGuard to SOCKS switch and fixture cleanup', flush=True)


if __name__ == '__main__':
    try:
        main()
    except (LAB['Failure'], PEER['Failure']) as error:
        raise SystemExit(str(error)) from None
    except Exception as error:
        raise SystemExit(f'WireGuard test aborted ({type(error).__name__})') from None
