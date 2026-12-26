#!/usr/bin/env python3
"""Observe an already connected disposable AOSP 34 x86_64 VelumLab.

Run in the private namespaces of the fresh emulator-5560 and test-android-peer.py
(--nonce velum-android-test), with the debug VelumLab SOCKS profile, IPv6,
udp://192.0.2.53:53, Always-on and Lockdown already active. Example:

python3 -IB scripts/test-android-soak.py --disposable --seconds 3600 --interval 60

Never starts or reconfigures the VPN. DNS checks include Android resolver caches.
Resource growth is reported from the first completed round. Optional limits
apply to peak growth, including transient spikes. cpu_ticks measures process
user + system time in guest clock ticks since the first completed round.
last_delta is the increment since the preceding round. Missing /proc samples
leave cpu_ticks null and limit PID reuse detection. Only JSON goes to stdout.
"""
import argparse
import contextlib
import os
import json
from pathlib import Path
import re
import runpy
import signal
import time

HERE = Path(__file__).resolve().parent
LOCK = runpy.run_path(str(HERE / 'test-android-lockdown.py'))
PEER = runpy.run_path(str(HERE / 'test-android-wireguard-peer.py'))
LAB = LOCK['lab']
shell, require = LAB['shell'], LAB['require']


def guard():
    PEER['isolation']()
    require(LAB['adb']('devices').strip().splitlines() ==
            [b'List of devices attached', b'emulator-5560\tdevice'], 'Unexpected devices')
    LOCK['ready']()  # Includes emulator identity, SDK, shell UID and Android user.
    require(shell('getprop sys.boot_completed').strip() == b'1'
            and shell('getprop ro.product.cpu.abi').strip() == b'x86_64'
            and shell('pm list packages -3 -u').splitlines() == [b'package:app.velum'],
            'Unexpected AOSP guest')
    packages = set(shell('pm list packages -u').splitlines())
    require({b'package:android', b'package:app.velum'} <= packages
            and b'package:com.google.android.gms' not in packages, 'Expected AOSP packages')
    session = json.loads(shell('run-as app.velum cat no_backup/vpn-session.json'))
    settings = session['settings']
    require(session['uri'] == 'socks5://10.0.2.2:19080#VelumLab'
            and settings['mode'] == 'tun' and settings['ipv6'] is True
            and settings['dns'] == 'udp://192.0.2.53:53'
            and session['exclusions'] == [] and settings['rules'] == [],
            'Unexpected lab session')


def snapshot():
    pid = shell('pidof app.velum').strip()
    require(re.fullmatch(rb'[1-9][0-9]*', pid), 'Expected one Velum process')
    network = LAB['uplinks']()['VPN']
    tunnels = [(name, counts) for name, counts in LAB['counters']().items()
               if re.fullmatch(r'tun[0-9]+', name)]
    require(len(tunnels) == 1 and min(tunnels[0][1]) >= 0, 'Expected one TUN')
    name, counts = tunnels[0]
    return (int(pid), network, name), counts


class ProcessCPU:
    def __init__(self):
        self.start = self.ticks = self.initial = self.last = None
        self.available = True

    def sample(self, pid):
        # Allow guest-side denial of this optional read. ADB failures still propagate.
        raw = shell(f'run-as app.velum cat /proc/{pid}/stat 2>/dev/null || true')
        # comm can contain spaces and closing parentheses. Fields start at 3 (state).
        head, sep, tail = raw.rpartition(b') ')
        fields = tail.split()
        if (not sep or not head.startswith(f'{pid} ('.encode()) or len(fields) < 20
                or not re.fullmatch(rb'[1-9][0-9]{0,19}', fields[19])):
            self.available = False
            return
        start = int(fields[19])  # starttime (22)
        require(self.start is None or self.start == start, 'Process restarted')
        self.start = start
        if not all(re.fullmatch(rb'[0-9]{1,20}', v) for v in fields[11:13]):
            self.available = False
            return
        ticks = int(fields[11]) + int(fields[12])  # utime (14) + stime (15)
        require(self.ticks is None or ticks >= self.ticks, 'Process CPU counter reset')
        self.ticks = ticks

    def complete_round(self):
        if not self.available:
            return None
        if self.initial is None:
            self.initial = self.ticks
        delta = None if self.last is None else self.ticks - self.last
        self.last = self.ticks
        return dict(initial=self.initial, last=self.last, growth=self.last - self.initial,
                    last_delta=delta)


def resources(pid):
    fds = shell(f'run-as app.velum ls -1 /proc/{pid}/fd').splitlines()
    require(fds and all(fd.isdigit() for fd in fds) and len(set(fds)) == len(fds),
            'Unreadable FD list')
    summary = shell(f'dumpsys meminfo -s {pid}')
    require(f'MEMINFO in pid {pid} [app.velum]'.encode() in summary, 'Unexpected process')
    metrics = {'fds': len(fds)}
    for label in ('PSS', 'RSS'):
        values = re.findall(rb'TOTAL ' + label.encode() + rb':\s*([0-9]+)\b', summary)
        require(len(values) == 1 and int(values[0]) > 0, 'Unreadable memory summary')
        metrics[label.lower() + '_kib'] = int(values[0])
    return metrics


def dns(command, address):
    # The SOCKS peer does not service ICMP. Check the resolved target in
    # the ping banner, accepting exit 1 for no echo and rejecting tool errors.
    result = shell(f'{command} -n -c 1 -W 1 velum.test; test "$?" -le 1')
    banner = result.splitlines()[0]
    require(re.match(rb'PING velum\.test\s*\(' + re.escape(address.encode()) + rb'\)', banner),
            'Unexpected DNS result')


def observe(args, report):
    report['stage'] = 'guard'
    guard()
    report['stage'] = 'baseline'
    identity, initial = snapshot()
    cpu = ProcessCPU()
    previous = initial
    started = time.monotonic()
    while True:
        round_start = time.monotonic()
        if report['rounds']:
            report['stage'] = 'guard'
            guard()
            report['stage'] = 'continuity'
            current, before = snapshot()
            require(current == identity and all(a >= b for a, b in zip(before, previous)),
                    'Session changed between probes')
        else:
            before = initial
        cpu.sample(identity[0])
        for key in ('IPV4', 'IPV6'):
            report['stage'] = 'http' + key[-1]
            LAB['http'](LAB[key])
        report['stage'] = 'dns_a'
        dns('ping', LAB['IPV4'])
        report['stage'] = 'dns_aaaa'
        dns('ping6', LAB['IPV6'])
        report['stage'] = 'resources'
        metrics = resources(identity[0])
        report['stage'] = 'continuity'
        LOCK['ready']()
        current, previous = snapshot()
        require(current == identity and all(a > b for a, b in zip(previous, before)),
                'Session changed or TUN traffic stalled')
        cpu.sample(identity[0])
        report['cpu_ticks'] = cpu.complete_round()
        report['rounds'] += 1
        report['tun_rx_bytes'], report['tun_tx_bytes'] = (a - b for a, b in zip(previous, initial))
        for key, value in metrics.items():
            stat = report.setdefault(key, {'initial': value, 'peak': value})
            stat.update(last=value, peak=max(stat['peak'], value), growth=value - stat['initial'])
        for key, limit in args.limits.items():
            report['stage'] = key + '_limit'
            require(limit is None or report[key]['peak'] - report[key]['initial'] <= limit,
                    'Resource budget exceeded')
        elapsed = time.monotonic() - started
        report['elapsed_seconds'] = round(elapsed, 2)
        if round_start - started >= args.seconds and report['rounds'] >= 2:
            return
        report['stage'] = 'wait'
        time.sleep(max(0, min(args.interval, args.seconds - elapsed)))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--seconds', type=int, default=3600)
    parser.add_argument('--interval', type=int, default=60, help='pause between rounds in seconds')
    for key in ('fds', 'pss-kib', 'rss-kib'):
        parser.add_argument('--max-growth-' + key, type=int)
    args = parser.parse_args(argv)
    args.limits = {key: getattr(args, 'max_growth_' + key) for key in ('fds', 'pss_kib', 'rss_kib')}
    if not 0 < args.interval <= args.seconds or any(v is not None and v < 0 for v in args.limits.values()):
        parser.error('Require 0 < interval <= seconds and nonnegative growth limits')
    report = dict(ok=False, rounds=0, seconds=args.seconds, interval=args.interval, limits=args.limits)
    try:
        # Legacy probes print progress. Never expose raw guest output or exceptions.
        with open(os.devnull, "w") as sink, contextlib.redirect_stdout(sink):
            observe(args, report)
        report.update(ok=True, stage='complete')
        return 0
    except KeyboardInterrupt:
        report['interrupted'] = True
        return 130
    except Exception:
        return 1
    finally:
        print(json.dumps(report, sort_keys=True))


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, LAB['interrupt'])
    raise SystemExit(main())
