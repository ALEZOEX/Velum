#!/usr/bin/env python3
"""Check the two-ABI Flutter debug or release APK without extracting or executing it."""
import argparse
from pathlib import Path
import re
import struct
import subprocess
import zipfile


DEFAULT_APK = Path(__file__).resolve().parents[1] / 'app/build/app/outputs/flutter-apk/app-debug.apk'
MACHINES = {'arm64-v8a': 183, 'x86_64': 62}  # ELF EM_AARCH64, EM_X86_64
# VpnEngine.kt calls System.loadLibrary("velum"), so the filename must match.
LIBRARIES = ('libvelum.so', 'libflutter.so')


def check_apk(path, release=False, abi=None):
    expected = [abi] if abi else list(MACHINES)
    required = {'AndroidManifest.xml', 'classes.dex'}
    kernel = 'assets/flutter_assets/kernel_blob.bin'
    if release:
        required.update(f'lib/{abi}/libapp.so' for abi in expected)
    else:
        required.add(kernel)
    required.update(f'lib/{abi}/{name}' for abi in expected for name in LIBRARIES)
    with zipfile.ZipFile(path) as apk:
        seen = set()
        for entry in apk.infolist():
            name = entry.filename
            if release and (name == kernel or 'velum-hy2-lab-ca.pem' in name):
                raise ValueError(f'non-release component: {name}')
            if release and not entry.is_dir() and b'velum-hy2-lab-ca.pem' in apk.read(entry):
                raise ValueError(f'lab trust configuration in {name}')
            if name in seen:
                raise ValueError(f'duplicate ZIP entry: {name}')
            seen.add(name)
            if name in required and not entry.file_size:
                raise ValueError(f'empty APK component: {name}')
            if not name.startswith('lib/') or name == 'lib/':
                continue
            parts = name.split('/')
            abi = parts[1]
            if abi not in expected:
                raise ValueError(f'unexpected ABI: {abi}')
            if entry.is_dir():
                continue
            if len(parts) != 3 or not name.endswith('.so'):
                raise ValueError(f'unexpected native library path: {name}')
            with apk.open(entry) as library:
                header = library.read(64)
                if not release and parts[2] == 'libvelum.so' and b'velum-hy2-lab-ca.pem' in library.read():
                    raise ValueError(f'lab-only trust configuration in {name}')
            if (len(header) != 64 or not header.startswith(b'\x7fELF\x02\x01\x01') or
                    struct.unpack_from('<HH', header, 16) != (3, MACHINES[abi])):
                raise ValueError(f'expected an ELF64 shared object for {abi}: {name}')
        missing = required - seen
        if missing:
            raise ValueError('missing APK components: ' + ', '.join(sorted(missing)))
        corrupt = apk.testzip()
        if corrupt:
            raise ValueError(f'bad ZIP checksum: {corrupt}')


def check_callback(apk, tool):
    # JNI_OnLoad is the only caller. The method is invisible to the shrinker.
    output = subprocess.check_output([tool, str(apk)], stderr=subprocess.STDOUT)
    method = (
        rb"\(in Lapp/velum/VpnEngine;\)\s+name\s+: 'protectSocket'\s+"
        rb"type\s+: '\(I\)Z'\s+access\s+: 0x[0-9a-fA-F]+ \(PUBLIC STATIC\b"
    )
    if not re.search(method, output):
        raise ValueError('missing static JNI callback VpnEngine.protectSocket(int)')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('apk', nargs='?', default=DEFAULT_APK, type=Path)
    parser.add_argument('--release', action='store_true', help='require AOT libraries and reject debug and lab assets')
    parser.add_argument('--dexdump', default='dexdump', help='Android SDK tool for release callback validation')
    parser.add_argument('--abi', choices=MACHINES, help='require exactly this architecture for a split APK')
    args = parser.parse_args()
    try:
        check_apk(args.apk, args.release, args.abi)
        if args.release:
            check_callback(args.apk, args.dexdump)
    except (subprocess.CalledProcessError, OSError, ValueError, RuntimeError, zipfile.BadZipFile) as error:
        parser.exit(1, f'Invalid APK: {error}\n')
    variant = 'release' if args.release else 'debug'
    target = args.abi or 'arm64-v8a and x86_64'
    print(f'{args.apk}: verified Flutter {variant} assets, libvelum.so and libflutter.so for {target}')
