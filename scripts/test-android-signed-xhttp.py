#!/usr/bin/env python3
"""Verify an imported Xray JSON server on the signed Android release.

Use the isolated AOSP 34 lab from test-android-signed-vpn.py. In the same
private network namespace run test-android-xhttp.py --observe-sni with a
fresh --profiles path. Pass that exact file here as --xhttp. The fixture
accepts only synthetic destinations and supplies disposable credentials.
Only the candidate APK is installed. Discard the lab on every exit.
"""
import json
from pathlib import Path
import runpy
import subprocess
from urllib.parse import parse_qs, urlsplit
import zipfile
import zlib


VPN = runpy.run_path(str(Path(__file__).with_name('test-android-signed-vpn.py')))
LAB, SIGNED, PREP = VPN['LAB'], VPN['SIGNED'], VPN['PREP']
require = LAB['require']


def fixture(path, *, full_xray=False):
    require(not path.is_symlink() and path.is_file() and path.stat().st_size <= 4096,
            'Expected the disposable XHTTP fixture')
    # Validate the address, port, path, SNI, key shape and nonce before any
    # synthetic input is put into the disposable device's Downloads folder.
    uri, nonce = LAB['xhttp_fixture'](path)
    endpoint = urlsplit(uri)
    query = parse_qs(endpoint.query, strict_parsing=True)
    outbound = {
        'protocol': 'vless', 'tag': 'proxy',
        'settings': {'vnext': [{
            'address': endpoint.hostname, 'port': endpoint.port,
            'users': [{'id': endpoint.username, 'encryption': 'none'}],
        }]},
        'streamSettings': {
            'network': 'xhttp', 'security': 'reality',
            'realitySettings': {
                'serverName': query['sni'][0], 'fingerprint': query['fp'][0],
                'publicKey': query['pbk'][0], 'shortId': query['sid'][0],
            },
            'xhttpSettings': {'path': query['path'][0], 'mode': query['mode'][0]},
        },
    }
    # Files use the ordinary importer. These extensions are deliberately
    # restricted to the separate, explicitly selected HTTPS Xray format.
    if full_xray:
        outbound['settings']['packetEncoding'] = 'xudp'
        stream = outbound['streamSettings']
        stream['sockopt'] = {'tcpKeepAliveIdle': 30, 'tcpKeepAliveInterval': 15}
        stream['xhttpSettings']['extra'] = {'xPaddingBytes': '100-1000', 'xmux': {
            'hKeepAlivePeriod': 25, 'hMaxReusableSecs': '3600-7200', 'maxConnections': 4,
        }}
    data = json.dumps([{'remarks': VPN['NAME'], 'outbounds': [outbound]}]).encode()
    return data, nonce


def check_traffic(witness, nonce, *, routes=None, **import_options):
    def traffic(before):
        for address in (LAB['IPV4'], LAB['IPV6']):
            LAB['http'](address, nonce, xhttp=True)
        if routes is not None:
            routes()
        require(LAB['sni_count'](witness) > before,
                'No new ClientHello with the expected XHTTP SNI')

    # Ignore server startup probes. A fresh request challenge and the
    # bidirectional TUN counters also have to pass on this connection.
    exercise = VPN['exercise'] if import_options else VPN['exercise_imported']
    exercise(LAB['sni_count'](witness), traffic, **import_options)


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=True)
    apk, code = SIGNED['candidate'](args)
    data, nonce = fixture(args.xhttp)
    witness = args.xhttp.with_name(args.xhttp.name + '.sni')
    LAB['sni_count'](witness)
    VPN['UPGRADE']['install'](apk, code, replace=False)
    check_traffic(witness, nonce, data=data, preview='JSON Xray · новых профилей — 1 из 1')
    print(f'PASS signed versionCode={code} Xray JSON, XHTTP Reality, SNI, '
          'dual-stack HTTP and disconnect', flush=True)


if __name__ == '__main__':
    parser = SIGNED['SIGNED']['signed_parser'](__doc__)
    parser.add_argument('--xhttp', required=True, type=Path)
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], VPN['ROUTES']['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, peer and APK inputs.\n')
