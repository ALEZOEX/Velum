#!/usr/bin/python3
"""Privileged Linux service file transaction. No networking is configured here."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import secrets
import socket
import signal
import stat
import subprocess
import sys
import time
import urllib.request

BASE = Path('/usr/local/lib/velum')
CONFIG = Path('/etc/velum')
UNIT = Path('/etc/systemd/system/velum.service')
OWNER_SERVICE = 'velum-owner.service'
OWNER_SOCKET = 'velum-owner.socket'
OWNER_PATH = Path('/run/velum-owner/lookup.sock')
POLICY = Path('/usr/share/polkit-1/actions/app.velum.service.policy')
GUARD = 'velum_guard.py'
GUARD_RUN = Path('/run/velum-guard')
# Exact service-only policy from the pre-manifest shell installer.
LEGACY_POLICY_SHA256 = '14c385980bce324c0e820b8dc7a6e805f05a84b719995e56183d975e703a2ff9'
NAMES = {GUARD, 'velumd', 'sing-box', 'xray', 'install-service.sh',
         'uninstall-service.sh', 'velum-service-control',
         'linux_service_installer.py', 'app.velum.service.policy', 'manifest.json'}
ENV = {'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'LANG': 'C', 'LC_ALL': 'C'}
NOFOLLOW = os.O_NOFOLLOW | os.O_CLOEXEC


class InstallError(Exception):
    pass


def check_info(info, path, owners, directory=False, private=False):
    expected = stat.S_ISDIR if directory else stat.S_ISREG
    if (not expected(info.st_mode) or info.st_uid not in owners
            or info.st_mode & (0o077 if private else 0o022)
            or (not directory and info.st_nlink != 1)):
        raise InstallError(f'Untrusted owner, permissions, type or hard links: {path} '
                           f'(uid={info.st_uid}, gid={info.st_gid}, mode={oct(info.st_mode)}, links={info.st_nlink})')


def check_acl(fd, path):
    # Reject extended/default ACLs instead of trying to interpret or repair them.
    if any(x in os.listxattr(fd) for x in ('system.posix_acl_access', 'system.posix_acl_default')):
        raise InstallError(f'Extended ACL requires manual review: {path}')


def open_dir(path, owners=(0,), source=False):
    path = Path(path)
    if not path.is_absolute() or '..' in path.parts:
        raise InstallError(f'Absolute path without .. required: {path}')
    fd = os.open('/', os.O_RDONLY | os.O_DIRECTORY | NOFOLLOW)
    try:
        current = Path('/')
        for part in path.parts[1:]:
            current = current / part
            child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = child
            info = os.fstat(fd)
            # A sticky ancestor (e.g. /tmp) cannot replace an owned child.
            sticky = source and info.st_uid == 0 and info.st_mode & stat.S_ISVTX
            if not sticky:
                check_info(info, current, (0, *owners) if source else owners, directory=True)
                check_acl(fd, current)
        return fd
    except BaseException:
        os.close(fd)
        raise


def read_file(path, owners=(0,), executable=False, private=False, source=False, limit=None):
    parent = open_dir(Path(path).parent, owners, source)
    try:
        fd = os.open(Path(path).name, os.O_RDONLY | os.O_NONBLOCK | NOFOLLOW, dir_fd=parent)
        try:
            info = os.fstat(fd)
            check_info(info, path, owners, private=private)
            check_acl(fd, path)
            if executable and not info.st_mode & 0o111:
                raise InstallError(f'Not executable: {path}')
            if limit is not None and info.st_size > limit:
                raise InstallError(f'File too large: {path}')
            with os.fdopen(os.dup(fd), 'rb') as stream:
                data = stream.read() if limit is None else stream.read(limit + 1)
            if limit is not None and len(data) > limit:
                raise InstallError(f'File too large: {path}')
            # Read into an immutable snapshot before any privileged publication.
            after = os.fstat(fd)
            if (info.st_size, info.st_mtime_ns, info.st_ctime_ns) != (after.st_size, after.st_mtime_ns, after.st_ctime_ns):
                raise InstallError(f'Source changed while being read: {path}')
            return data, stat.S_IMODE(info.st_mode)
        finally:
            os.close(fd)
    finally:
        os.close(parent)


class Directory:
    """Pinned, root-owned directory; all writes are relative to this handle."""
    def __init__(self, path):
        self.path = Path(path)
        self.fd = open_dir(path)

    def close(self):
        os.close(self.fd)

    def names(self):
        # Refresh the directory cursor after publishing through this handle.
        # On btrfs the first listing may otherwise predate the staged files.
        os.lseek(self.fd, 0, os.SEEK_SET)
        return set(os.listdir(self.fd))

    def exists(self, name, *, directory=None):
        try:
            info = os.stat(name, dir_fd=self.fd, follow_symlinks=False)
            return directory is None or os.path.samestat(info, os.fstat(directory.fd))
        except FileNotFoundError:
            return False

    def snapshot(self, name):
        if not self.exists(name):
            return None
        fd = os.open(name, os.O_RDONLY | os.O_NONBLOCK | NOFOLLOW, dir_fd=self.fd)
        try:
            info = os.fstat(fd)
            check_info(info, self.path / name, (0,))
            check_acl(fd, self.path / name)
            with os.fdopen(os.dup(fd), 'rb') as stream:
                return stream.read(), stat.S_IMODE(info.st_mode)
        finally:
            os.close(fd)

    def write(self, name, data, mode):
        temporary = '.velum-write-' + secrets.token_hex(12)
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | NOFOLLOW, mode, dir_fd=self.fd)
        try:
            with os.fdopen(fd, 'wb') as stream:
                stream.write(data)
                stream.flush()
                os.fchmod(stream.fileno(), mode)
                os.fsync(stream.fileno())
                check_info(os.fstat(stream.fileno()), self.path / name, (0,))
                check_acl(stream.fileno(), self.path / name)
            os.replace(temporary, name, src_dir_fd=self.fd, dst_dir_fd=self.fd)
            os.fsync(self.fd)
        finally:
            if self.exists(temporary):
                os.unlink(temporary, dir_fd=self.fd)

    def restore(self, name, snapshot):
        if self.snapshot(name) == snapshot:
            return
        if snapshot is None:
            if self.exists(name):
                os.unlink(name, dir_fd=self.fd)
        else:
            self.write(name, *snapshot)


class RecoveryBackup:
    """Private originals survive even if restoring them fails. No auto replay."""
    def __init__(self, parent, snapshots, state):
        self.parent = parent
        self.name = '.velum-recovery-' + secrets.token_hex(12)
        os.mkdir(self.name, 0o700, dir_fd=parent.fd)
        self.directory = Directory(parent.path / self.name)
        self.names = set(snapshots) | {'state.json'}
        try:
            state['modes'] = {}
            for name, snapshot in snapshots.items():
                state['modes'][name] = snapshot[1] if snapshot else None
                if snapshot:
                    self.directory.write(name, snapshot[0], 0o600)
            self.directory.write('state.json', json.dumps(state, sort_keys=True).encode() + b'\n', 0o600)
            os.fsync(parent.fd)
        except BaseException:
            try:
                self.discard()
            finally:
                self.directory.close()
            raise

    def discard(self):
        check_info(os.fstat(self.directory.fd), self.directory.path, (0,), directory=True, private=True)
        names = self.directory.names()
        if not names <= self.names:
            raise InstallError(f'Unknown files in recovery backup: {self.directory.path}')
        for name in names:
            self.directory.snapshot(name)  # Refuse unsafe objects, including links.
        for name in names:
            os.unlink(name, dir_fd=self.directory.fd)
        os.rmdir(self.name, dir_fd=self.parent.fd)


def clear_recovery(recovery):
    if recovery is not None:
        try:
            recovery.discard()
        except (OSError, InstallError) as error:
            print(f'Velum: completed transaction; private recovery backup retained at {recovery.directory.path}: {error}', file=sys.stderr)


def tree(path):
    """Validate every object; never walk/delete unknown descendants."""
    directory = Directory(path)
    try:
        names = directory.names()
        if not names <= NAMES:
            raise InstallError(f'Unrecognized files in {path}: {sorted(names - NAMES)}; nothing will be removed')
        snapshots = {name: directory.snapshot(name) for name in names}
        for name, (_, mode) in snapshots.items():
            if name not in ('manifest.json', 'app.velum.service.policy') and not mode & 0o111:
                raise InstallError(f'Installed executable has no execute permission: {path / name}')
        if GUARD in names and 'manifest.json' not in names:
            raise InstallError('Refusing to replace an unowned Kill Switch helper')
        if 'manifest.json' in snapshots:
            manifest = json.loads(snapshots['manifest.json'][0])
            hashes = manifest['files']
            if manifest.get('format') != 1 or set(hashes) != names - {'manifest.json'}:
                raise InstallError(f'Invalid ownership manifest: {path}')
            for name, digest in hashes.items():
                if hashlib.sha256(snapshots[name][0]).hexdigest() != digest:
                    raise InstallError(f'Installed file differs from ownership manifest: {path / name}')
        return directory, snapshots
    except BaseException:
        directory.close()
        raise


def verified_files(parent, name, directory, expected, *, partial=False):
    """Recheck the pinned tree against the pre-rename snapshot, including legacy files."""
    path = parent.path / name
    if directory is None or not parent.exists(name, directory=directory):
        raise InstallError(f'Missing or replaced service directory: {path}')
    check_info(os.fstat(directory.fd), path, (0,), directory=True)
    check_acl(directory.fd, path)
    names = directory.names()
    if (not names <= expected.keys() or (not partial and names != expected.keys())
            or any(directory.snapshot(child) != expected[child] for child in names)):
        raise InstallError(f'Service files changed during transaction: {path}')
    return names


def remove_tree(parent, name, directory, expected, *, partial=False):
    for child in verified_files(parent, name, directory, expected, partial=partial):
        os.unlink(child, dir_fd=directory.fd)
    os.rmdir(name, dir_fd=parent.fd)


def restore_tree(parent, saved_name, old_directory, old_tree, stage=None, staged=None):
    # SIGTERM can arrive after either rename succeeds. Verify the original
    # before deleting a published replacement or restarting the service.
    if old_directory is not None:
        if parent.exists(BASE.name, directory=old_directory):
            verified_files(parent, BASE.name, old_directory, old_tree)
            return
        verified_files(parent, saved_name, old_directory, old_tree)
    if parent.exists(BASE.name):
        remove_tree(parent, BASE.name, stage, staged)
    if old_directory is not None:
        os.rename(saved_name, BASE.name, src_dir_fd=parent.fd, dst_dir_fd=parent.fd)


def systemctl(*args, check=True):
    result = subprocess.run(['/usr/bin/systemctl', *args], env=ENV, capture_output=True, text=True)
    if check and result.returncode:
        raise InstallError(f'systemctl {" ".join(args)} failed: {result.stderr.strip()}')
    return result.returncode == 0


def reset_activation_limits(verified):
    # Each unit has an independent start counter. Only a verified, explicit
    # start or rollback may reset them. A legacy installation has no helper.
    # systemd's automatic restart limits remain unchanged.
    names = [name for name in (UNIT.name, OWNER_SOCKET, OWNER_SERVICE) if verified[name]]
    if not names or names[0] != UNIT.name:
        raise InstallError('Cannot start a missing Velum installation')
    systemctl('reset-failed', *names)


def service_state():
    # A query error can have the same exit status as a disabled unit. Only
    # proceed with stable states the rollback can actually reproduce.
    def query(command, states):
        result = subprocess.run(['/usr/bin/systemctl', command, 'velum.service'],
                                env=ENV, capture_output=True, text=True)
        key = result.returncode, result.stdout.strip()
        if result.stderr.strip() or key not in states:
            raise InstallError(f'Cannot establish velum.service state with systemctl {command}')
        return states[key]

    active = query('is-active', {(0, 'active'): True, (3, 'inactive'): False, (3, 'failed'): False})
    enabled = query('is-enabled', {(0, 'enabled'): True, (1, 'disabled'): False})
    return active, enabled


def verify_unit_fragment(snapshots):
    # Check the effective systemd configuration, including runtime and vendor
    # overrides. A previously missing unit can acquire drop-ins on reload.
    for name, snapshot in snapshots.items():
        result = subprocess.run(['/usr/bin/systemctl', 'show', '--all',
                                 '--property=FragmentPath,DropInPaths,LoadState', name],
                                env=ENV, capture_output=True, text=True)
        if result.returncode or result.stderr.strip():
            raise InstallError(f'Cannot establish the loaded unit {name}: {result.stderr.strip()}')
        properties = dict(line.split('=', 1) for line in result.stdout.splitlines())
        if properties.get('DropInPaths') != '':
            raise InstallError(f'Cannot verify {name} without drop-ins')
        state, path = ('loaded', str(UNIT.parent / name)) if snapshot else ('not-found', '')
        if properties.get('FragmentPath') != path or properties.get('LoadState') != state:
            raise InstallError(f'Refusing to replace/control an unowned unit: {name}')


def verify_owner_path(installed):
    # systemd may unlink a stale Unix socket before binding. Never claim
    # a pre-existing endpoint on a first install or a legacy upgrade.
    try:
        directory = Directory(OWNER_PATH.parent)
    except FileNotFoundError:
        return
    try:
        info = os.fstat(directory.fd)
        if stat.S_IMODE(info.st_mode) != 0o700 or info.st_gid != 0:
            raise InstallError(f'Unsafe owner socket directory: {OWNER_PATH.parent}')
        if directory.exists(OWNER_PATH.name):
            node = os.stat(OWNER_PATH.name, dir_fd=directory.fd, follow_symlinks=False)
            if (not installed or not stat.S_ISSOCK(node.st_mode) or node.st_nlink != 1
                    or node.st_uid or node.st_gid or stat.S_IMODE(node.st_mode) != 0o600):
                raise InstallError(f'Unowned or unsafe socket: {OWNER_PATH}')
    finally:
        directory.close()


def layout(script):
    # Deliberately do not resolve symlinks or use cwd/HOME/PATH.
    folder = Path(script).parent
    if folder == BASE:
        return {name: folder / name for name in NAMES - {'manifest.json'}}
    if folder.name != 'scripts':
        raise InstallError('Expected repository/scripts or /usr/local/lib/velum installer layout')
    root = folder.parent
    return {
        'velumd': root / 'bin/velumd', 'sing-box': root / 'bin/sing-box', 'xray': root / 'bin/xray',
        'install-service.sh': folder / 'install-linux-service.sh',
        'uninstall-service.sh': folder / 'uninstall-linux-service.sh',
        GUARD: folder / 'linux-guard' / GUARD,
        'linux_service_installer.py': folder / 'linux_service_installer.py',
        'velum-service-control': root / 'packaging/linux/velum-service-control',
        'app.velum.service.policy': root / 'packaging/linux/app.velum.service.policy',
    }


def owner_units(uid, gid):
    if any(type(value) is not int or not 0 < value < 2**32 - 1 or value == 65535
           for value in (uid, gid)):
        raise InstallError('An unprivileged GUI user and primary group are required')
    return {
        OWNER_SOCKET: (f'''[Unit]
Description=Velum process lookup socket
PartOf=velum.service

[Socket]
ListenSequentialPacket={OWNER_PATH}
SocketUser=root
SocketGroup=root
SocketMode=0600
DirectoryMode=0700
RemoveOnStop=yes
Accept=no
'''.encode(), 0o644),
        OWNER_SERVICE: (f'''[Unit]
Description=Velum process lookup
PartOf=velum.service
BindsTo=velum-owner.socket
After=velum-owner.socket

[Service]
User={uid}
Group={gid}
ExecStart=/usr/local/lib/velum/velumd --socket-owner
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=
AmbientCapabilities=
ProtectSystem=strict
ProtectHome=yes
InaccessiblePaths=-/etc/velum -/run/velum -/run/velum-tun
PrivateDevices=yes
PrivateTmp=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_UNIX
SystemCallArchitectures=native
SystemCallFilter=~ptrace process_vm_readv process_vm_writev
'''.encode(), 0o644),
    }


def unit_bytes(xray, interface, *, legacy=False, cache=True, owner_uid=None, guard=True):
    dependencies = environment = ''
    if owner_uid is not None:
        dependencies = 'Requires=velum-owner.socket\nAfter=velum-owner.socket\n'
        environment = f'Environment=VELUM_OWNER_UID={owner_uid}\n'
    geo = 'CacheDirectory=velum-geodata\nCacheDirectoryMode=0700\n' if cache and not legacy else ''
    # legacy is for exact comparison with pre-recovery units only.
    hooks = '' if legacy else ('ExecStartPre=/usr/local/lib/velum/velumd --recover-tun\n'
                               'ExecStopPost=/usr/local/lib/velum/velumd --recover-tun\n')
    guard_dir = ' velum-guard' if guard and owner_uid is not None else ''
    runtime = 'velum' if legacy else (f'velum velum-tun{guard_dir}\n'
                                      '# Preserve the ownership journal across service SIGKILL/restart.\n'
                                      'RuntimeDirectoryPreserve=yes')
    extra = (' --xray /usr/local/lib/velum/xray' if xray else '')
    if interface:
        extra += ' --interface ' + interface
    return f'''[Unit]
Description=Velum network service
After=network-online.target
{dependencies}Wants=network-online.target
ConditionPathExists=/dev/net/tun

[Service]
Type=simple
User=root
Group=root
{hooks}ExecStart=/usr/local/lib/velum/velumd --tun --core /usr/local/lib/velum/sing-box --token-file /etc/velum/token{extra}
Restart=on-failure
RestartSec=2
TimeoutStopSec=12
KillMode=control-group
RuntimeDirectory={runtime}
RuntimeDirectoryMode=0700
{geo}{environment}Environment=TMPDIR=/run/velum
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
DevicePolicy=closed
DeviceAllow=/dev/net/tun rw
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
'''.encode()


def owned_unit(snapshot):
    if snapshot is None:
        return False
    # Allow only unit configurations this installer (including the old shell one)
    # produces. A matching ExecStart substring alone does not establish ownership.
    text = snapshot[0].decode()
    match = re.search(r'^ExecStart=.* --interface ([a-zA-Z0-9_.:-]{1,64})$', text, re.M)
    interface = match[1] if match else ''
    xray = ' --xray /usr/local/lib/velum/xray' in text
    owner = re.search(r'^Environment=VELUM_OWNER_UID=([1-9][0-9]{0,9})$', text, re.M)
    if owner:
        uid = int(owner[1])
        return uid < 2**32 - 1 and uid != 65535 and snapshot[0] in (
            unit_bytes(xray, interface, owner_uid=uid),
            unit_bytes(xray, interface, owner_uid=uid, guard=False),
        )
    return snapshot[0] in (
        unit_bytes(xray, interface),
        unit_bytes(xray, interface, cache=False),
        unit_bytes(xray, interface, legacy=True),
    )


def installed_units(units, old_tree):
    snapshots = {name: units.snapshot(name) for name in (UNIT.name, OWNER_SOCKET, OWNER_SERVICE)}
    main = snapshots[UNIT.name]
    if main and not owned_unit(main):
        raise InstallError('Existing velum.service is not managed by this installer')
    expected = {}
    if main and b'Environment=VELUM_OWNER_UID=' in main[0]:
        manifest = (old_tree or {}).get('manifest.json')
        if not manifest:
            raise InstallError('Missing Velum owner manifest')
        identity = json.loads(manifest[0])
        uid = identity.get('gui_uid')
        expected = owner_units(uid, identity.get('gui_gid'))
        if f'Environment=VELUM_OWNER_UID={uid}\n'.encode() not in main[0]:
            raise InstallError('Velum owner UID differs from the installation manifest')
    for name in (OWNER_SOCKET, OWNER_SERVICE):
        if snapshots[name] != expected.get(name):
            raise InstallError(f'Unowned or missing Velum unit: {name}')
    return snapshots


def check_units(units, expected):
    for name, snapshot in expected.items():
        if units.snapshot(name) != snapshot:
            raise InstallError(f'Unit changed during transaction: {name}')


def replace_units(units, before, after, attempted, *, rollback=False):
    # A failed rename/unlink or an interruption after it may leave either
    # snapshot, but only for a file we actually attempted to change.
    expected = after.copy() if rollback else before.copy()
    if rollback:
        for name in attempted:
            if units.snapshot(name) == before[name]:
                expected[name] = before[name]
    check_units(units, expected)
    for name, snapshot in after.items():
        if expected[name] == snapshot:
            continue
        check_units(units, {name: expected[name]})
        if not rollback:
            attempted.add(name)
        if snapshot is None:
            os.unlink(name, dir_fd=units.fd)
        else:
            units.write(name, *snapshot)
    check_units(units, after)


def guard_lease():
    # Serialize with guard enable and daemon TUN acquisition through publication,
    # rollback and removal. Stop/recovery do not need this namespace lock.
    lease = open('/proc/self/ns/net', 'rb', buffering=0)
    try:
        if not os.path.samestat(os.fstat(lease.fileno()), os.stat('/proc/1/ns/net')):
            raise InstallError('Service changes require the system network namespace')
        try:
            fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise InstallError('Velum Kill Switch or TUN change in progress; retry later') from error
        return lease
    except BaseException:
        lease.close()
        raise


def require_guard_disabled(installed):
    # The helper writes a private journal before any nft mutation and leaves
    # nft-used until reboot. Never clean up or interpret a pending journal here.
    used = False
    try:
        directory = Directory(GUARD_RUN)
    except FileNotFoundError:
        pass
    else:
        try:
            if stat.S_IMODE(os.fstat(directory.fd).st_mode) != 0o700:
                raise InstallError('Unsafe Velum Kill Switch runtime directory')
            names = directory.names()
            if names - {'nft-used'}:
                raise InstallError('Unresolved Velum Kill Switch state; recover and disable it before changing the service')
            if 'nft-used' in names:
                if read_file(GUARD_RUN / 'nft-used', private=True, limit=0) != (b'', 0o600):
                    raise InstallError('Unexpected Velum Kill Switch marker')
                used = True
        finally:
            directory.close()
    if not installed and not used:
        return
    try:
        listing = subprocess.run(['nft', '-jan', 'list', 'tables', 'inet'], env=ENV,
                                 capture_output=True, timeout=5, check=True)
    except FileNotFoundError:
        if not used:
            return  # nft is optional on systems which have never enabled the guard.
        raise InstallError('Restore nft to verify the Velum Kill Switch before changing the service') from None
    except subprocess.SubprocessError as error:
        raise InstallError('Cannot verify Velum Kill Switch state with nft') from error
    try:
        entries = json.loads(listing.stdout)['nftables']
        if (listing.stderr or not isinstance(entries, list) or not entries
                or set(entries[0]) != {'metainfo'} or not isinstance(entries[0]['metainfo'], dict)):
            raise ValueError
        for item in entries[1:]:
            table = item['table']
            if set(item) != {'table'} or table['family'] != 'inet' or not isinstance(table['name'], str) or not table['name']:
                raise ValueError
            if table['name'] == 'velum_guard':
                raise InstallError('Velum Kill Switch table still present; recover and disable it first')
    except (ValueError, KeyError, TypeError) as error:
        raise InstallError('Cannot verify Velum Kill Switch state from nft listing') from error


def require_tun_cleanup():
    # systemctl stop may succeed despite a failed ExecStopPost. Never discard
    # the recovery binary or journal in that case. Match daemon/tun_owner_linux.go.
    ns = os.stat('/proc/self/ns/net')
    path = Path('/run/velum-tun') / f'net-{ns.st_dev:x}-{ns.st_ino:x}'
    try:
        directory = Directory(path)
    except FileNotFoundError:
        return
    try:
        check_info(os.fstat(directory.fd), path, (0,), directory=True, private=True)
        if directory.exists('lock'):
            fd = os.open('lock', os.O_RDONLY | os.O_NONBLOCK | NOFOLLOW, dir_fd=directory.fd)
            try:
                check_info(os.fstat(fd), path / 'lock', (0,), private=True)
                check_acl(fd, path / 'lock')
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise InstallError('Velum TUN lease is still held; refusing to replace service files') from error
            finally:
                os.close(fd)
        if directory.exists('journal.json'):
            raise InstallError(f'Unresolved TUN recovery journal at {path}; review velum.service logs before retrying')
    finally:
        directory.close()


def ready():
    token, _ = read_file(CONFIG / 'token', private=True, limit=257)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    for _ in range(50):
        try:
            request = urllib.request.Request('http://127.0.0.1:27841/v1/status',
                                             headers={'Authorization': 'Bearer ' + token.decode().strip()})
            with opener.open(request, timeout=1) as response:
                if response.status == 200 and json.load(response).get('tunAllowed') is True:
                    return
        except (OSError, ValueError):
            pass
        time.sleep(.1)
    raise InstallError('Service did not expose its authenticated API; installation will be rolled back')


def transact(args, script):
    # All target directories and objects must be checked before stopping a service.
    handles = []
    def pin(path):
        handle = Directory(path)
        handles.append(handle)
        return handle
    try:
        parent, units, policies = pin(BASE.parent), pin(UNIT.parent), pin(POLICY.parent)
        config_parent = pin(CONFIG.parent)
        old_directory = old_tree = None
        if parent.exists(BASE.name):
            old_directory, old_tree = tree(BASE)
            handles.append(old_directory)
        config = pin(CONFIG) if config_parent.exists(CONFIG.name) else None
        old_units = installed_units(units, old_tree)
        attempted_units = set()
        old_unit, old_policy = old_units[UNIT.name], policies.snapshot(POLICY.name)
        old_token = config.snapshot('token') if config else None
        originals = {'unit': old_unit, 'policy': old_policy, 'token': old_token,
                     OWNER_SOCKET: old_units[OWNER_SOCKET], OWNER_SERVICE: old_units[OWNER_SERVICE]}
        if old_tree is not None and (not old_unit or not {'velumd', 'sing-box', 'install-service.sh', 'uninstall-service.sh'} <= set(old_tree)):
            raise InstallError('Existing service directory has no verifiable Velum installation; review manually')
        if old_token and (not old_unit or old_token[1] != 0o600):
            raise InstallError('Existing system token is not a private Velum service token')
        if old_policy:
            expected_policy = (old_tree or {}).get(POLICY.name)
            if expected_policy is None:
                # The shell installer stored the service-only policy in /usr/share.
                owned = (old_tree and 'manifest.json' not in old_tree
                         and hashlib.sha256(old_policy[0]).hexdigest() == LEGACY_POLICY_SHA256)
            else:
                owned = old_policy[0] == expected_policy[0]
            if not owned:
                raise InstallError('Existing Polkit policy is not managed by this installer')

        if old_units[OWNER_SOCKET] and args.action != 'status':
            verify_owner_path(True)
        if args.action in ('start', 'stop', 'restart', 'status'):
            if old_tree is None or not old_unit or not old_token:
                raise InstallError('Not a verified, complete Velum service installation')
            verify_unit_fragment(old_units)
            if args.action in ('start', 'restart'):
                check_units(units, old_units)
                reset_activation_limits(old_units)
            systemctl(args.action, 'velum.service', *(['--no-pager'] if args.action == 'status' else []))
            if args.action == 'stop':
                require_tun_cleanup()
            return

        handles.append(guard_lease())
        require_guard_disabled(GUARD in (old_tree or {}))

        if args.action == 'uninstall':
            if not old_unit and old_tree is None and not old_token and not old_policy:
                print('Velum service is already absent.')
                return
            if old_tree is None or not old_unit:
                raise InstallError('Incomplete installation: refusing automatic removal of unowned files')
            verify_unit_fragment(old_units)
            was_active, was_enabled = service_state()
            removed_units = dict.fromkeys(old_units)
            saved_name = '.velum-remove-' + secrets.token_hex(12)
            recovery = RecoveryBackup(config_parent, originals,
                                      {'action': 'uninstall', 'active': was_active, 'enabled': was_enabled,
                                       'binary_backup': str(parent.path / saved_name)})
            handles.append(recovery.directory)
            try:
                systemctl('disable', '--now', 'velum.service')
                require_tun_cleanup()
                os.rename(BASE.name, saved_name, src_dir_fd=parent.fd, dst_dir_fd=parent.fd)
                replace_units(units, old_units, removed_units, attempted_units)
                policies.restore(POLICY.name, None)
                if config:
                    config.restore('token', None)
                systemctl('daemon-reload')
            except BaseException as error:
                try:
                    restore_tree(parent, saved_name, old_directory, old_tree)
                    replace_units(units, removed_units, old_units, attempted_units, rollback=True)
                    policies.restore(POLICY.name, old_policy)
                    if config:
                        config.restore('token', old_token)
                    systemctl('daemon-reload')
                    verify_unit_fragment(old_units)
                    check_units(units, old_units)
                    systemctl('enable' if was_enabled else 'disable', 'velum.service')
                    if was_active:
                        verify_unit_fragment(old_units)
                        check_units(units, old_units)
                        reset_activation_limits(old_units)
                        systemctl('start', 'velum.service')
                        ready()
                except BaseException as rollback_error:
                    raise InstallError(f'{error}; UNINSTALL ROLLBACK INCOMPLETE: {rollback_error}. Review {BASE}, {parent.path / saved_name} and private originals {recovery.directory.path}') from error
                clear_recovery(recovery)
                raise
            clear_recovery(recovery)
            # Commit precedes deleting any binary. Delete only the validated
            # leaf set, never rm -rf or unrelated files under /etc/velum.
            try:
                remove_tree(parent, saved_name, old_directory, old_tree)
            except (OSError, InstallError) as error:
                print(f'Velum: service removed; old binary backup retained at {parent.path / saved_name}: {error}', file=sys.stderr)
            if config:
                try:
                    os.rmdir(CONFIG.name, dir_fd=config_parent.fd)
                except OSError:
                    pass  # Preserve extra data, without expanding removal scope.
            systemctl('reset-failed', 'velum.service', check=False)
            print('Velum service removed. GUI files and token are preserved.')
            return

        if args.interface is None and old_unit:
            previous = re.search(r'^ExecStart=.* --interface ([a-zA-Z0-9_.:-]{1,64})$', old_unit[0].decode(), re.M)
            args.interface = previous[1] if previous else ''
        sources = layout(script)
        if args.bin_dir:
            for name in ('velumd', 'sing-box', 'xray'):
                sources[name] = Path(args.bin_dir) / name
        payload = {}
        installed_source = Path(script).parent == BASE
        for name, path in sources.items():
            try:
                payload[name] = read_file(path, owners=(0,) if installed_source else (0, args.uid),
                                          executable=name != POLICY.name and (installed_source or name != GUARD),
                                          source=not installed_source)
            except FileNotFoundError:
                if name != 'xray':
                    raise
        if not payload[GUARD][0].startswith(b'#!/usr/bin/python3 -IS\n'):
            raise InstallError('Kill Switch helper requires an isolated Python interpreter')
        if old_tree and 'xray' in old_tree and 'xray' not in payload:
            raise InstallError('Xray companion is installed but absent from update; refusing to silently remove XHTTP support')
        token, _ = read_file(args.token_file, owners=(args.uid,), private=True, source=True, limit=257)
        token = token.strip()
        if not 32 <= len(token) <= 255 or any(c < 33 or c > 126 for c in token):
            raise InstallError('GUI token must contain 32..255 printable non-space bytes')
        verify_unit_fragment(old_units)
        if not old_units[OWNER_SOCKET]:
            verify_owner_path(False)
        new_units = {UNIT.name: (unit_bytes('xray' in payload, args.interface, owner_uid=args.uid), 0o644),
                     **owner_units(args.uid, args.gid)}
        was_active, was_enabled = service_state() if old_unit else (False, False)
        if not args.no_start and not was_active:
            with socket.socket() as listener:
                listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                try:
                    listener.bind(('127.0.0.1', 27841))
                except OSError as error:
                    raise InstallError('Port 27841 is occupied; no other process will be stopped') from error
        stage_name = '.velum-install-' + secrets.token_hex(12)
        saved_name = '.velum-backup-' + secrets.token_hex(12)
        os.mkdir(stage_name, 0o700, dir_fd=parent.fd)
        stage = pin(parent.path / stage_name)
        config_created = touched = False
        stop_pending = enable_attempted = start_attempted = False
        recovery = None
        staged = {}
        try:
            hashes = {}
            for name, (data, _) in payload.items():
                staged[name] = (data, 0o644 if name == 'app.velum.service.policy' else 0o755)
                stage.write(name, *staged[name])
                hashes[name] = hashlib.sha256(data).hexdigest()
            manifest = {'format': 1, 'files': hashes, 'gui_uid': args.uid, 'gui_gid': args.gid}
            staged['manifest.json'] = (json.dumps(manifest, sort_keys=True).encode() + b'\n', 0o644)
            stage.write('manifest.json', *staged['manifest.json'])
            os.fchmod(stage.fd, 0o755)
            recovery = RecoveryBackup(config_parent, originals,
                                      {'action': 'install', 'active': was_active, 'enabled': was_enabled,
                                       'config_existed': config is not None, 'stage': str(stage.path),
                                       'binary_backup': str(parent.path / saved_name)})
            handles.append(recovery.directory)
            if old_unit is not None:
                # An interruption during stop may already have taken the service down.
                touched = stop_pending = was_active
                systemctl('stop', 'velum.service')
                stop_pending = False
            require_tun_cleanup()
            touched = True
            if old_tree is not None:
                os.rename(BASE.name, saved_name, src_dir_fd=parent.fd, dst_dir_fd=parent.fd)
            os.rename(stage_name, BASE.name, src_dir_fd=parent.fd, dst_dir_fd=parent.fd)
            if config is None:
                os.mkdir(CONFIG.name, 0o700, dir_fd=config_parent.fd)
                config_created = True
                config = pin(CONFIG)
            config.write('token', token + b'\n', 0o600)
            replace_units(units, old_units, new_units, attempted_units)
            policies.write(POLICY.name, payload['app.velum.service.policy'][0], 0o644)
            systemctl('daemon-reload')
            verify_unit_fragment(new_units)
            check_units(units, new_units)
            if not args.no_start:
                enable_attempted = True
                systemctl('enable', 'velum.service')
                verify_unit_fragment(new_units)
                check_units(units, new_units)
                reset_activation_limits(new_units)
                start_attempted = True
                systemctl('start', 'velum.service')
                ready()
        except BaseException as error:
            rollback_errors = []
            if touched:
                # Do not replace/delete files under a process we failed to stop.
                try:
                    # A published file alone does not authorize control of a
                    # unit rejected by the post-reload verification.
                    if stop_pending or enable_attempted:
                        expected = old_units if stop_pending else new_units
                        verify_unit_fragment(expected)
                        check_units(units, expected)
                    if stop_pending or start_attempted:
                        systemctl('stop', 'velum.service')
                    require_tun_cleanup()
                    if enable_attempted and not was_enabled:
                        systemctl('disable', 'velum.service')
                    restore_tree(parent, saved_name, old_directory, old_tree, stage, staged)
                    replace_units(units, new_units, old_units, attempted_units, rollback=True)
                    policies.restore(POLICY.name, old_policy)
                    if config:
                        config.restore('token', old_token)
                    if config_created:
                        os.rmdir(CONFIG.name, dir_fd=config_parent.fd)
                    if old_unit or attempted_units:
                        systemctl('daemon-reload')
                    if was_enabled and enable_attempted:
                        verify_unit_fragment(old_units)
                        check_units(units, old_units)
                        systemctl('enable', 'velum.service')
                    elif old_unit is None and start_attempted:
                        systemctl('reset-failed', 'velum.service', check=False)
                    if was_active:
                        verify_unit_fragment(old_units)
                        check_units(units, old_units)
                        reset_activation_limits(old_units)
                        systemctl('start', 'velum.service')
                        ready()
                except BaseException as rollback_error:
                    rollback_errors.append(str(rollback_error))
            if rollback_errors:
                raise InstallError(f'{error}; ROLLBACK INCOMPLETE: {rollback_errors}. Review {BASE} and retained backups at {parent.path / saved_name}; private originals at {recovery.directory.path} for manual recovery') from error
            if parent.exists(stage_name):
                remove_tree(parent, stage_name, stage, staged, partial=True)
            clear_recovery(recovery)
            raise
        clear_recovery(recovery)
        if old_tree is not None:
            try:
                remove_tree(parent, saved_name, old_directory, old_tree)
            except (OSError, InstallError) as error:
                print(f'Velum: installation committed, but old backup retained at {parent.path / saved_name}: {error}', file=sys.stderr)
        print(f'Velum system service installed for UID {args.uid}.' +
              (' Service not started.' if args.no_start else ' Authenticated API ready; VPN not connected.'))
    finally:
        for handle in reversed(handles):
            handle.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('install', 'uninstall', 'start', 'stop', 'restart', 'status'))
    parser.add_argument('--user', default=os.environ.get('PKEXEC_UID') or os.environ.get('SUDO_USER'))
    parser.add_argument('--config-dir')
    parser.add_argument('--token-file')
    parser.add_argument('--bin-dir')
    parser.add_argument('--interface')
    parser.add_argument('--no-start', action='store_true')
    args = parser.parse_args()
    os.umask(0o077)
    def interrupted(signum, _frame):
        signal.signal(signum, signal.SIG_IGN)
        raise InstallError('Installation interrupted; rolling back completed changes')
    signal.signal(signal.SIGTERM, interrupted)
    if sys.platform != 'linux' or os.geteuid() != 0:
        raise InstallError('Run as root through the reviewed installer / Polkit')
    if not Path('/run/systemd/system').is_dir():
        raise InstallError('An active systemd system manager is required')
    if args.action == 'install':
        if not args.user:
            raise InstallError('Specify the unprivileged GUI user with --user')
        user = pwd.getpwuid(int(args.user)) if args.user.isdigit() else pwd.getpwnam(args.user)
        args.uid, args.gid = user.pw_uid, user.pw_gid
        if not args.uid or not user.pw_dir.startswith('/') or user.pw_dir == '/':
            raise InstallError('An unprivileged GUI user with an absolute home is required')
        args.token_file = args.token_file or str(Path(args.config_dir or (Path(user.pw_dir) / '.config/velum')) / 'token')
        for path in (args.token_file, args.bin_dir, args.config_dir):
            if path and (not Path(path).is_absolute() or '..' in Path(path).parts):
                raise InstallError('All supplied paths must be absolute without ..')
        if not stat.S_ISCHR(os.stat('/dev/net/tun').st_mode):
            raise InstallError('/dev/net/tun is unavailable')
        if args.interface and (len(args.interface) > 64 or any(c not in 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.:-' for c in args.interface)):
            raise InstallError('Invalid interface name')
        if args.interface:
            socket.if_nametoindex(args.interface)
    else:
        args.uid = 0
        if any((args.user, args.config_dir, args.token_file, args.bin_dir, args.interface, args.no_start)):
            # PKEXEC_UID/SUDO_USER are normal on control invocations.
            if any((args.config_dir, args.token_file, args.bin_dir, args.interface, args.no_start)):
                raise InstallError('Install options are not accepted for service control')
    run = Directory('/run')
    try:
        lock = os.open('velum-install.lock', os.O_WRONLY | os.O_CREAT | os.O_NONBLOCK | NOFOLLOW, 0o600, dir_fd=run.fd)
        try:
            check_info(os.fstat(lock), '/run/velum-install.lock', (0,), private=True)
            check_acl(lock, '/run/velum-install.lock')
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise InstallError('Another Velum install/removal/control operation is running') from error
            transact(args, os.path.abspath(__file__))
        finally:
            os.close(lock)
    finally:
        run.close()


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, InstallError) as error:
        print(f'Velum: {error}', file=sys.stderr)
        sys.exit(1)
