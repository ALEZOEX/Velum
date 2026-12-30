#!/usr/bin/env python3
"""Exercise the signed updater offline in a fresh English AOSP 34 x86_64 VelumLab.

python3 -IB scripts/test-android-signed-app-update.py --disposable --previous
preview5-with-updater.apk --apk private-alpha6.apk

For a registered adjacent pair add --from-preview N --to-preview N+1.
Only preview.11 and later can install a subsequent preview in-app.
Use --from-preview 12 --to-preview 13 for preview.12 -> official beta.1.
Use --from-preview 13 --to-preview 14 for beta.1 -> official beta.2.

For a newer updater, add --from-preview 11 to test a private alpha.6.
Add --to-preview 12 instead of targeting alpha.6 once that adjacent preview
is registered. Both paths use local signed files only.

Both APKs must carry the pinned Velum release certificate.
Use the local namespaces and paths of test-android-prepare-ci.py.
Only the initial APK is installed by adb. Guest su seeds the two private cache
files while Velum is stopped. No downloads, test CA or VPN. Discard the
entire AVD on any exit, including after enabling installs from Velum.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import subprocess
import zipfile
import zlib


HERE = Path(__file__).resolve().parent
PREP = runpy.run_path(str(HERE / 'test-android-prepare-ci.py'))
REFRESH = runpy.run_path(str(HERE / 'test-android-signed-refresh.py'))
LAB, UPGRADE, SIGNED = (REFRESH[key] for key in ('LAB', 'UPGRADE', 'SIGNED'))
require, shell, ui, tap = LAB['require'], LAB['shell'], LAB['wait_ui'], LAB['tap']
FIRST, LAST = REFRESH['FIRST'], REFRESH['LAST']
CANDIDATES = SIGNED['CANDIDATES']
TITLE = 'Обновление Velum'
INSTALLER = 'com.android.packageinstaller'


def verified_pair(previous, current, source, target):
    require(source in CANDIDATES and source >= 5,
            'Expected preview.5 or later with updater')
    require(target in CANDIDATES and target in (0, source + 1),
            'Expected alpha.6 or the next registered build')
    require(target == 0 or source >= 11, 'In-app preview updates require preview.11 or later')
    old_name, old_code = CANDIDATES[source]
    new_name, new_code = CANDIDATES[target]
    require(old_code < new_code, 'Expected an increasing version code')
    for apk in (previous, current):
        REFRESH['CHECK']['check_apk'](apk, release=True, abi='x86_64')
    old, signer = SIGNED['release'](previous, old_name)
    new, next_signer = SIGNED['release'](current, new_name)
    require((old, new) == (old_code, new_code), 'Unexpected signed update versions')
    require(signer == next_signer, 'Signing certificate mismatch')
    require(signer == SIGNED['VELUM_SIGNER'], 'Unexpected Velum signing certificate')
    return old_code, new_code, new_name


def installed(code):
    return shell('pm list packages --show-versioncode app.velum').splitlines() == [
        f'package:app.velum versionCode:{code}'.encode()]


def check_installed_apk(digest, new_code):
    UPGRADE['guard'](installed=True)
    require(installed(new_code), 'Updated version missing')
    path = shell('pm path app.velum').strip()
    require(re.fullmatch(rb'package:/data/app/~~[\w=-]+/app\.velum-[\w=-]+/base\.apk', path),
            'Expected one installed base APK')
    result = shell('sha256sum ' + path[8:].decode('ascii'), timeout=45)
    require(result.partition(b' ')[0] == digest.encode(), 'Installed APK digest mismatch')


def seed(apk, old_code, new_name, *, corrupt):
    # PREP.guard requires an empty image and runs before the initial install.
    # Recheck the namespace, local processes and installed guest before each write.
    PREP['PEER']['isolation']()
    PREP['local_avd'](Path(os.environ['TMPDIR']))
    UPGRADE['guard'](installed=True)
    require(installed(old_code) and shell('getprop ro.debuggable').strip() == b'1',
            'Expected a debuggable AOSP image with the original release')
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    digest = hashlib.sha256(apk).hexdigest()
    metadata = json.dumps(dict(version=new_name, abi='x86_64', sha256=digest, size=len(apk)))
    payload = bytes([apk[0] ^ 1]) + apk[1:] if corrupt else apk
    # Exclusive creation also checks that the bad candidate was removed.
    # Copy the cache SELinux context including the application's MLS categories.
    command = f"""
set -euC
umask 077
cd /data/user/0/app.velum
test ! -L cache
cd cache
owner=$(stat -c %u:%g .)
set -- $(ls -Zd .)
context=$1
case "$context" in u:object_r:app_data_file:s0:*) ;; *) exit 1 ;; esac
test ! -L velum-updates
mkdir -p velum-updates
cd velum-updates
for file in candidate.apk candidate.json; do
    test ! -e "$file" && test ! -L "$file" || exit 1
done
cat > candidate.apk
printf %s {shlex.quote(metadata)} > candidate.json
chown "$owner" . candidate.apk candidate.json
chcon "$context" . candidate.apk candidate.json
sha256sum candidate.apk
"""
    result = shell('su 0 sh -c ' + shlex.quote(command), data=payload, timeout=120)
    require(result.partition(b' ')[0] == hashlib.sha256(payload).hexdigest().encode(),
            'Guest cache write failed')
    return digest


def open_update():
    UPGRADE['launch'](LAST)
    tap(ui('Настройки', LAST, unique=True))
    x, y = LAB['control_center'](ui('VPN', 'Приложения VPN', unique=True))
    for _ in range(8):
        item = ui(TITLE, alternative_targets=('VPN',))
        if LAB['label'](item) == TITLE:
            break
        shell(f'input swipe {x} {3*y//4} {x} {y//3} 500')
    tap(ui(TITLE, unique=True))


def permit_source():
    tap(ui('Разрешить установку', 'Готово к установке', unique=True))
    tap(PREP['system_ui']('com.android.settings', 'Allow from this source', 'Velum'))
    PREP['LOCK']['wait_until'](
        lambda: b'REQUEST_INSTALL_PACKAGES: allow' in shell(
            'cmd appops get app.velum REQUEST_INSTALL_PACKAGES'),
        15, 'Velum was not granted install permission')
    shell('input keyevent BACK')


def system_update(old_code, *, cancel):
    tap(ui('Установить', 'Готово к установке', unique=True))
    tap(ui('Продолжить', 'Обновить Velum?', 'Отмена', unique=True))
    # The AOSP 34 installer owns its button resources, unlike the VPN consent
    # dialog. Confirm the full replacement prompt as well as the package.
    resource = INSTALLER + (':id/button2' if cancel else ':id/button1')
    button = PREP['system_ui'](INSTALLER, 'Velum', 'Do you want to update this app?',
                               resource=resource, timeout=60)
    require(installed(old_code), 'Version changed before system confirmation')
    PREP['confirm'](button, 'Cancel' if cancel else 'Update')


def run(args):
    require(args.disposable, 'Requires --disposable')
    previous, current = args.previous.resolve(strict=True), args.apk.resolve(strict=True)
    old_code, new_code, new_name = verified_pair(
        previous, current, args.from_preview, args.to_preview)
    apk = current.read_bytes()
    PREP['guard'](disposable_local=True)
    UPGRADE['install'](previous, old_code, replace=False)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    REFRESH['SUB']['import_file'](data=REFRESH['PROBE']['GROUPS']['fixture'](), first=FIRST)
    REFRESH['select_last']()

    seed(apk, old_code, new_name, corrupt=True)
    open_update()
    ui('Файл обновления не прошёл проверку', timeout=60)
    require(installed(old_code), 'Corrupt cache changed the installed version')
    # A checksum authenticates the bytes relative to the catalog, not the
    # advertised version. Try our valid current APK under the newer version
    # label with its own matching size, SHA-256 and release certificate.
    seed(previous.read_bytes(), old_code, new_name, corrupt=False)
    print('PASS corrupt cache rejected and removed', flush=True)
    open_update()
    ui('Файл обновления не прошёл проверку', timeout=60)
    require(installed(old_code), 'Relabelled APK changed the installed version')
    digest = seed(apk, old_code, new_name, corrupt=False)
    print('PASS relabelled current APK with matching digest rejected and removed', flush=True)
    open_update()
    permit_source()
    system_update(old_code, cancel=True)
    ui('Установить', timeout=60)
    require(installed(old_code), 'Cancellation changed the installed version')
    print('PASS package installer cancellation kept the previous APK', flush=True)
    shell('input keyevent BACK')
    tap(ui(TITLE, unique=True))
    system_update(old_code, cancel=False)
    PREP['LOCK']['wait_until'](lambda: installed(new_code), 90, 'System update not installed')
    check_installed_apk(digest, new_code)
    print('PASS system installation and exact installed bytes', flush=True)
    shell('am force-stop app.velum')
    UPGRADE['launch'](LAST)
    SIGNED['choose'](LAST, 'Group001%stcp.invalid', FIRST, 'tcp.invalid',
                     'VLESS · TCP · REALITY', check_count=True)
    REFRESH['select_last']()
    UPGRADE['guard'](installed=True)
    print(f'PASS system cancel and update {old_code} -> {new_code}, APK SHA-256 matched, '
          '188 profiles and selection retained', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--previous', type=Path, required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--from-preview', type=int, default=5,
                        help='Installed preview with updater (default 5)')
    parser.add_argument('--to-preview', type=int, default=0,
                        help='Next registration (13 for beta.1, 14 for beta.2, default 0 for alpha.6)')
    try:
        run(parser.parse_args())
    except (LAB['Failure'], PREP['LAB']['Failure'], PREP['PEER']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
