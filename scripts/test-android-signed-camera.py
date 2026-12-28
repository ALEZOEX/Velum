#!/usr/bin/env python3
"""Exercise the real Camera2 / ZXing flow in a signed x86_64 Velum release.

Generate a synthetic PNG before starting the disposable English AOSP 34
VelumLab described in test-android-prepare-ci.py (private local namespaces,
hide USB and /dev/video* before boot). Requires qrencode on host.
  python3 -IB scripts/test-android-signed-camera.py --frame /absolute/qr.png
Add emulator options -camera-back imagefile:/absolute/qr.png -camera-front none
(or -camera-back virtualscene -virtualscene-poster wall=/absolute/qr.png
-camera-front none). Never use a webcam. Unlock the empty portrait guest.
  python3 -IB scripts/test-android-signed-camera.py --disposable --previous
  alpha5.apk --apk candidate.apk [--preview 9]
Use trusted splits. Discard the AVD on any exit. No file import, clipboard,
network or VPN needed. Checks sampled accessibility nodes and app UID logs
for literal synthetic credentials, not private app storage.
"""
import argparse
import os
from pathlib import Path
import re
import runpy
import stat
import subprocess
import sys
import zipfile
import zlib


PREP = runpy.run_path(str(Path(__file__).with_name('test-android-prepare-ci.py')))
GEO = runpy.run_path(str(Path(__file__).with_name('test-android-signed-geo.py')))
SIGNED = GEO['SIGNED']
SUB, LAB, UPGRADE = SIGNED['SUB'], SIGNED['LAB'], SIGNED['UPGRADE']
require, shell, tap = LAB['require'], LAB['shell'], LAB['tap']
USER, PASSWORD, NAME = 'camUser', 'camKey73', 'CamLab'
PAYLOAD = f'socks5://{USER}:{PASSWORD}@192.0.2.37:31001#{NAME}'
HOME_QR = 'Сканировать QR-код'
SCAN, FILE = 'Сканировать камерой', 'QR из файла'
ERROR = 'Камера недоступна. Проверьте разрешение или выберите QR из файла.'
PREVIEW = 'Обнаружен профиль SOCKS5. Данные доступа скрыты. Сервер будет добавлен без подключения.'
START = 'am start -W -n app.velum/.MainActivity'


def expected_frame():
    png = subprocess.run(['qrencode', '-t', 'PNG', '-s', '20', '-m', '8', '-o', '-'],
                         input=PAYLOAD.encode(), capture_output=True, check=True, timeout=10).stdout
    require(png.startswith(b'\x89PNG\r\n\x1a\n'), 'Invalid qrencode output')
    return png


def frame(path):
    png = expected_frame()
    with path.open('xb') as output:
        output.write(png)


def cameras(avd, dev):
    for path in dev.iterdir():
        if not path.name.startswith('video'):
            continue
        info = path.stat()
        require(stat.S_ISCHR(info.st_mode) and info.st_rdev == os.makedev(1, 3),
                'Hide video devices in the lab mount namespace')
    hardware = (avd / 'VelumLab.avd/hardware-qemu.ini').read_text()
    entries = re.findall(r'(?m)^hw\.camera\.(front|back) *= *([^\n]+)$', hardware)
    back = dict(entries).get('back', '')
    require(len(entries) == 2 and dict(entries).get('front') == 'none'
            and re.fullmatch(r'virtualscene|imagefile:/.+', back),
            'Expected a synthetic rear camera and no front camera')
    if back.startswith('imagefile:'):
        path = Path(back.removeprefix('imagefile:'))
        expected = expected_frame()
        require(path.is_file() and not path.is_symlink() and path.stat().st_size == len(expected)
                and path.read_bytes() == expected, 'Expected exactly the generated camera PNG')


def check_private(data):
    require(all(marker.lower().encode() not in data.lower() for marker in (USER, PASSWORD)),
            'Synthetic camera credential exposed')


def screen(target, *expected, timeout=45):
    # Inspect all attributes, including text on controls other than the target.
    scrolled = False
    status = 'no app screen'
    for nodes in SUB['app_screens'](timeout=timeout):
        for node in nodes:
            check_private('\n'.join(node.attrib.values()).encode())
        labels = {line for node in nodes for line in SUB['label_lines'](node)}
        matches = [node for node in nodes if LAB['label'](node) == target]
        status = (f'target={bool(matches)} details={[item in labels for item in expected]} '
                  f'scanner={"Наведите камеру на один QR-код" in labels} denied={ERROR in labels}')
        if matches and labels.issuperset(expected):
            require(len(matches) == 1, 'Ambiguous camera test target')
            return matches[0]
        if target == SCAN and FILE in labels and not scrolled:
            # Compact portrait displays may clip the camera button or denial text.
            anchor = next(node for node in nodes if FILE in SUB['label_lines'](node))
            x, y = LAB['control_center'](anchor)
            shell(f'input swipe {x} {y} {x} {y // 2} 400')
            scrolled = True
    raise LAB['Failure'](f'Missing screen or expected details for {target} ({status})')


def permission(granted):
    state = re.findall(rb'android\.permission\.CAMERA: granted=(true|false)\b',
                       shell('dumpsys package app.velum'))
    require(state == [b'true' if granted else b'false'], 'Unexpected camera permission')


def consent(allow):
    action = 'allow_foreground_only' if allow else 'deny'
    button = LAB['wait_ui']('Allow Velum to take pictures and record video?',
                            system=True, package='com.android.permissioncontroller',
                            resource=f':id/permission_{action}_button', unique=True)
    label = LAB['label'](button).casefold().replace('’', "'")
    require(label == ('while using the app' if allow else "don't allow"),
            'Unexpected camera permission action')
    tap(button)


def logs():
    uid = re.fullmatch(rb'package:app\.velum uid:([1-9][0-9]*)',
                       shell('pm list packages -U app.velum').strip())
    require(uid and int(uid[1]) >= 10000, 'Missing app UID')
    check_private(shell(f'logcat -d -b main -b system -b crash -v raw --uid={uid[1].decode()}'))


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=True)
    cameras(Path(os.environ['ANDROID_AVD_HOME']), Path('/dev'))
    apk, code = GEO['candidate'](args)
    UPGRADE['install'](apk, code, replace=False)
    shell(START, timeout=45)
    tap(screen('Добавить сервер или подписку', 'Добавить сервер', timeout=90))
    button = screen(SCAN, FILE)
    permission(False)
    tap(button)
    consent(False)
    button = screen(SCAN, FILE, ERROR)
    permission(False)
    tap(button)
    consent(True)
    tap(screen('Отмена', 'Добавить сервер?', PREVIEW, 'Добавить', timeout=90))
    permission(True)
    screen(SCAN, FILE)
    shell('input keyevent BACK')
    if args.preview >= 9 and code >= 19008:
        shortcut = screen(HOME_QR, 'Добавить сервер', 'Вставить ссылку', 'Добавить сервер или подписку')
        permission(True)
        tap(shortcut)
        tap(screen('Отмена', 'Добавить сервер?', PREVIEW, 'Добавить', timeout=90))
        permission(True)
        screen(SCAN, FILE)
        shell('input keyevent BACK')
        print('PASS direct QR shortcut and cancellation from empty Home', flush=True)
    tap(screen('Добавить сервер или подписку', 'Добавить сервер'))
    tap(screen(SCAN, FILE))
    tap(screen('Добавить', 'Добавить сервер?', PREVIEW, 'Отмена', timeout=90))
    screen(NAME, 'Подключить VPN', timeout=60)
    UPGRADE['guard'](installed=True)
    logs()
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    shell(START, timeout=45)
    screen(NAME, 'Подключить VPN', timeout=90)
    logs()
    UPGRADE['guard'](installed=True)
    print(f'PASS signed versionCode={code} camera deny, allow, cancel, rescan, '
          'SOCKS5 selected after restart, no credential markers in sampled UI or UID logs')


if __name__ == '__main__':
    if sys.argv[1:2] == ['--frame']:
        parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
        parser.add_argument('--frame', type=Path, required=True)
    else:
        parser = SIGNED['signed_parser'](__doc__)
    try:
        args = parser.parse_args()
        if hasattr(args, 'frame'):
            frame(args.frame)
        else:
            run(args)
    except (LAB['Failure'], GEO['LAB']['Failure'], PREP['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check PNG path, qrencode, lab and APK inputs.\n')
