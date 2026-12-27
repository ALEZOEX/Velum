#!/usr/bin/env python3
"""Exercise Android WireGuard via SAF, an unprivileged traffic probe and a local peer.

For a fresh disposable AOSP 34 VelumLab clone with VelumLab SOCKS, both
emulated uplinks, AutoConnect and Android Lockdown. See docs/android-vpn-test.md.
"""
import argparse
import contextlib
import json
import os
import re
import runpy
import secrets
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
PREP = runpy.run_path(str(HERE / 'test-android-prepare-ci.py'))
LOCK, PEER = PREP['LOCK'], PREP['PEER']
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


def local_guard():
    # Reuse the local preparation checks that still apply after APK installation.
    tmp = Path(os.environ.get('TMPDIR', ''))
    PREP['local_environment'](os.environ, tmp)
    PEER['isolation']()
    usb = Path('/dev/bus/usb')
    require(not usb.exists() or not any(usb.iterdir()), 'Hide USB devices in the lab mount namespace')
    PREP['local_avd'](tmp)
    require(LAB['adb']('devices').strip().splitlines() ==
            [b'List of devices attached', b'emulator-5560\tdevice'],
            'Expected one online VelumLab emulator')
    guard()
    require(shell('getprop sys.boot_completed').strip() == b'1'
            and shell('pm list packages -3 -u').splitlines() == [b'package:app.velum'],
            'Expected a booted AVD with only Velum installed')


def witness(mode='', *, nonce=None):
    choices = {
        '': tuple(label + ' PASS' for label in TRAFFIC),
        'system-dns': ('SYSTEM-DNS PASS',),
        'lockdown-udp': ('LOCKDOWN-UDP PASS EPERM',),
    }
    require(mode in choices or mode in ('outage', 'early-http4'), 'Unknown guest probe')
    # Do not echo arbitrary subprocess or guest output, even on failure.
    if nonce is None and mode in ('', 'outage', 'early-http4'):
        nonce = secrets.token_hex(16)
    if nonce is not None:
        require(mode in ('', 'outage', 'early-http4') and re.fullmatch('[0-9a-f]{32}', nonce),
                'Invalid guest probe identifier')
    args = f"{mode or 'traffic'} {nonce}" if nonce else mode
    result = shell(f"{PROBE} {args}; printf '\\nRC=%s' \"$?\"", timeout=135)
    raw, sep, code = result.rpartition(b'\nRC=')
    lines = tuple(raw.decode('ascii').splitlines())
    if nonce:
        require(lines and lines[0] == 'PROBE ' + nonce, 'Missing or stale guest probe result')
        lines = lines[1:]
    if mode in ('outage', 'early-http4'):
        labels = TRAFFIC[:4] if mode == 'outage' else ('HTTP4',)
        if mode == 'early-http4' and lines == ('HTTP4 FAIL http-reply',):
            raise LAB['Failure']('First HTTP4 received an invalid or stale response')
        require(sep and code == b'0' and len(lines) == len(labels),
                'Guest outage probe failed or did not complete')
        for label, line in zip(labels, lines):
            stages = (' stage=connect', ' stage=send', ' stage=receive') if label.startswith('HTTP') else ('',)
            silence = (f'{label} NO-REPLY {reason}{stage}'
                       for reason in ('timeout', 'closed', 'unreachable', 'denied') for stage in stages)
            require(line in silence or (mode == 'early-http4' and line == 'HTTP4 PASS'),
                    'Unexpected guest response during ' + mode + ': ' + label)
        # All values above have been matched against fixed, public strings.
        return lines, nonce
    expected = choices[mode]
    if mode == 'lockdown-udp' and lines == ('LOCKDOWN-UDP PASS EACCES',):
        expected = lines
    if not sep or code != b'0' or lines != expected:
        failed = [label.split()[0] for label in expected if label not in lines]
        if not mode and lines and 'HTTP4' in failed:
            reasons = ('TIMEOUT', 'FAIL connect', 'FAIL send', 'FAIL short-send', 'FAIL receive',
                       'FAIL http-reply', 'FAIL permission', 'FAIL socket', 'FAIL socket-timeout')
            reason = next((r for r in reasons if lines[0] == 'HTTP4 ' + r), 'unknown')
            print('OBSERVED guest HTTP4', reason, flush=True)
        raise LAB['Failure']('Guest probe failed: ' + (', '.join(failed) or 'unexpected response'))
    print('PASS guest', mode or 'HTTP, UDP and DNS over IPv4 and IPv6', flush=True)
    return lines, nonce


def peer_delta(before, after):
    keys = ('http4', 'http6', 'udp4', 'udp6', 'dnsA', 'dnsAAAA')
    # Older saved evidence only has delivery counters. Never allow a
    # partial pair, a disappearing counter or a decrease within a run.
    if any(isinstance(s, dict) and ('empty4' in s or 'empty6' in s) for s in (before, after)):
        keys += ('empty4', 'empty6')
    for sample in before, after:
        require(isinstance(sample, dict), 'Invalid peer counter snapshot')
        for key in (*keys, 'peerPid', 'rejected'):
            require(type(sample.get(key)) is int and sample[key] >= (1 if key == 'peerPid' else 0),
                    'Invalid peer counter: ' + key)
    require(before['peerPid'] == after['peerPid'], 'WireGuard peer restarted')
    require(all(after[k] >= before[k] for k in keys), 'Decreasing peer counter')
    return {k: after[k] - before[k] for k in keys}


def check_rejections(before, after):
    for sample in before, after:
        if sample['rejected']:
            details = sample.get('rejectedByReason', {})
            valid = (isinstance(details, dict)
                     and all(k in PEER['REJECTIONS'] and type(v) is int and v > 0 for k, v in details.items())
                     and sum(details.values()) == sample['rejected'])
            reason = ', '.join(f'{k}={v}' for k, v in sorted(details.items())) if valid else 'unknown'
            raise LAB['Failure']('Peer rejected traffic, socket ownership unverified: ' + reason)


def changes(before, after):
    delta = peer_delta(before, after)
    check_rejections(before, after)
    return delta


def http_received(before, after, key, nonce):
    # Each family has one request per guest invocation. A late request from
    # a previous invocation can advance this counter at any time.
    delta = after[key] - before[key]
    ids = after.get(key + 'Ids', [])
    previous = before.get(key + 'Ids', [])
    require(isinstance(ids, list) and 0 <= delta <= len(ids) <= PEER['HTTP_HISTORY']
            and isinstance(previous, list) and nonce not in previous,
            'Missing or stale HTTP receipt history')
    matches = ids[len(ids) - delta:].count(nonce)
    require(matches <= 1, 'Duplicate peer request for ' + key)
    return matches == 1


def check_counters(before, after, *, require_dns, nonce):
    for key, delta in changes(before, after).items():
        if key in ('empty4', 'empty6'):
            continue
        if require_dns or not key.startswith('dns'):
            require(delta > 0, 'No peer traffic for ' + key)
        if key.startswith('http'):
            require(http_received(before, after, key, nonce), 'No matching peer request for ' + key)


def counters(folder):
    return json.loads((folder / 'counters.json').read_bytes())


def network_sample():
    # Optional diagnostics must never turn a failed probe into a different failure.
    try:
        return LAB['uplinks']()
    except Exception:
        return None


def network_state(links):
    if links is None:
        return 'unavailable'
    state = LAB['uplink_state'](links)
    if links.get('under') == 'Null':
        return state + ' under=null'
    if 'under' not in links:
        return state + ' under=missing'
    return state + (' under=empty' if links['under'] == '[]' else ' under=specified')


def same_uplink(links, after):
    return any(name in links and links[name] == after.get(name)
               and links.get('under') == after.get('under') == '[' + links[name] + ']'
               for name in ('WIFI', 'MOBILE'))


def diagnose_http4(folder, before, nonce, links, end=None):
    # Reuse the failed check's snapshot if available. A concurrent receipt
    # (or an empty connection) says nothing about this particular request.
    receipt = rejected = 'unknown'
    try:
        if end is None:
            end = counters(folder)
        delta = peer_delta(before, end)
        rejected = 'yes' if before['rejected'] or end['rejected'] else 'no'
        if http_received(before, end, 'http4', nonce):
            receipt = 'matched'
        else:
            receipt = 'other-only' if delta['http4'] else 'not-seen'
    except Exception:
        pass
    after = network_sample()
    identity = binding = 'unknown'
    if links is not None and after is not None and 'VPN' in links:
        identity = 'same' if links['VPN'] == after.get('VPN') else 'changed-or-missing'
        binding = 'same' if same_uplink(links, after) else 'changed-or-unbound'
    print('OBSERVED failed probe HTTP4 receipt=' + receipt, 'rejected=' + rejected,
          'VPN=' + identity, 'uplink=' + binding,
          'before', network_state(links), 'after', network_state(after), flush=True)
    return end


def transmit(folder, *, require_dns=False, observe_links=network_sample):
    guard()
    LAB['expect_tunnels'](1)
    links = observe_links()
    before = counters(folder)
    nonce = secrets.token_hex(16)
    after = None
    try:
        witness(nonce=nonce)
        witness('system-dns')
        # The mobile resolver and Android can cache answers on later requests.
        after = counters(folder)
        check_counters(before, after, require_dns=require_dns, nonce=nonce)
        LAB['expect_tunnels'](1)
    except Exception:
        with contextlib.suppress(Exception):
            diagnose_http4(folder, before, nonce, links, after)
        raise
    print('PASS responses from the same WireGuard peer', flush=True)
    return after


def outage(folder, *, require_first_http4=False):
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
        lines, _ = witness('outage')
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

    first_nonce = None
    first_received = False
    first_result = None
    recovered_wifi = None

    def converged(links):
        nonlocal recovered_wifi
        if ready(links):
            recovered_wifi = links['WIFI']
            return True
        return False

    def recovered():
        nonlocal first_nonce, first_received, first_result
        links = observe()
        if first_nonce or not uplinks.intersection(links):
            return converged(links)
        # Always sample the first attempt, even if polling missed the
        # intermediate state and the VPN already announces Wi-Fi.
        if ready(links):
            print('UNVERIFIED intermediate uplink: already on Wi-Fi at first HTTP4', flush=True)
        start = counters(folder)
        started = time.monotonic()
        print(f'OBSERVED before first HTTP4 +{started - restore_started:.3f}s',
              network_state(links), flush=True)
        first_nonce = secrets.token_hex(16)
        try:
            (line,), _ = witness('early-http4', nonce=first_nonce)
        except Exception as error:
            end = None
            with contextlib.suppress(Exception):
                end = diagnose_http4(folder, start, first_nonce, links)
            # Preserve both failures when a bad guest reply coincides with
            # a verified peer rejection. Never format arbitrary exceptions.
            if isinstance(error, LAB['Failure']) and end is not None:
                try:
                    changes(start, end)
                except LAB['Failure'] as peer_error:
                    raise LAB['Failure'](f'{error}. {peer_error}') from error
            raise
        elapsed = time.monotonic() - started
        end = counters(folder)
        print('OBSERVED first', line, f'duration={elapsed:.3f}s', flush=True)
        sent = peer_delta(start, end)['http4']
        first_received = http_received(start, end, 'http4', first_nonce)
        print('OBSERVED peer HTTP4 requests', sent, 'matched:', first_received,
              'rejected before/after:', start['rejected'], end['rejected'], flush=True)
        after = observe()
        # Android can already expose a physical network while the VPN
        # has no underlying network or is still switching to Wi-Fi.
        same = same_uplink(links, after)
        print('OBSERVED after first HTTP4', network_state(after),
              'same VPN uplink at both samples:', same, flush=True)
        check_rejections(start, end)
        require(line != 'HTTP4 PASS' or first_received, 'No matching peer request for first HTTP4')
        if line == 'HTTP4 PASS':
            first_result = 'PASS'
        elif ready(links) or same:
            first_result = 'FAILED'
        else:
            first_result = 'NO-REPLY (VPN uplink absent or changed)'
        print('First HTTP4:', first_result, flush=True)
        return converged(after)

    LOCK['wait_until'](recovered, 60, 'No Wi-Fi recovery with both uplinks')
    wifi_elapsed = time.monotonic() - restore_started
    snapshot = counters(folder)
    delta = changes(offline, snapshot)
    seen_by_wifi = http_received(offline, snapshot, 'http4', first_nonce)
    print(f'OBSERVED VPN on Wi-Fi with both uplinks +{wifi_elapsed:.3f}s',
          'first HTTP4 matched:', seen_by_wifi, 'peer delta:', delta, flush=True)

    def check_wifi():
        # A new Wi-Fi network can also satisfy ready(). Pin the Android
        # network sampled at convergence across the fresh traffic check.
        links = observe()
        require(ready(links) and links['WIFI'] == recovered_wifi,
                'Uplinks changed during recovery traffic')
        return links

    after = transmit(folder, observe_links=check_wifi)
    changes(snapshot, after)
    seen_by_end = http_received(offline, after, 'http4', first_nonce)
    if seen_by_end and not first_received:
        print('OBSERVED first HTTP4 request reached the peer after the initial sample', flush=True)
    check_wifi()
    receipt = ('initial' if first_received else 'by-wifi' if seen_by_wifi
               else 'during-recheck' if seen_by_end else 'not-seen')
    print('OBSERVED first HTTP4 receipt=' + receipt, 'fresh HTTP4=PASS dual-stack=PASS',
          f'+{time.monotonic() - restore_started:.3f}s', 'first result=' + first_result, flush=True)
    require(first_result != 'FAILED', 'First HTTP4 failed on a ready or unchanged VPN uplink')
    require(not require_first_http4 or first_result == 'PASS',
            'First HTTP4 received no reply during transition despite successful recovery')
    print('PASS WireGuard outage, same VPN and TUN, data restored on Wi-Fi, first HTTP4:',
          first_result, flush=True)


@contextlib.contextmanager
def stage(root, core, guest_probe, check):
    check()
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
                # A failed push can leave a partial profile or executable.
                stack.callback(remove_fixture, dest, check)
                LAB['adb']('push', str(src), dest)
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


def remove_fixture(path, check):
    check()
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


def reboot(folder, before):
    boot_id = 'cat /proc/sys/kernel/random/boot_id'
    pattern = rb'[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}'
    local_guard()
    previous = shell(boot_id).strip()
    require(re.fullmatch(pattern, previous), 'Missing initial guest boot ID')
    LAB['expect_tunnels'](1)
    LAB['adb']('reboot')

    def restarted():
        try:
            current = shell(boot_id, timeout=5).strip()
            return (current != previous and re.fullmatch(pattern, current)
                    and shell('getprop sys.boot_completed', timeout=5).strip() == b'1')
        except (LAB['Failure'], subprocess.TimeoutExpired):
            return False  # adbd may disappear during reboot.

    LOCK['wait_until'](restarted, 180, 'Missing completed guest boot with a distinct ID')
    local_guard()
    LOCK['wait_restart'](None)
    LOCK['wait_until'](LOCK['ready_networks'], 60, 'Missing VPN on Wi-Fi with emulated mobile after reboot')
    after = transmit(folder, require_dns=True)
    changes(before, after)
    local_guard()
    print('PASS new guest boot ID, Always-on and Lockdown, same WireGuard peer before GUI', flush=True)
    shell('input keyevent KEYCODE_WAKEUP')
    shell('wm dismiss-keyguard')
    shell('input keyevent KEYCODE_HOME')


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


def hspa_handover(folder):
    previous = counters(folder)

    def transfer():
        nonlocal previous
        current = transmit(folder, require_dns=True)
        changes(previous, current)
        previous = current

    LAB['cellular_cycle'](None, traffic=transfer, hspa=True)
    print('PASS WireGuard Wi-Fi to HSPA and back with fresh DNS A and AAAA', flush=True)
    return previous


def build_probe(root, ndk):
    guest = root / 'wgc'
    clang = ndk / 'toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android34-clang'
    subprocess.run([clang, '-std=c17', '-O2', '-Werror', '-Wall', '-Wextra',
                    HERE / 'testdata/android-wireguard-client.c', '-o', guest], check=True, timeout=60)
    return guest


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--core', type=Path, required=True, help='Pinned desktop sing-box fixture binary')
    parser.add_argument('--ndk', type=Path, required=True, help='Pinned NDK root')
    handover = parser.add_mutually_exclusive_group()
    handover.add_argument('--handover', action='store_true')
    handover.add_argument('--hspa-handover', action='store_true',
                          help='Require an HSPA modem and fresh peer DNS on Wi-Fi, mobile and Wi-Fi again')
    parser.add_argument('--outage', action='store_true', help='Temporarily disable both guest uplinks')
    parser.add_argument('--require-first-http4', action='store_true',
                        help='With --outage, also require a reply while the VPN uplink is changing')
    parser.add_argument('--reboot', action='store_true',
                        help='Reboot only a fresh local VelumLab prepared with --disposable-local')
    parser.add_argument('--crash', action='store_true')
    parser.add_argument('--force-stop', action='store_true')
    args = parser.parse_args()
    if args.require_first_http4 and not args.outage:
        parser.error('--require-first-http4 requires --outage')
    check = local_guard if args.reboot else guard
    check()
    if args.hspa_handover:
        LAB['require_hspa']()
    LOCK['both']()
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='velum-android-wg.') as tmp:
        root = Path(tmp)
        guest = build_probe(root, args.ndk)
        with stage(root, args.core.resolve(strict=True), guest, check) as folder:
            import_from_downloads()
            if args.hspa_handover:
                before = hspa_handover(folder)
            else:
                before = transmit(folder, require_dns=True)
            if args.reboot:
                reboot(folder, before)
            if args.handover:
                LAB['cellular_cycle'](None, traffic=lambda: transmit(folder))
            if args.outage:
                outage(folder, require_first_http4=args.require_first_http4)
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
