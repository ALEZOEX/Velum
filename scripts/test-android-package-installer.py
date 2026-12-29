"""Cancel, then accept a signed preview upgrade through AOSP Files and PackageInstaller.

python3 -IB scripts/test-android-package-installer.py --disposable --preview 10
--previous preview9.apk --apk preview10.apk (registered pairs from 7 -> 8).

Use trusted x86_64 splits in a fresh unlocked English AOSP 34 VelumLab in the
private local namespaces of test-android-prepare-ci.py or use --hosted --official
in the hosted Velum Android dispatch job. Only the previous APK
is installed by adb. Files may be allowed to install apps via Settings. Discard
the entire AVD on any exit. No network, VPN, private storage or updater cache.
"""
import argparse
import hashlib
import re
import runpy
import secrets
import subprocess
import zipfile
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
PREP = runpy.run_path(str(HERE / 'test-android-prepare-ci.py'))
REFRESH = runpy.run_path(str(HERE / 'test-android-signed-refresh.py'))
LAB, UPGRADE, SIGNED = (REFRESH[key] for key in ('LAB', 'UPGRADE', 'SIGNED'))
require, shell, ui, tap = LAB['require'], LAB['shell'], LAB['wait_ui'], LAB['tap']
FIRST, LAST = REFRESH['FIRST'], REFRESH['LAST']
FILES = 'com.android.documentsui'
INSTALLER = 'com.android.packageinstaller'
PROMPT = 'Do you want to update this app?'
INSTALLER_PREVIEWS = tuple(n for n in SIGNED['PAIRS'] if n >= 8)


def verified_pair(previous, current, preview, *, official):
    require(preview in INSTALLER_PREVIEWS, 'Expected a registered target preview from 8 onwards')
    for path in (previous, current):
        REFRESH['CHECK']['check_apk'](path, release=True, abi='x86_64')
    return SIGNED['verify_adjacent'](previous, current, preview, official=official)


def installed(code):
    return shell('pm list packages --show-versioncode app.velum').splitlines() == [
        f'package:app.velum versionCode:{code}'.encode()]


def check_bytes(path, digest):
    result = shell('sha256sum ' + path, timeout=60)
    require(result.partition(b' ')[0] == digest.encode(), 'APK digest mismatch')


def check_profiles(code, digest):
    UPGRADE['guard'](installed=True)
    require(installed(code), 'Unexpected installed version')
    path = shell('pm path app.velum').strip()
    require(re.fullmatch(rb'package:/data/app/~~[\w=-]+/app\.velum-[\w=-]+/base\.apk', path),
            'Expected one installed base APK')
    check_bytes(path[8:].decode('ascii'), digest)
    shell('am force-stop app.velum')
    UPGRADE['launch'](LAST)
    SIGNED['choose'](LAST, 'Group001%stcp.invalid', FIRST, 'tcp.invalid',
                     'VLESS · TCP · REALITY', check_count=True)
    REFRESH['select_last']()


def open_candidate(name):
    # AOSP delegates APKs from its virtual Downloads root to DownloadManager.
    # Its shared UID can map to Sounds or MTP Host. Browse the physical
    # directory in Files so DocumentsUI itself requests the update.
    result = shell(f'am start -W -a android.intent.action.VIEW -n {FILES}/.files.FilesActivity '
                   '-t vnd.android.document/directory '
                   '-d content://com.android.externalstorage.documents/document/primary%3ADownload',
                   timeout=45)
    require(b'Status: ok' in result.splitlines() and b'Error:' not in result,
            'AOSP Files launcher did not start')
    tile = ui(name, 'Download', 'Files in Download', system=True, package=FILES, unique=True, timeout=45)
    require(tile.get('resource-id') == 'android:id/title', 'Expected a Files file tile')
    tap(tile)
    print('Selected APK in AOSP Files, waiting for system consent', flush=True)


def verify_files_identity():
    # A label alone cannot distinguish packages sharing the requester's UID.
    # Reject incomplete PackageManager output instead of ignoring unknown rows.
    rows = shell('pm list packages -U --user 0').splitlines()
    packages = {}
    for row in rows:
        match = re.fullmatch(rb'package:([\w.]+) uid:([0-9]+)', row)
        require(match and match[1] not in packages, 'Cannot verify Files UID. Permission unchanged.')
        packages[match[1]] = int(match[2])
    uid = packages.get(FILES.encode(), -1)
    require(10000 <= uid <= 19999 and list(packages.values()).count(uid) == 1,
            'Missing or shared Files UID. Permission unchanged.')


def allow_files_if_needed():
    # AOSP can already trust Files. Otherwise use the installer's Settings
    # action and require the source name and the resulting app-op to agree.
    action = ui(PROMPT, alternative_targets=('Settings', 'SETTINGS'), system=True,
                package=INSTALLER, unique=True, timeout=60)
    if LAB['label'](action) == PROMPT:
        return
    PREP['confirm'](action, 'Settings')
    try:
        switch = PREP['system_ui']('com.android.settings', 'Allow from this source', 'Files')
    except PREP['LAB']['Failure']:
        raise LAB['Failure']('Could not confirm Files as the installation source. Permission unchanged.') from None
    verify_files_identity()
    app_op = f'cmd appops get {FILES} REQUEST_INSTALL_PACKAGES'
    require(shell(app_op).startswith(b'REQUEST_INSTALL_PACKAGES: deny;'),
            'Files app-op does not confirm the blocked install. Permission unchanged.')
    tap(switch)
    PREP['LOCK']['wait_until'](
        lambda: shell(app_op).startswith(b'REQUEST_INSTALL_PACKAGES: allow;'),
        15, 'Files was not granted install permission')
    shell('input keyevent BACK')


def system_action(old, *, cancel):
    resource = INSTALLER + (':id/button2' if cancel else ':id/button1')
    button = PREP['system_ui'](INSTALLER, 'Velum', PROMPT, resource=resource, timeout=60)
    require(installed(old), 'Version changed before system confirmation')
    PREP['confirm'](button, 'Cancel' if cancel else 'Update')


def exercise(name, old, new, previous_digest, digest):
    open_candidate(name)
    allow_files_if_needed()
    system_action(old, cancel=True)
    PREP['system_ui'](FILES, name, timeout=60)
    check_profiles(old, previous_digest)
    print(f'PASS cancellation retained APK {old}, 188 profiles and selection', flush=True)

    open_candidate(name)
    system_action(old, cancel=False)
    PREP['LOCK']['wait_until'](lambda: installed(new), 90, 'System update not installed')
    check_profiles(new, digest)


def run(args):
    require(args.disposable, 'Requires --disposable')
    require(not args.hosted or args.official, '--hosted requires --official')
    previous, current = args.previous.resolve(strict=True), args.apk.resolve(strict=True)
    old, new = verified_pair(previous, current, args.preview, official=args.official)
    previous_digest = hashlib.sha256(previous.read_bytes()).hexdigest()
    apk = current.read_bytes()
    digest = hashlib.sha256(apk).hexdigest()
    PREP['guard'](disposable_local=not args.hosted)
    UPGRADE['install'](previous, old, replace=False)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    REFRESH['SUB']['import_file'](data=REFRESH['PROBE']['GROUPS']['fixture'](), first=FIRST)
    REFRESH['select_last']()

    UPGRADE['guard'](installed=True)
    name = f'vl-{secrets.token_hex(4)}.apk'
    path = '/sdcard/Download/' + name
    shell(f'umask 077; set -C; : > {path}')
    try:
        shell(f'cat >> {path}', data=apk, timeout=120)
        check_bytes(path, digest)
        shell('am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE '
              f'-d file://{path} >/dev/null')
        exercise(name, old, new, previous_digest, digest)
    finally:
        UPGRADE['guard'](installed=True)
        shell(f'rm -f {path} && test ! -e {path}')
    print(f'PASS Files and PackageInstaller {old} -> {new}, APK SHA-256 matched, '
          '188 profiles and selection retained', flush=True)


def installer_parser():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--previous', type=Path, required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--preview', type=int, choices=INSTALLER_PREVIEWS, required=True)
    parser.add_argument('--official', action='store_true',
                        help='Require the published Velum certificate on both APKs')
    parser.add_argument('--hosted', action='store_true',
                        help='Require the hosted Velum Android dispatch job and --official')
    return parser


if __name__ == '__main__':
    parser = installer_parser()
    try:
        run(parser.parse_args())
    except (LAB['Failure'], PREP['LAB']['Failure'], PREP['PEER']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
