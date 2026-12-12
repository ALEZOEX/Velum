#!/usr/bin/env python3
"""Check a previously installed diagnostic APK only on the isolated VelumLab AVD."""
import argparse
import importlib.util
from pathlib import Path
import re
import secrets
import subprocess
import sys
import time

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('vpn', Path(__file__).resolve().parents[2] / 'test-android-vpn.py')
vpn = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vpn)
PACKAGE = 'app.velum.scopelab'


def check(nonce, expect):
    vpn.require(re.fullmatch(r'[A-Za-z0-9._-]{1,128}', nonce), 'Invalid lab nonce')
    vpn.isolation()
    vpn.emulator()
    packages = vpn.shell('pm list packages -U app.velum').decode('ascii')
    uids = dict(re.findall(r'(?m)^package:(app\.velum(?:\.scopelab)?) uid:([0-9]+)$', packages))
    vpn.require(set(uids) == {PACKAGE, vpn.PACKAGE} and len(set(uids.values())) == 2,
                'Install Velum and the scope lab APK with distinct UIDs')
    uid = uids[PACKAGE]
    run = secrets.token_hex(8)
    # Force-stop only the probe so repeated starts trigger onCreate, not onNewIntent.
    result = vpn.shell(f'am start -S -W -n {PACKAGE}/.ProbeActivity -a {PACKAGE}.PROBE '
                       f'--es run {run} --es nonce {nonce}', timeout=12)
    vpn.require(b'Status: ok' in result, 'Probe activity did not start')
    prefix = f'run={run} uid={uid} '.encode('ascii')
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        lines = vpn.shell(f'logcat -d -b main -v raw --uid={uid} -s VelumScopeProbe:I', timeout=3).splitlines()
        for line in lines:
            if not line.startswith(prefix):
                continue
            status = line[len(prefix):]
            expected = b'v4=OK v6=OK' if expect == 'allow' else b'v4=NO_CONNECT v6=NO_CONNECT'
            vpn.require(re.fullmatch(rb'v4=[A-Z_]+ v6=[A-Z_]+', status), 'Malformed probe status')
            vpn.require(status == expected, f'Expected {expect}, observed {status.decode("ascii")}')
            print(f'PASS {PACKAGE} uid={uid} {expected.decode("ascii")}')
            return
        time.sleep(.25)
    raise vpn.Failure('Missing result for this probe run')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--nonce', default=vpn.NONCE.decode('ascii'))
    parser.add_argument('--expect', choices=['allow', 'deny'], required=True)
    args = parser.parse_args()
    try:
        check(args.nonce, args.expect)
    except vpn.Failure as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f'FAIL {type(error).__name__}\n')
