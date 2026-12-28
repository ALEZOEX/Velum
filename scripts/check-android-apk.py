#!/usr/bin/env python3
"""Check a universal or per-ABI Flutter APK without extracting or executing it."""
import argparse
import copy
from pathlib import Path
import re
import stat
import struct
import subprocess
import zipfile
import zlib


DEFAULT_APK = Path(__file__).resolve().parents[1] / 'app/build/app/outputs/flutter-apk/app-debug.apk'
MACHINES = {'arm64-v8a': 183, 'x86_64': 62}  # ELF EM_AARCH64, EM_X86_64
# VpnEngine.kt calls System.loadLibrary("velum"), so the filename must match.
LIBRARIES = ('libvelum.so', 'libflutter.so')
LAB_CA = b'velum-hy2-lab-ca.pem'
LAB_MARKERS = (LAB_CA, b'velum-subscription-lab.pem', b'velum-probe-lab.pem', b'velum-geo-lab.pem')
MARKER_OVERLAP = max(map(len, LAB_MARKERS)) - 1


def check_entries(entries):
    seen = set()
    for entry in entries:
        name = entry.filename
        # zipfile truncates filenames at NUL and may translate separators.
        if (entry.orig_filename != name or not name.isprintable() or
                '\\' in name or re.match(r'^[A-Za-z]:', name) or
                any(part in ('', '.', '..') for part in name.removesuffix('/').split('/'))):
            raise ValueError(f'ambiguous ZIP entry: {entry.orig_filename!r}')
        if name in seen:
            raise ValueError(f'duplicate ZIP entry: {name}')
        seen.add(name)
        expected = stat.S_IFDIR if entry.is_dir() else stat.S_IFREG
        if (stat.S_IFMT(entry.external_attr >> 16) not in (0, expected) or
                (entry.external_attr & 0x10 and not entry.is_dir()) or
                (entry.is_dir() and entry.file_size)):
            raise ValueError(f'invalid ZIP entry type: {name}')
        if entry.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
            raise ValueError(f'unsupported ZIP compression: {name}')
        if entry.compress_type == zipfile.ZIP_STORED and entry.compress_size != entry.file_size:
            raise ValueError(f'invalid ZIP stored size: {name}')
        if any(marker.decode() in name.lower() for marker in LAB_MARKERS):
            raise ValueError(f'lab trust configuration in ZIP name: {name}')
    for name in seen:
        if any(name[:i] in seen for i, char in enumerate(name) if char == '/'):
            raise ValueError(f'ZIP file also used as directory: {name}')
    return seen


def checked_header(apk, entry):
    # ZipExtFile clips decoded bytes at file_size. Allow one extra byte to
    # catch a short declared size even when the CRC matches just the prefix.
    probe = copy.copy(entry)
    probe.file_size += 1
    # Reading every member to EOF verifies its CRC. Keep enough overlap to
    # detect the lab marker across blocks, including the first 64 ELF bytes.
    size = 0
    header = tail = b''
    with apk.open(probe) as source:
        while chunk := source.read(1024 * 1024):
            if not size:
                header = chunk[:64]
            size += len(chunk)
            window = tail + chunk
            if any(marker in window for marker in LAB_MARKERS):
                raise ValueError(f'lab trust configuration in {entry.filename}')
            tail = window[-MARKER_OVERLAP:]
    if size != entry.file_size:
        raise ValueError(f'invalid ZIP uncompressed size: {entry.filename}')
    return header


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
        seen = check_entries(apk.infolist())
        missing = required - seen
        if missing:
            raise ValueError('missing APK components: ' + ', '.join(sorted(missing)))
        for entry in apk.infolist():
            name = entry.filename
            if release and name == kernel:
                raise ValueError(f'non-release component: {name}')
            if name in required and not entry.file_size:
                raise ValueError(f'empty APK component: {name}')
            header = checked_header(apk, entry)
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
            if (len(header) != 64 or not header.startswith(b'\x7fELF\x02\x01\x01') or
                    struct.unpack_from('<HH', header, 16) != (3, MACHINES[abi])):
                raise ValueError(f'expected an ELF64 shared object for {abi}: {name}')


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
    except (subprocess.CalledProcessError, OSError, EOFError, ValueError, RuntimeError,
            zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'Invalid APK: {error}\n')
    variant = 'release' if args.release else 'debug'
    target = args.abi or 'arm64-v8a and x86_64'
    print(f'{args.apk}: verified Flutter {variant} assets, libvelum.so and libflutter.so for {target}')
