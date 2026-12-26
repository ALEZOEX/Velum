#!/usr/bin/env python3
"""Import two Xray arrays across three gzip members in a disposable VelumLab.

Run python3 -IB scripts/test-android-subscription-members.py --disposable --apk lab.apk
in the fresh isolated AVD with the debug-only entry point described in
test-android-subscription-https.py. Discard the lab build and AVD afterwards.
"""
import argparse
import base64
import gzip
import json
from pathlib import Path
import runpy
import subprocess
import time
import zipfile


REVIEW = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-review.py')))
HTTPS, X, LAB, UPGRADE = REVIEW['HTTPS'], REVIEW['X'], REVIEW['LAB'], REVIEW['UPGRADE']
require, shell, snapshot = HTTPS['require'], HTTPS['shell'], HTTPS['snapshot']
COUNT = 188


def chunks(*, encoded=False):
    rows = json.loads(X['fixture']())
    require(len(rows) == COUNT, 'Expected 188 synthetic Xray profiles')
    empty = gzip.compress(b'', mtime=0)
    left, right = (json.dumps(part).encode() for part in (rows[:2], rows[2:]))
    if encoded:
        # A visible padding boundary distinguishes separately encoded lists
        # from a single Base64 document with MIME line wrapping.
        if len(left) % 3 == 0:
            left += b' '
        left, right = base64.encodebytes(left), base64.encodebytes(right)
    first = gzip.compress(left + b'\n', mtime=0)
    last = gzip.compress(right, mtime=0)
    # End both chunks on the first byte of the next gzip magic number.
    return empty + first[:1], first[1:] + last[:1], last[1:]


class Members(HTTPS['Fixture']):
    protocol_version = 'HTTP/1.1'

    def do_GET(self):
        server = self.server
        if (self.path != '/velum' or self.headers.get('User-Agent') != server.agent
                or self.headers.get('Host') != '10.0.2.2:19443' or not server.steps):
            server.unexpected = True
            self.send_error(400)
            return
        parts = server.steps.pop(0)
        self.send_response(200)
        self.send_header('Content-Type', getattr(server, 'payload_type', 'application/json'))
        self.send_header('profile-title', HTTPS['TITLE'])
        self.send_header('Content-Encoding', 'gzip')
        self.send_header('Transfer-Encoding', 'chunked')
        self.send_header('Connection', 'close')
        self.end_headers()
        for i, part in enumerate(parts):
            if i:
                # Encourage separate reads. The client may still buffer across chunks.
                time.sleep(0.1)
            self.wfile.write(b'%x\r\n' % len(part) + part + b'\r\n')
        self.wfile.write(b'0\r\n\r\n')


def run(args):
    HTTPS['install_lab'](args)
    encoded = args.base64_sections
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[chunks(encoded=encoded)]) as server:
        if encoded:
            server.payload_type = 'text/plain'
        server.RequestHandlerClass = Members
        shell('am start -W -n app.velum/.MainActivity', timeout=45)
        HTTPS['import_url']()
        REVIEW['consumed'](server)

        def check(selected):
            return snapshot(selected, COUNT, expected_format='encodedXray' if encoded else 'xray')

        saved = check(0)
        X['select_by_sni'](HTTPS['FIRST'], COUNT)
        require(check(COUNT - 1) == saved, 'Selection changed subscription data')

        UPGRADE['guard'](installed=True)
        shell('am force-stop app.velum')
        require(not shell('pidof app.velum || true').strip(), 'App still running')
        UPGRADE['launch'](HTTPS['LAST'])
        require(check(COUNT - 1) == saved, 'Restart changed subscription data')
        UPGRADE['guard'](installed=True)
        REVIEW['consumed'](server)
    kind = 'Base64 sections' if encoded else 'JSON'
    print(f'PASS chunked HTTPS gzip (empty + 2 + 186), {kind}, 188 profiles and last XHTTP '
          'selection by SNI retained after restart', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--base64-sections', action='store_true')
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
