#!/usr/bin/env python3
"""Gate offline signing handoff after both release splits pass check-android-splits.sh."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import zipfile


# Build Tools 36.0.0. A nonzero exit alone also covers invalid signatures,
# unreadable APKs and failures in the Java launcher.
UNSIGNED = b'DOES NOT VERIFY\nERROR: Missing META-INF/MANIFEST.MF\n'


def check_unsigned(signer, apk):
    if not signer.is_file() or not os.access(signer, os.X_OK):
        raise ValueError('apksigner is missing or not executable')
    if not apk.is_file() or apk.is_symlink():
        raise ValueError('expected a regular split APK')
    result = subprocess.run([signer, 'verify', apk], stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=60)
    if result.returncode != 1 or result.stdout != UNSIGNED:
        raise ValueError(f'apksigner did not confirm an unsigned APK (exit {result.returncode})')
    # Even broken signature metadata must not enter an unsigned handoff.
    with apk.open('rb') as stream, zipfile.ZipFile(stream) as archive:
        if any(re.fullmatch(r'META-INF/(?:MANIFEST\.MF|[^/]+\.(?:SF|RSA|DSA|EC)|SIG-[^/]+)',
                            name, re.IGNORECASE) for name in archive.namelist()):
            raise ValueError('unexpected JAR signature metadata')
        # The APK Signing Block footer immediately precedes the ZIP directory.
        stream.seek(archive.start_dir - 16)
        if stream.read(16) == b'APK Sig Block 42':
            raise ValueError('unexpected APK Signing Block')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--apksigner', type=Path, required=True)
    parser.add_argument('splits', type=Path, nargs=2)
    args = parser.parse_args()
    try:
        for split in args.splits:
            check_unsigned(args.apksigner, split)
    except (OSError, ValueError, subprocess.TimeoutExpired, zipfile.BadZipFile) as error:
        parser.exit(1, f'Unsigned handoff refused: {error}\n')
