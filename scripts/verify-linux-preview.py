#!/usr/bin/env python3
"""Verify a numbered Linux preview with its release checkout, without executing it."""
import argparse
import hashlib
from pathlib import Path, PurePosixPath
import re
import runpy
import shutil
import tarfile
import tempfile


PACKAGE = runpy.run_path(str(Path(__file__).with_name('package-desktop.py')))
MAX_ARCHIVE = 192 << 20
MAX_CONTENT = 512 << 20


def unpack(archive, root):
    files, dirs = set(), set()
    budget = MAX_CONTENT
    with tarfile.open(fileobj=archive, mode='r|gz') as payload:
        for index, entry in enumerate(payload):
            path = PurePosixPath(entry.name)
            if (index >= 4096 or path.as_posix() != entry.name or '..' in path.parts
                    or not path.parts or path.parts[0] != 'bundle' or entry.name in files
                    or entry.name in dirs or len(entry.name) > 1024 or entry.issparse()):
                raise ValueError('Unsafe or duplicate path in Linux preview')
            if entry.isdir() and entry.mode == 0o755 and entry.size == 0:
                dirs.add(entry.name)
                continue
            if (not entry.isfile() or path.parent.as_posix() not in dirs
                    or not 0 < entry.size <= budget):
                raise ValueError('Invalid Linux preview member or size')
            budget -= entry.size
            relative = path.relative_to('bundle').as_posix()
            mode = 0o755 if relative in PACKAGE['EXECUTABLES'] else 0o644
            if entry.mode != mode:
                raise ValueError('Unexpected mode in Linux preview')
            files.add(entry.name)
            # Never apply archived permissions, owners or links. root is private.
            output = root / relative
            output.parent.mkdir(parents=True, exist_ok=True)
            with payload.extractfile(entry) as source, output.open('xb') as target:
                shutil.copyfileobj(source, target)
            if output.stat().st_size != entry.size:
                raise ValueError('Truncated preview member')
    expected_dirs = {p.as_posix() for name in files for p in PurePosixPath(name).parents if p.parts}
    if not files or dirs != expected_dirs:
        raise ValueError('Incomplete directory tree')
    return files


def verify(path, expected, version):
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+-alpha\.[1-9][0-9]*-preview\.[1-9][0-9]*', version):
        raise ValueError('Invalid preview version')
    if not re.fullmatch(r'[a-f0-9]{64}', expected) or not 0 < path.stat().st_size <= MAX_ARCHIVE:
        raise ValueError('Invalid digest or archive size')
    with tempfile.TemporaryDirectory() as work:
        root = Path(work) / 'bundle'
        # Use a private snapshot so even replacement of the supplied file
        # between digest verification and reading cannot change the input.
        with path.open('rb') as source, tempfile.TemporaryFile(dir=work) as copy:
            checksum = hashlib.sha256()
            while data := source.read(1024 * 1024):
                if copy.tell() + len(data) > MAX_ARCHIVE:
                    raise ValueError('Preview too large')
                checksum.update(data)
                copy.write(data)
            if checksum.hexdigest() != expected:
                raise ValueError('Preview checksum mismatch')
            copy.seek(0)
            files = unpack(copy, root)
        if 'bundle/bin/LICENSE.sing-box' not in files:
            raise ValueError('Missing sing-box license')
        manifest = PACKAGE['files_for']('linux', root, root / 'bin')
        if files != {'bundle/' + name for name in manifest}:
            raise ValueError('Unexpected or missing preview files')
        for name, reference in manifest.items():
            extracted = root / name
            if extracted != reference:
                PACKAGE['verify_member'](reference, extracted.open('rb'))
        app = (root / 'lib/libapp.so').read_bytes()
        if not re.search(re.escape(version.encode('ascii')) + rb'(?![.0-9a-zA-Z-])', app):
            raise ValueError('Preview version missing from release GUI')
    return len(files)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    parser.add_argument('--sha256', required=True)
    parser.add_argument('--version', required=True)
    args = parser.parse_args()
    count = verify(args.archive, args.sha256, args.version)
    print(f'Passed Linux {args.version}: {count} files, SHA-256 {args.sha256}')
