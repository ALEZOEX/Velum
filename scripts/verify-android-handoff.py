#!/usr/bin/env python3
"""Verify a velum-android-unsigned ZIP before writing its four files.

Supply the artifact digest and full commit from a separately verified run.
This does not inspect APK contents or signatures. Run check-android-splits.sh
on the resulting APKs before signing.
"""
import argparse
from contextlib import ExitStack
from copy import copy
import errno
import hashlib
import io
import os
from pathlib import Path
import re
import shutil
import stat
import tempfile
import zipfile
import zlib


MIB = 1024 * 1024
APK_LIMIT = 256 * MIB
ARCHIVE_LIMIT = 2 * APK_LIMIT + MIB
SOURCE = 'SOURCE_COMMIT'
SUMS = 'SHA256SUMS'
APKS = ('app-arm64-v8a-release.apk', 'app-x86_64-release.apk')
LIMITS = {SOURCE: 41, SUMS: 1024, **dict.fromkeys(APKS, APK_LIMIT)}


class BoundedReader(io.BufferedReader):
    # ZipFile loads the entire central directory before we can count entries.
    # Four short names need very little metadata. Payload reads use 1 MiB.
    def read(self, size=-1):
        if size < 0:
            size = os.fstat(self.fileno()).st_size - self.tell()
        if size > 2 * MIB:
            raise ValueError('oversized ZIP metadata or read')
        return super().read(size)


def snapshot(source, target, digest):
    # Parse and extract only the exact bytes that passed the outer SHA-256.
    total = 0
    checksum = hashlib.sha256()
    with source.open('rb') as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError('expected a regular ZIP file')
        while chunk := stream.read(MIB):
            total += len(chunk)
            if total > ARCHIVE_LIMIT:
                raise ValueError('archive too large')
            checksum.update(chunk)
            target.write(chunk)
    if checksum.hexdigest() != digest:
        raise ValueError('archive SHA-256 mismatch')
    target.seek(0)


def checked_chunks(archive, name):
    # ZipExtFile clips decoded bytes at file_size. Probe one byte further
    # so a valid CRC and SHA-256 for a prefix cannot mask a longer member.
    entry = archive.getinfo(name)
    probe = copy(entry)
    probe.file_size += 1
    size = 0
    with archive.open(probe) as stream:
        while chunk := stream.read(MIB):
            size += len(chunk)
            yield chunk
    if size != entry.file_size:
        raise ValueError(f'invalid uncompressed size: {name}')


def verify(archive, commit):
    entries = archive.infolist()
    if sorted(entry.orig_filename for entry in entries) != sorted(LIMITS):
        raise ValueError('expected exactly two release splits, SOURCE_COMMIT and SHA256SUMS')
    for entry in entries:
        name = entry.filename
        if (stat.S_IFMT(entry.external_attr >> 16) not in (0, stat.S_IFREG)
                or entry.external_attr & 0x10 or entry.flag_bits & 1):
            raise ValueError(f'expected a regular, unencrypted file: {name}')
        if entry.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
            raise ValueError(f'unsupported compression: {name}')
        if (not 0 < entry.file_size <= LIMITS[name]
                or entry.compress_type == zipfile.ZIP_STORED and entry.compress_size != entry.file_size):
            raise ValueError(f'invalid size: {name}')

    source = b''.join(checked_chunks(archive, SOURCE))
    if source != (commit + '\n').encode('ascii'):
        raise ValueError('SOURCE_COMMIT mismatch')
    # Rebuild the exact sha256sum output from android.yml. Never open paths
    # supplied by the manifest, even if they appear to be relative.
    hashes = {SOURCE: hashlib.sha256(source).hexdigest()}
    for name in APKS:
        checksum = hashlib.sha256()
        for chunk in checked_chunks(archive, name):
            checksum.update(chunk)
        hashes[name] = checksum.hexdigest()
    expected = ''.join(f'{digest}  {name}\n' for name, digest in hashes.items())
    if b''.join(checked_chunks(archive, SUMS)) != expected.encode('ascii'):
        raise ValueError('SHA256SUMS mismatch')


def remove_owned(path, original):
    try:
        if os.path.samestat(path.lstat(), original):
            if stat.S_ISDIR(original.st_mode):
                path.rmdir()
            else:
                path.unlink()
    except OSError as error:
        # Keep unrelated files and preserve the original extraction error.
        if error.errno not in (errno.ENOENT, errno.ENOTEMPTY):
            raise


def extract(archive, output):
    with ExitStack() as cleanup:
        output.mkdir(mode=0o700)
        cleanup.callback(remove_owned, output, output.lstat())
        for name in LIMITS:
            path = output / name
            with archive.open(name) as source, path.open('xb') as target:
                cleanup.callback(remove_owned, path, os.fstat(target.fileno()))
                shutil.copyfileobj(source, target, MIB)
        cleanup.pop_all()


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--archive', type=Path, required=True)
    parser.add_argument('--sha256', required=True, help='trusted ZIP digest in hex')
    parser.add_argument('--commit', required=True, help='full Git commit SHA')
    parser.add_argument('--output', type=Path, required=True, help='new directory in a trusted parent')
    args = parser.parse_args()
    if not re.fullmatch('[0-9a-fA-F]{64}', args.sha256):
        parser.error('expected 64 hex digits for --sha256')
    if not re.fullmatch('[0-9a-fA-F]{40}', args.commit):
        parser.error('expected 40 hex digits for --commit')
    try:
        with tempfile.TemporaryFile(buffering=0) as copy:
            snapshot(args.archive, copy, args.sha256.lower())
            with BoundedReader(copy) as reader, zipfile.ZipFile(reader) as archive:
                verify(archive, args.commit.lower())
                extract(archive, args.output)
    except (OSError, EOFError, ValueError, RuntimeError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'Android handoff failed: {error}\n')


if __name__ == '__main__':
    main()
