#!/usr/bin/env python3
"""Create private Linux client storage without replacing existing data."""
from contextlib import ExitStack
import os
from pathlib import Path
import secrets
import stat
import sys


def check_acl(fd):
    if {'system.posix_acl_access', 'system.posix_acl_default'}.intersection(os.listxattr(fd)):
        raise ValueError('Extended ACL requires manual review')


def prepare(home):
    if not home.is_absolute() or '..' in home.parts or home == Path(home.anchor):
        raise ValueError('Expected an absolute home directory below /')
    uid = os.geteuid()
    with ExitStack() as stack:
        def open_at(parent, name, flags):
            fd = os.open(name, flags | os.O_NOFOLLOW, 0o600, dir_fd=parent)
            stack.callback(os.close, fd)
            return fd

        flags = os.O_DIRECTORY | os.O_RDONLY
        parent = open_at(None, '/', flags)
        for index, name in enumerate(home.parts[1:]):
            parent = open_at(parent, name, flags)
            info = os.fstat(parent)
            # Like the installer, allow root-owned sticky ancestors such as /tmp.
            if index < len(home.parts) - 2 and info.st_uid == 0 and info.st_mode & stat.S_ISVTX:
                continue
            if info.st_uid not in (0, uid) or info.st_mode & 0o022:
                raise ValueError('Unsafe home directory or ancestor')
            check_acl(parent)
        if info.st_uid != uid:
            raise ValueError('Home directory belongs to another user')

        for name in ('.config', 'velum'):
            try:
                os.mkdir(name, 0o700, dir_fd=parent)
            except FileExistsError:
                pass
            parent = open_at(parent, name, flags)
            info = os.fstat(parent)
            if info.st_uid != uid or info.st_mode & 0o022:
                raise ValueError('Unsafe client directory')
            check_acl(parent)

        try:
            token = open_at(parent, 'token', os.O_WRONLY | os.O_CREAT | os.O_EXCL)
        except FileExistsError:
            # Avoid opening devices even for a read. Recheck the opened inode below.
            entry = os.stat('token', dir_fd=parent, follow_symlinks=False)
            if not stat.S_ISREG(entry.st_mode):
                raise ValueError('Expected a regular token file')
            token = open_at(parent, 'token', os.O_RDONLY | os.O_NONBLOCK)
            info = os.fstat(token)
            if (not os.path.samestat(entry, info) or not stat.S_ISREG(info.st_mode)
                    or info.st_uid != uid or info.st_nlink != 1 or info.st_mode & 0o7000):
                raise ValueError('Unsafe token file')
            check_acl(token)
            data = os.read(token, 258).strip()
            if info.st_size > 257 or not 32 <= len(data) <= 255 or any(c < 33 or c > 126 for c in data):
                raise ValueError('Invalid existing client token')
        else:
            with os.fdopen(token, 'wb', closefd=False) as stream:
                stream.write(secrets.token_hex(32).encode() + b'\n')
        os.fchmod(parent, 0o700)
        os.fchmod(token, 0o600)


if __name__ == '__main__':
    home = Path.home()
    try:
        prepare(home)
    except (OSError, ValueError) as error:
        sys.exit(f'Cannot prepare client storage: {error}')
    print(f'Client directory: {home / ".config" / "velum"}')
    print('Token prepared; value is never printed.')
