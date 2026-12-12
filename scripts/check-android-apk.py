#!/usr/bin/env python3
"""Check the two-ABI Flutter debug APK without extracting or executing it."""
import argparse
from pathlib import Path
import struct
import zipfile


DEFAULT_APK = Path(__file__).resolve().parents[1] / 'app/build/app/outputs/flutter-apk/app-debug.apk'
MACHINES = {'arm64-v8a': 183, 'x86_64': 62}  # ELF EM_AARCH64, EM_X86_64
# VpnEngine.kt calls System.loadLibrary("velum"), so the filename must match.
LIBRARIES = ('libvelum.so', 'libflutter.so')


def check_apk(path):
    required = {'AndroidManifest.xml', 'classes.dex', 'assets/flutter_assets/kernel_blob.bin'}
    required.update(f'lib/{abi}/{name}' for abi in MACHINES for name in LIBRARIES)
    with zipfile.ZipFile(path) as apk:
        seen = set()
        for entry in apk.infolist():
            name = entry.filename
            if name in seen:
                raise ValueError(f'duplicate ZIP entry: {name}')
            seen.add(name)
            if name in required and not entry.file_size:
                raise ValueError(f'empty APK component: {name}')
            if not name.startswith('lib/') or name == 'lib/':
                continue
            parts = name.split('/')
            abi = parts[1]
            if abi not in MACHINES:
                raise ValueError(f'unexpected ABI: {abi}')
            if entry.is_dir():
                continue
            if len(parts) != 3 or not name.endswith('.so'):
                raise ValueError(f'unexpected native library path: {name}')
            with apk.open(entry) as library:
                header = library.read(64)
                if parts[2] == 'libvelum.so' and b'velum-hy2-lab-ca.pem' in library.read():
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


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('apk', nargs='?', default=DEFAULT_APK, type=Path)
    args = parser.parse_args()
    try:
        check_apk(args.apk)
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as error:
        parser.exit(1, f'Invalid APK: {error}\n')
    print(f'{args.apk}: verified Flutter debug assets, libvelum.so and libflutter.so for arm64-v8a and x86_64')
