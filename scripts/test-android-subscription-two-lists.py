#!/usr/bin/env python3
"""Import two newline-separated Xray arrays in one gzip HTTPS response.

Run python3 -IB scripts/test-android-subscription-two-lists.py --disposable --apk lab.apk
in a fresh isolated VelumLab with the debug-only entry point described in
test-android-subscription-https.py. Discard the lab build and AVD afterwards.
"""
import argparse
import gzip
import json
from pathlib import Path
import runpy
import subprocess
import zipfile


REVIEW = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-review.py')))
HTTPS, X, LAB, UPGRADE = REVIEW['HTTPS'], REVIEW['X'], REVIEW['LAB'], REVIEW['UPGRADE']
require, shell, snapshot = HTTPS['require'], HTTPS['shell'], HTTPS['snapshot']
COUNT = 188


def fixture():
    # Keep the canonical endpoint, names and unique SNIs for the store and UI checks.
    rows = json.loads(X['fixture']())
    require(len(rows) == COUNT, 'Expected 188 synthetic Xray profiles')
    return b'\n'.join(json.dumps(part, indent=2).encode() for part in (rows[:94], rows[94:]))


def run(args):
    HTTPS['install_lab'](args)
    steps = [(200, gzip.compress(fixture(), mtime=0), 'gzip')]
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=steps) as server:
        shell('am start -W -n app.velum/.MainActivity', timeout=45)
        HTTPS['import_url']()
        REVIEW['consumed'](server)
        saved = snapshot(0, COUNT)
        X['select_by_sni'](HTTPS['FIRST'], COUNT)
        require(snapshot(COUNT - 1, COUNT) == saved, 'Selection changed subscription data')

        UPGRADE['guard'](installed=True)
        shell('am force-stop app.velum')
        require(not shell('pidof app.velum || true').strip(), 'App still running')
        UPGRADE['launch'](HTTPS['LAST'])
        require(snapshot(COUNT - 1, COUNT) == saved, 'Restart changed subscription data')
        UPGRADE['guard'](installed=True)
        REVIEW['consumed'](server)
    print('PASS HTTPS gzip, two Xray lists (94 + 94), 188 profiles and last XHTTP '
          'selection by SNI retained after restart', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
