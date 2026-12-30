#!/usr/bin/env python3
"""Exercise a signed Velum alpha.5 -> alpha.6 update through the Android UI.

Run python3 -IB scripts/test-android-signed-subscription.py --disposable
--previous old.apk --apk new.apk with trusted x86_64 release splits in the
fresh isolated English AOSP 34 VelumLab described in test-android-preserve.py.
Discard the AVD afterwards.
Uses local synthetic Xray JSON, no VPN or HTTPS.
"""
import argparse
import os
from pathlib import Path
import re
import runpy
import secrets
import subprocess
import zipfile


SUB = runpy.run_path(str(Path(__file__).with_name('test-android-subscription-ui.py')))
UPGRADE, LAB = SUB['UPGRADE'], SUB['LAB']
require, shell = LAB['require'], LAB['shell']
ui, tap, control = SUB['ui'], SUB['tap'], SUB['control']
FIRST, LAST, SNI = SUB['FIRST'], SUB['LAST'], SUB['SNI']
PREVIOUS_SELECTION = 'North187'
PREVIEWS = runpy.run_path(str(Path(__file__).with_name('android-preview-version.py')))
CANDIDATES = PREVIEWS['CANDIDATES']
VELUM_SIGNER = PREVIEWS['VELUM_SIGNER']
PAIRS = {
    n: (CANDIDATES[n - 1], current)
    for n, current in CANDIDATES.items() if n >= 2
}


class PreviewAction(argparse.Action):
    def __call__(self, parser, namespace, values, option_string=None):
        if namespace.preview:
            raise argparse.ArgumentError(self, 'specify --preview only once')
        namespace.preview = 1 if values is None else int(values)


def signed_parser(description, *, allow_official=False):
    parser = argparse.ArgumentParser(description=description, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--previous', type=Path, required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--preview', action=PreviewAction, nargs='?', default=0,
                        choices=[str(n) for n in CANDIDATES if n >= 2],
                        help='Use a private preview by number. Bare --preview requires preview.1 (19000). '
                             '13 selects signed beta.1 (29000), 14 beta.2 (34000). Omit for alpha.6 (24000).')
    if allow_official:
        parser.add_argument('--official', action='store_true',
                            help='Require --preview N (N >= 2), --previous preview N-1 and the '
                                 'published Velum certificate on both APKs.')
    return parser


def verify_adjacent(previous, current, preview, *, official):
    require(preview in PAIRS, 'Expected --preview 2 or later for adjacent APKs')
    (old_version, old_code), (new_version, new_code) = PAIRS[preview]
    old, signer = release(previous, old_version)
    new, next_signer = release(current, new_version)
    require((old, new) == (old_code, new_code), 'Unexpected preview version codes')
    require(signer == next_signer, 'Signing certificate mismatch')
    if official or preview in PREVIEWS['BETA_SLOTS']:
        require(signer == VELUM_SIGNER, 'Unexpected Velum signing certificate')
    return old, new


def verify_pair(previous, current, preview):
    version, expected_code = CANDIDATES[preview]
    old, signer = release(previous, '0.1.0-alpha.5')
    code, current_signer = release(current, version)
    require(old == 14000 and code == expected_code, 'Unexpected x86_64 version codes')
    require(signer == current_signer, 'Signing certificate mismatch')
    if preview in PREVIEWS['BETA_SLOTS']:
        require(signer == VELUM_SIGNER, 'Unexpected Velum signing certificate')
    return old, code


def release(apk, expected):
    tools = Path(os.environ['ANDROID_HOME']) / 'build-tools' / os.getenv('BUILD_TOOLS', '36.0.0')
    info = subprocess.check_output([tools / 'aapt', 'dump', 'badging', apk],
                                   stderr=subprocess.DEVNULL, timeout=30)
    match = re.match(rb"package: name='app\.velum' versionCode='([1-9][0-9]*)' versionName='([^']+)'", info)
    with zipfile.ZipFile(apk) as archive:
        files = set(archive.namelist())
        require(match and match[2] == expected.encode()
                and not any(line.startswith(b'application-debuggable') for line in info.splitlines())
                and b"native-code: 'x86_64'" in info.splitlines()
                and 'assets/flutter_assets/kernel_blob.bin' not in files
                and {'lib/x86_64/libapp.so', 'lib/x86_64/libflutter.so', 'lib/x86_64/libvelum.so'} <= files,
                f'Expected Velum {expected} x86_64 release APK')
    report = subprocess.check_output([tools / 'apksigner', 'verify', '--print-certs', apk],
                                     stderr=subprocess.DEVNULL, timeout=60)
    lines = [line for line in report.splitlines() if re.match(rb'Signer #\d+ certificate SHA-256 digest:', line)]
    signer = len(lines) == 1 and re.fullmatch(rb'Signer #1 certificate SHA-256 digest: ([0-9a-fA-F]{64})', lines[0])
    require(signer, 'Expected one signing certificate')
    return int(match[1]), signer[1].lower()


def import_previous():
    # alpha.5 has no import preview. Its submit button becomes enabled after
    # the file loads. The upgraded picker will expose the full profile count.
    name = f'vl-{secrets.token_hex(6)}.txt'
    path = '/sdcard/Download/' + name
    shell(f'umask 077; set -C; : > {path}')
    try:
        shell(f'cat >> {path}', data=SUB['fixture']())
        shell('am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE '
              f'-d file://{path} >/dev/null')
        tap(ui('Файл', 'Вставить', unique=True))
        SUB['pick_file'](name)
        x, y = LAB['control_center'](ui('Файл', 'Вставить', unique=True, timeout=60))
        shell(f'input swipe {x} {y} {x} {y // 2} 400')
        tap(ui('Добавить сервер', 'Сканировать камерой', unique=True))
        ui(FIRST, 'Подключить VPN', unique=True, timeout=60)
    finally:
        UPGRADE['guard'](installed=True)
        shell(f'rm -f {path} && test ! -e {path}')


def choose(current, query, target, sni, transport, *, check_count, total=188):
    tap(ui(current, 'Подключить VPN', unique=True))
    ui('Выбор сервера')
    tap(control())
    shell(f'input text {query} && input keyevent ENTER')
    if check_count:
        ui(f'Профилей 1 из {total}')
    tap(control(target, 'SNI · ' + sni, transport))
    ui(target, 'Подключить VPN', unique=True)


def run(args):
    require(args.disposable, 'Requires --disposable')
    previous, current = args.previous.resolve(strict=True), args.apk.resolve(strict=True)
    old, new = verify_pair(previous, current, args.preview)
    UPGRADE['install'](previous, old, replace=False)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    import_previous()
    # alpha.5 searches by name, address and protocol only.
    choose(FIRST, PREVIOUS_SELECTION, PREVIOUS_SELECTION, 'front187.invalid',
           'VLESS · TCP · REALITY', check_count=False)
    print(f'PASS versionCode={old} imported Xray file and selected {PREVIOUS_SELECTION}', flush=True)
    UPGRADE['install'](current, new, replace=True)
    UPGRADE['launch'](PREVIOUS_SELECTION)
    print(f'PASS signed upgrade {old} -> {new} retained {PREVIOUS_SELECTION}', flush=True)
    choose(PREVIOUS_SELECTION, SNI, LAST, SNI, 'VLESS · XHTTP · TLS', check_count=True)
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    UPGRADE['launch'](LAST)
    UPGRADE['guard'](installed=True)
    print(f'PASS SNI matched 1 of 188 profiles and {LAST} survived restart', flush=True)


if __name__ == '__main__':
    parser = signed_parser(__doc__)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
