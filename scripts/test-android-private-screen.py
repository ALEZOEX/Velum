#!/usr/bin/env python3
"""Check FLAG_SECURE and capture redaction on a disposable Android debug APK.

Run python3 -IB scripts/test-android-private-screen.py --disposable --apk debug.apk
in the fresh isolated AOSP 34 x86_64 VelumLab described in test-android-preserve.py.
Add --background to check Home and resume with the profile QR visible.
Only a synthetic SOCKS profile is seeded. No VPN, peer or clipboard.
Discard the AVD afterwards. Raw captures stay in memory and are never logged.
"""
import argparse
import json
from pathlib import Path
import re
import runpy
import struct
import subprocess
import time
import zipfile


MENU = runpy.run_path(str(Path(__file__).with_name('test-android-provider-management.py')))
LAB, UPGRADE = MENU['LAB'], MENU['UPGRADE']
require, shell, tap, ui = MENU['require'], MENU['shell'], MENU['tap'], MENU['ui']
screen = MENU['screen']
PROFILE = UPGRADE['ROWS'][1]
START = 'am start -W -n app.velum/.MainActivity'
QR = 'QR-код профиля'
PROMPT = 'Показать QR-код?'


def secure_flag(dump, *, background=False):
    # Match the WindowState itself, not mFocusedApp, an IME, or a stale
    # SurfaceControl. Only the public fl= field denotes FLAG_SECURE.
    focus = re.findall(rb'(?m)^\s*mCurrentFocus=(Window\{[^}\n]+\})\s*$', dump)
    windows = re.split(rb'(?m)^\s*Window #\d+ (Window\{[^}\n]+\}):\s*$', dump)
    app = [(name, body) for name, body in zip(windows[1::2], windows[2::2])
           if re.fullmatch(rb'Window\{[0-9a-f]+ u0 app\.velum/(?:app\.velum)?\.MainActivity\}', name)]
    require(len(app) == 1, 'Expected one MainActivity window')
    name, body = app[0]
    if background:
        require(len(focus) == 1 and re.fullmatch(
            rb'Window\{[0-9a-f]+ u0 com\.android\.launcher3/[^ }]+\}', focus[0]),
            'Expected AOSP launcher focus')
    else:
        require(focus == [name], 'MainActivity is not the focused window')
    attrs = re.findall(rb'(?m)^\s*mAttrs=\{([^}]*)\}', body)
    require(len(attrs) == 1, 'Missing or ambiguous MainActivity attributes')
    flags = re.findall(rb'(?m)^\s*fl=([^\n]+)', attrs[0])
    require(len(flags) == 1 and re.fullmatch(rb'[A-Z0-9_]+(?: [A-Z0-9_]+)*', flags[0].strip())
            and b'LAYOUT_IN_SCREEN' in flags[0].split(), 'Unknown MainActivity flag format')
    return b'SECURE' in flags[0].split()


def black_interior(raw):
    # AOSP API 34 raw screencap has a 16-byte header. Ignore alpha and
    # system bars, which are composed independently of the Flutter window.
    require(len(raw) >= 16, 'Missing capture header')
    width, height, fmt, _ = struct.unpack_from('<4I', raw)
    require(320 <= width <= height <= 8192 and fmt in (1, 2)
            and len(raw) == 16 + width * height * 4, 'Unexpected RGBA/RGBX capture')
    margin = height // 8
    interior = raw[16 + 4 * width * margin:16 + 4 * width * (height - margin)]
    return all(not interior[channel::4].strip(b'\0') for channel in range(3))


def check(stage, protected):
    # UIAutomator has already confirmed the page. A flag change during the
    # capture invalidates that observation, even if the pixels looked right.
    require(secure_flag(shell('dumpsys window')) == protected, stage + ' unexpected FLAG_SECURE')
    black = black_interior(LAB['adb']('exec-out', 'screencap', timeout=30))
    require(black == protected, stage + ' unexpected capture redaction')
    require(secure_flag(shell('dumpsys window')) == protected, stage + ' changed FLAG_SECURE')
    print(f'PASS {stage} FLAG_SECURE={protected} black={black}', flush=True)


def background_qr():
    shell('input keyevent HOME')
    deadline = time.monotonic() + 15
    while True:
        dump = shell('dumpsys window')
        try:
            secured = secure_flag(dump, background=True)
            break
        except LAB['Failure']:
            if time.monotonic() >= deadline:
                raise
            time.sleep(.3)
    require(secured, 'QR window lost FLAG_SECURE in background')
    shell(START, timeout=45)
    screen('Показать', PROMPT, 'Отмена', absent=(QR, 'Закрыть'))
    check('QR consent after resume', False)


def exercise(background):
    add = ui('Добавить сервер или подписку', PROFILE['name'], 'Подключить VPN',
             unique=True, timeout=90)
    check('home', False)
    tap(add)
    close = ui('Закрыть импорт', 'Вставить', 'Файл', unique=True)
    check('import', True)
    tap(close)
    servers = ui('Серверы', PROFILE['name'], 'Подключить VPN', unique=True)
    check('import dismissed', False)
    tap(servers)
    for approve in (False, True):
        tap(screen(PROFILE['name'], 'Сортировка', menu=True))
        tap(screen('QR-код', 'Переименовать'))
        action = screen('Показать' if approve else 'Отмена', PROMPT, absent=(QR,))
        check('QR consent', False)
        tap(action)
        if not approve:
            screen(PROFILE['name'], 'Сортировка', absent=(PROMPT, QR))
            check('QR declined', False)
    close = screen('Закрыть', QR, absent=(PROMPT,))
    check('QR visible', True)
    if background:
        background_qr()
        tap(screen('Показать', PROMPT, absent=(QR,)))
        close = screen('Закрыть', QR, absent=(PROMPT,))
        check('QR revealed again', True)
    tap(close)
    screen(PROFILE['name'], 'Сортировка', absent=(PROMPT, QR))
    check('QR closed', False)


def run(args):
    require(args.disposable, 'Requires --disposable')
    apk = args.apk.resolve(strict=True)
    UPGRADE['install'](apk, UPGRADE['version'](apk), replace=False)
    payload = dict(version=1, profiles=[PROFILE], selected=0, settings={'mode': 'tun'})
    shell("run-as app.velum sh -c 'umask 077; set -C; mkdir -p no_backup && "
          "test ! -e no_backup/vpn-session.json && cat >no_backup/profiles.json'",
          data=json.dumps(payload).encode())
    launch = START
    if args.software_rendering:
        launch += ' --ez enable-software-rendering true --ez enable-impeller false'
    shell(launch, timeout=45)
    exercise(args.background)
    UPGRADE['guard'](installed=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--background', action='store_true', help='Exercise Home and QR resume')
    parser.add_argument('--software-rendering', action='store_true', help='Use Flutter software rendering')
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
