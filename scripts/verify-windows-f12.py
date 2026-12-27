"""Read-only, unelevated Windows 11 checkpoints for the manual packaged GUI test."""
import ctypes as ct
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import zipfile


ENGINES = ('velumd.exe', 'sing-box.exe', 'xray.exe')
REQUIRED = {'velum.exe', 'flutter_windows.dll', 'data/app.so',
            *(f'bin/{name}' for name in ENGINES)}
STAGES = ('clean', 'retained', 'installed', 'denied')


class Refused(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Refused(reason)


def inspect(path, directory=False):
    info = path.lstat()
    require(not getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT,
            'reparse-point')
    if directory:
        require(stat.S_ISDIR(info.st_mode), 'expected-directory')
    else:
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, 'expected-single-file')
    return info


def digest(stream):
    result = hashlib.sha256()
    while block := stream.read(1024 * 1024):
        result.update(block)
    return result.hexdigest()


def verify_package(archive, folder, expected):
    inspect(archive)
    inspect(folder, True)
    with archive.open('rb') as source:
        require(digest(source) == expected, 'archive-hash')
        source.seek(0)
        with zipfile.ZipFile(source) as package:
            names = [entry.orig_filename for entry in package.infolist()]
            require(REQUIRED.issubset(names) and len(set(names)) == len(names), 'archive-layout')
            # Only descend through names found on disk. Never construct a path
            # from an archive member, extract a file or load a packaged DLL.
            files = {}
            parents = {name[:i] for name in names for i, char in enumerate(name) if char == '/'}
            pending = [folder]
            while pending:
                for path in pending.pop().iterdir():
                    name = path.relative_to(folder).as_posix()
                    if name in parents:
                        inspect(path, True)
                        pending.append(path)
                    else:
                        files[name] = path
            require(set(files) == set(names), 'unpacked-layout')
            hashes = {}
            for name, path in files.items():
                entry = package.getinfo(name)
                require(inspect(path).st_size == entry.file_size > 0, 'unpacked-size')
                with package.open(entry) as member, path.open('rb') as unpacked:
                    hashes[name] = digest(member)
                    require(hashes[name] == digest(unpacked), 'unpacked-hash')
            return {name: hashes[f'bin/{name}'] for name in ENGINES}


def service_running(api):
    # A missing service must be distinguished from an inaccessible service.
    api.OpenSCManagerW.restype = api.OpenServiceW.restype = ct.c_void_p
    manager = ct.c_void_p(api.OpenSCManagerW(None, None, 1))  # SC_MANAGER_CONNECT
    require(manager.value, 'scm-unavailable')
    try:
        service = ct.c_void_p(api.OpenServiceW(manager, 'Velum', 4))  # SERVICE_QUERY_STATUS
        if not service.value:
            require(ct.get_last_error() == 1060, 'service-unavailable')
            return False
        try:
            status = (ct.c_uint32 * 7)()  # SERVICE_STATUS
            require(api.QueryServiceStatus(service, status), 'service-status')
            require(status[0] == 0x10 and status[1] == 4, 'expected-running-own-process')
            return True
        finally:
            api.CloseServiceHandle(service)
    finally:
        api.CloseServiceHandle(manager)


def verify_registration(root):
    import winreg

    # Default GUI install, with both packaged engines and no adapter override.
    args = [root / 'bin/velumd.exe', '--service', 'run', '--core', root / 'bin/sing-box.exe',
            '--token-file', root / 'token', '--tun', '--xray', root / 'bin/xray.exe']
    command = ' '.join(f'"{arg}"' if ' ' in str(arg) else str(arg) for arg in args)
    with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, r'SYSTEM\CurrentControlSet\Services\Velum',
                        0, winreg.KEY_QUERY_VALUE) as key:
        for field, expected in [('ObjectName', 'LocalSystem'), ('Start', 2),
                                ('DelayedAutoStart', 1), ('ImagePath', command)]:
            require(winreg.QueryValueEx(key, field)[0] == expected, 'registration-' + field)


def token_access(path):
    # Ask for FILE_READ_DATA with OPEN_EXISTING and OPEN_REPARSE_POINT.
    # Do not read, hash, print or keep the handle during the GUI operation.
    api = ct.WinDLL('kernel32', use_last_error=True)
    api.CreateFileW.restype = ct.c_void_p
    handle = ct.c_void_p(api.CreateFileW(str(path), 1, 7, None, 3, 0x00200000, None))
    if handle.value == ct.c_void_p(-1).value:
        require(ct.get_last_error() == 5, 'token-unavailable')
        return False
    api.CloseHandle(handle)
    return True


def checkpoint(stage, root, hashes, running):
    require(running == (stage in ('installed', 'denied')), 'unexpected-service')
    if stage == 'clean':
        try:
            root.lstat()
        except FileNotFoundError:
            return 'absent'
        raise Refused('unexpected-service-tree')

    verify_bin = stage == 'installed'
    if running:
        verify_registration(root)
    inspect(root, True)
    token = root / 'token'
    if stage == 'denied':
        require(not token_access(token), 'foreign-token-readable')
        return 'denied'
    expected = {'token', 'bin'} if verify_bin else {'token'}
    require({p.name for p in root.iterdir()} == expected, 'unexpected-service-tree')
    inspect(token)
    require(token_access(token), 'token-read-denied')
    if verify_bin:
        binaries = root / 'bin'
        inspect(binaries, True)
        require({p.name for p in binaries.iterdir()} == set(ENGINES), 'installed-layout')
        for name in ENGINES:
            path = binaries / name
            inspect(path)
            with path.open('rb') as stream:
                require(digest(stream) == hashes[name], 'installed-hash')
    return 'read-open'


def local_path(path, kernel):
    require(path.is_absolute() and re.fullmatch('[a-zA-Z]:', path.drive)
            and '..' not in path.parts and ':' not in str(path)[2:]
            and kernel.GetDriveTypeW(path.anchor) == 3, 'expected-local-fixed-drive')
    for parent in reversed(path.parents):
        inspect(parent, True)
    return path


def run(stage, archive, folder, expected):
    require(sys.platform == 'win32', 'windows-required')
    version = sys.getwindowsversion()
    require(version.product_type == 1 and version.build >= 22000, 'expected-windows-11-client')
    kernel = ct.WinDLL('kernel32', use_last_error=True)
    api = ct.WinDLL('advapi32', use_last_error=True)
    elevated = ct.c_uint32()
    size = ct.c_uint32()
    # GetCurrentProcessToken pseudo-handle, TokenElevation.
    require(api.GetTokenInformation(ct.c_void_p(-4), 20, ct.byref(elevated), 4, ct.byref(size))
            and not elevated.value, 'expected-unelevated-shell')
    data = ct.create_unicode_buffer(260)
    require(ct.windll.shell32.SHGetFolderPathW(None, 0x23, None, 0, data) == 0, 'program-data')
    root = local_path(Path(data.value) / 'Velum', kernel)
    require(not os.getenv('VELUM_TOKEN_FILE') and Path(os.getenv('ProgramData', '')) == root.parent,
            'unexpected-gui-environment')
    hashes = verify_package(local_path(Path(archive), kernel), local_path(Path(folder), kernel), expected)
    running = service_running(api)
    access = checkpoint(stage, root, hashes, running)
    return dict(stage=stage, windows_build=version.build, zip_sha256=expected,
                elevated=False, service='running' if running else 'absent', token=access)


def main(args):
    # Keep paths, account identifiers and raw OS exceptions out of the report.
    if len(args) != 4 or args[0] not in STAGES or not re.fullmatch('[a-fA-F0-9]{64}', args[3]):
        print('Usage: verify-windows-f12.py clean|retained|installed|denied ZIP FOLDER SHA256')
        return 2
    try:
        print(json.dumps(run(*args[:3], args[3].lower())))
    except Refused as failure:
        print(json.dumps({'error': str(failure)}))
        return 1
    except Exception:
        print(json.dumps({'error': 'checkpoint-unavailable'}))
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
