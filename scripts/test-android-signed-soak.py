#!/usr/bin/env python3
"""Sample a signed VPN with the UI in the background on English AOSP 34 x86_64.

python3 -uIB scripts/test-android-signed-soak.py --disposable --previous
alpha5.apk --apk candidate.apk --preview 8 --seconds 180 --interval 30

Same fresh, unlocked private VelumLab as signed-recovery, port 19080 free.
Supply trusted APKs. Only the candidate is installed. Discard the AVD on
any exit. The local SOCKS5 fixture never forwards. The interval is a pause
between rounds. The final round starts after the requested observation time.
CPU ticks are cumulative process user + system ticks in the guest. Null CPU
or FD counts indicate unavailable shell reads. Samples include probe work.
No resource budget or continuous availability between samples is asserted.
"""
import contextlib
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import signal
import threading
import time

REC = runpy.run_path(str(Path(__file__).with_name('test-android-signed-recovery.py')))
LAB, SIGNED, peer = REC['LAB'], REC['SIGNED'], REC['peer']
require, shell = LAB['require'], LAB['shell']


def resources(pid):
    summary = shell(f'dumpsys meminfo -s {pid}')
    require(f'MEMINFO in pid {pid} [app.velum]'.encode() in summary, 'Unexpected process')
    metrics = {}
    for label in ('PSS', 'RSS'):
        values = re.findall(rb'TOTAL ' + label.encode() + rb':\s*([0-9]{1,12})\b', summary)
        require(len(values) == 1 and int(values[0]) > 0, 'Unreadable memory summary')
        metrics[label.lower() + '_kib'] = int(values[0])

    # Android shell may lack permission. Keep ADB errors fatal and never
    # interpret a failed ls piped to wc as a measurement of zero descriptors.
    count = shell(f'set -o pipefail && count=$(ls -1 /proc/{pid}/fd 2>/dev/null | wc -l) '
                  '&& echo "$count" || true').strip()
    require(not count or re.fullmatch(rb'[0-9]{1,10}', count), 'Malformed FD count')
    metrics['fds'] = int(count) if count and int(count) else None

    raw = shell(f'cat /proc/{pid}/stat 2>/dev/null || true')
    metrics['cpu_ticks'] = None
    if not raw:
        return None, metrics
    # comm can contain spaces and closing parentheses. tail starts at field 3.
    head, sep, tail = raw.rpartition(b') ')
    fields = tail.split()
    require(sep and head.startswith(f'{pid} ('.encode()) and len(fields) >= 20
            and re.fullmatch(rb'[1-9][0-9]{0,19}', fields[19])
            and all(re.fullmatch(rb'[0-9]{1,20}', v) for v in fields[11:13]),
            'Malformed process stat')
    metrics['cpu_ticks'] = int(fields[11]) + int(fields[12])
    return int(fields[19]), metrics


def snapshot(uid):
    pid = int(REC['owner'](uid))
    (network, name), counts = REC['ROUTES']['connection']()
    require(len(counts) == 2 and min(counts) >= 0, 'Unexpected TUN counters')
    return (pid, network, name), counts


def observe(server, code, args, report):
    report['stage'] = 'guest'
    original = REC['guest']('normal', code)
    uid = original[1]
    identity, initial = snapshot(uid)
    previous = initial
    start_ticks = last_cpu = None
    started = time.monotonic()
    for _ in range(61):
        round_start = time.monotonic()
        report['stage'] = 'guest'
        require(REC['guest']('normal', code) == original, 'Guest changed')
        report['stage'] = 'continuity'
        current, before = snapshot(uid)
        require(current == identity and all(a >= b for a, b in zip(before, previous, strict=True)),
                'Session changed between probes')
        for key in ('IPV4', 'IPV6'):
            report['stage'] = key.lower()
            server.nonce = secrets.token_hex(16).encode()
            LAB['http'](LAB[key], server.nonce)
        report['stage'] = 'resources'
        start, metrics = resources(identity[0])
        if start is not None:
            require(start_ticks is None or start == start_ticks, 'Process restarted')
            require(last_cpu is None or metrics['cpu_ticks'] >= last_cpu, 'CPU counter reset')
            start_ticks, last_cpu = start, metrics['cpu_ticks']
        sampled = time.monotonic()
        report['stage'] = 'continuity'
        current, previous = snapshot(uid)
        require(current == identity and all(a > b for a, b in zip(previous, before, strict=True)),
                'Session changed or TUN traffic stalled')
        require(REC['guest']('normal', code) == original, 'Guest changed')
        rx, tx = (a - b for a, b in zip(previous, initial, strict=True))
        report['samples'].append(dict(at_seconds=round(sampled - started, 3),
                                      tun_rx_bytes=rx, tun_tx_bytes=tx, **metrics))
        elapsed = time.monotonic() - started
        report.update(rounds=len(report['samples']), elapsed_seconds=round(elapsed, 3))
        if round_start - started >= args.seconds:
            return
        report['stage'] = 'wait'
        time.sleep(max(0, min(args.interval, args.seconds - elapsed)))
    raise LAB['Failure']('Observation exceeded round limit')


def run(args, report):
    report['stage'] = 'guard'
    REC['PREP']['guard'](disposable_local=True)
    report['stage'] = 'candidate'
    apk, code = SIGNED['candidate'](args)
    report['version_code'] = code
    report['stage'] = 'fixture'
    require(peer.isolated(), 'Expected private loopback')
    with peer.Server(peer.SOCKS, peer.Peer) as server:
        server.nonce = secrets.token_hex(16).encode()
        thread = threading.Thread(target=server.serve_forever, args=(.1,))
        thread.start()
        try:
            report['stage'] = 'install'
            REC['UPGRADE']['install'](apk, code, replace=False)
            report['stage'] = 'configure'
            REC['configure']('normal')
            observe(server, code, args, report)
        finally:
            server.shutdown()
            thread.join()


def main(argv=None):
    parser = SIGNED['SIGNED']['signed_parser'](__doc__)
    parser.add_argument('--seconds', type=int, default=180)
    parser.add_argument('--interval', type=int, default=30)
    args = parser.parse_args(argv)
    if not 5 <= args.interval <= args.seconds <= min(3600, 60 * args.interval):
        parser.error('Require 5 <= interval <= seconds <= 3600 and at most 60 intervals')
    report = dict(ok=False, seconds=args.seconds, interval=args.interval, samples=[], rounds=0)
    try:
        with open(os.devnull, 'w') as sink, contextlib.redirect_stdout(sink):
            run(args, report)
        report.update(ok=True, stage='complete')
        return 0
    except KeyboardInterrupt:
        report['interrupted'] = True
        return 130
    except Exception as error:
        report['error'] = type(error).__name__
        return 1
    finally:
        print(json.dumps(report, sort_keys=True))


if __name__ == '__main__':
    signal.signal(signal.SIGTERM, LAB['interrupt'])
    raise SystemExit(main())
