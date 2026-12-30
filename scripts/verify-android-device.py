#!/usr/bin/env python3
"""Verify a trusted ARM64 upgrade pair or compare it to a USB phone's installed APK."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys
import zipfile
import zlib

CHECK = runpy.run_path(str(Path(__file__).with_name('check-android-apk.py')))
PREVIEWS = runpy.run_path(str(Path(__file__).with_name('android-preview-version.py')))
ABI = 'arm64-v8a'


class VerificationError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise VerificationError(message)


def output(*args):
    return subprocess.check_output(args, stderr=subprocess.DEVNULL,
                                   stdin=subprocess.DEVNULL, timeout=60)


def digest(apk):
    checksum = hashlib.sha256()
    with apk.open('rb') as stream:
        while block := stream.read(1024 * 1024):
            checksum.update(block)
    return checksum.hexdigest()


def release(tools, apk):
    report = output(tools / 'apksigner', 'verify', '--print-certs', apk)
    lines = [line for line in report.splitlines()
             if re.match(rb'Signer #\d+ certificate SHA-256 digest:', line)]
    signer = len(lines) == 1 and re.fullmatch(
        rb'Signer #1 certificate SHA-256 digest: ([0-9a-fA-F]{64})', lines[0])
    require(signer, 'Expected one signing certificate')
    CHECK['check_apk'](apk, release=True, abi=ABI)
    info = output(tools / 'aapt', 'dump', 'badging', apk)
    package = re.match(rb"package: name='app\.velum' versionCode='([1-9][0-9]{0,9})' "
                       rb"versionName='([^']+)'(?:\s|$)", info)
    require(package and not any(line.startswith(b'application-debuggable') for line in info.splitlines())
            and [line for line in info.splitlines() if line.startswith(b'native-code:')]
            == [b"native-code: 'arm64-v8a'"], 'Expected ARM64 Velum release')
    return int(package[1]), package[2], signer[1].lower()


def shell(command):
    return output('adb', '-d', 'shell', command).rstrip(b'\r\n')


def installed(code, expected):
    require(shell('getprop ro.product.cpu.abi') == ABI.encode()
            and shell('getprop ro.kernel.qemu') in (b'', b'0')
            and shell('getprop ro.boot.qemu') in (b'', b'0')
            and shell('getprop ro.build.type') == b'user'
            and shell('getprop ro.debuggable') == b'0'
            and shell('am get-current-user') == b'0', 'Expected ARM64 user build and primary user')
    require(shell('pm list packages --user 0 --show-versioncode app.velum')
            == f'package:app.velum versionCode:{code}'.encode(), 'Unexpected installed version')
    path = shell('pm path --user 0 app.velum')
    match = re.fullmatch(rb'package:(/data/app/(?:~~[\w=-]+/)?app\.velum-[\w=-]+/base\.apk)', path)
    require(match, 'Expected one installed base APK')
    # Only the validated, shell-safe path can enter a command.
    result = shell('sha256sum ' + match[1].decode('ascii'))
    require(result.split() == [expected.encode(), match[1]], 'Installed APK digest mismatch')
    require(shell('pm path --user 0 app.velum') == path, 'Package changed during verification')


def verify(args):
    tools = Path(os.environ['ANDROID_HOME']) / 'build-tools' / os.getenv('BUILD_TOOLS', '36.0.0')
    previous, candidate = args.previous.absolute(), args.apk.absolute()
    require(re.fullmatch('[a-fA-F0-9]{64}', args.sha256)
            and digest(candidate) == args.sha256.lower(), 'Candidate APK digest mismatch')
    old_hash = digest(previous)
    old, old_name, signer = release(tools, previous)
    new, name, next_signer = release(tools, candidate)
    require(next_signer == signer, 'Signing certificate mismatch')
    beta = args.preview in PREVIEWS['BETA_SLOTS']
    expected = (PREVIEWS['CANDIDATES'][args.preview][0] if beta
                else f'0.1.0-alpha.6-preview.{args.preview}')
    label = expected.split('-')[-1]
    require(0 < args.preview and name == expected.encode()
            and old < new == args.code, 'Unexpected preview or version codes')
    if args.official or beta:
        require(signer == PREVIEWS['VELUM_SIGNER'], 'Unexpected Velum signing certificate')
        for number, code, version in ((args.preview - 1, old, old_name), (args.preview, new, name)):
            registered = PREVIEWS['CANDIDATES'].get(number)
            require(number > 0 and registered and registered == (version.decode('ascii'), code + 2000),
                    'Expected adjacent registered ARM64 builds')
    require(old_hash == digest(previous) and args.sha256.lower() == digest(candidate),
            'Local APK changed during verification')
    if args.phase == 'before':
        installed(old, old_hash)
    elif args.phase == 'after':
        installed(new, args.sha256.lower())
    else:
        require(args.phase == 'files', 'Unknown verification phase')
        print('Local APKs only. Device installation and traffic UNVERIFIED.')
    print(f'{args.phase} OK arm64-v8a {label} {old} -> {new} signer=match')
    print(f'previous_sha256={old_hash} candidate_sha256={args.sha256.lower()}')


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, 'Invalid arguments. See --help.\n')


def main():
    parser = Parser(description=__doc__, allow_abbrev=False, prog='verify-android-device.py')
    parser.add_argument('phase', choices=('files', 'before', 'after'),
                        help='files checks local APKs without invoking ADB')
    parser.add_argument('--previous', type=Path, required=True, help='trusted previous signed ARM64 APK')
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--sha256', required=True, help='trusted candidate APK SHA-256')
    parser.add_argument('--preview', type=int, required=True,
                        help='alpha.6 preview number or 13 for beta.1, 14 for beta.2')
    parser.add_argument('--code', type=int, required=True, help='expected ARM64 versionCode')
    parser.add_argument('--official', action='store_true',
                        help='require adjacent registered ARM64 builds and the published Velum certificate')
    try:
        verify(parser.parse_args())
    except VerificationError as error:
        sys.exit(str(error))
    except (OSError, KeyError, ValueError, EOFError, RuntimeError, subprocess.SubprocessError,
            zipfile.BadZipFile, zlib.error):
        sys.exit('Verification failed. Check local release APKs, SDK tools and USB connection.')


if __name__ == '__main__':
    main()
