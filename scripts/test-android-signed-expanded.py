#!/usr/bin/env python3
"""Select local Xray profiles inside and outside the supplied Auto list.

Run python3 -IB scripts/test-android-signed-expanded.py --disposable --previous
alpha5.apk --apk candidate.apk --preview 9 in a fresh isolated English AOSP
34 x86_64 VelumLab as in test-android-preserve.py. Only the candidate is
installed. With --hosted, preview.9+ also exercises empty import shortcuts in
the fresh private Xvfb guest, including an empty clipboard and camera denial.
Add --recent --official --preview 14 for the beta.2 session history check.
No network, CA, private storage inspection or VPN. Discard the AVD.
"""
from pathlib import Path
import re
import runpy
import subprocess
import zipfile
import zlib


SECTIONS = runpy.run_path(str(Path(__file__).with_name('test-android-signed-sections.py')))
PROBE = SECTIONS['PROBE']
PREP = runpy.run_path(str(Path(__file__).with_name('test-android-prepare-ci.py')))
EXPANDED = runpy.run_path(str(Path(__file__).with_name('test-android-expanded-xray.py')))
SIGNED, LAB, GEO = PROBE['SIGNED'], PROBE['LAB'], PROBE['GEO']
SUB, UPGRADE = PROBE['SUB'], PROBE['UPGRADE']
require, shell, ui, tap = (SUB[key] for key in ('require', 'shell', 'ui', 'tap'))


def fixture():
    # Use the actual, non-minified lab response to exercise the larger
    # full-file budget. Ordinary text imports still have a 1 MiB limit.
    _, full, _ = EXPANDED['responses']()
    data = full[1]
    require(1024 * 1024 < len(data) <= 8 * 1024 * 1024, 'Expected a full Xray file larger than 1 MiB')
    return data


def restart(selected):
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](selected)


def home_screen(selected=None, *, cleared=False):
    # Check the card and the off state in one dump. A numbered list item
    # (or SNI from a different node) is not evidence of the selection.
    for nodes in SUB['app_screens']():
        labels = [LAB['label'](node) for node in nodes]
        if any(labels.count(label) != 1 for label in ('VPN', 'Все серверы · 193')):
            continue
        if cleared and (RECENT in labels or CLEAR in labels):
            continue
        if selected is not None:
            name = 'South192' if selected == 192 else f'North{selected:03}'
            if any(labels.count(label) != 1 for label in (name, 'VPN выключен', 'Подключить VPN')):
                continue
            power = nodes[labels.index('Подключить VPN')]
            if power.get('enabled') != 'true' or power.get('clickable') != 'true':
                continue
            card = nodes[labels.index(name)]
            if f'SNI · front{selected}.invalid' not in SUB['label_lines'](card):
                continue
        return nodes
    raise LAB['Failure']('Missing home controls or selected profile details')


def home_selection():
    initial = home_screen(193)
    visible = {LAB['label'](node) for node in initial}
    # Allow for taller screens. Both odd-numbered rows are North in the fixture.
    number = 13 if '№7 · North007' in visible else 7
    name = f'North{number:03}'
    target = f'№{number} · {name}'
    require(target not in visible, 'Expected an off-screen home profile')
    previous = None
    swipes = 0
    for attempt in range(16):
        nodes = home_screen() if attempt else initial
        views = [node for node in nodes if node.get('scrollable') == 'true']
        require(len(views) == 1, 'Expected one home scroll area')
        bounds = re.fullmatch(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]', views[0].get('bounds', ''))
        require(bounds, 'Invalid home scroll area')
        left, top, right, bottom = map(int, bounds.groups())
        require(right > left and bottom - top >= 300, 'Empty or small home scroll area')
        # Stay clear of the pinned header, partially visible rows and navigation.
        pad = (bottom - top) // 5
        rows = [node for node in nodes if LAB['label'](node) == target]
        require(len(rows) <= 1, 'Ambiguous home profile')
        if rows:
            row = rows[0]
            require(row.get('clickable') == 'true', 'Home profile is not actionable')
            x, y = LAB['control_center'](row)
            require(swipes and left < x < right and y > top + pad, 'Unsafe home profile position')
            if y < bottom - pad:
                # A fling can still be settling. Confirm the same position in
                # a fresh dump and never retry the tap, even on timeout.
                position = (views[0].get('bounds'), row.get('bounds'))
                if previous == position:
                    tap(row)
                    break
                previous = position
                continue
        previous = None
        require(swipes < 6, 'Home profile did not scroll into view')
        x = (left + right) // 2
        shell(f'input swipe {x} {bottom - pad} {x} {top + 2 * pad} 700')
        swipes += 1
    else:
        raise LAB['Failure']('Home profile did not settle')
    home_screen(number)
    restart(name)
    home_screen(number)


RECENT = 'Недавние серверы'
CLEAR = 'Очистить список недавних'


def recent_selection():
    # The preceding restart seeded South192. The picker then selected North193.
    # Return through the sheet and verify that the previous choice changes too.
    for current, previous, action in [(193, 'South192', 'South192'), (192, 'North193', CLEAR)]:
        nodes = home_screen(current)
        buttons = [node for node in nodes if LAB['label'](node) == RECENT]
        require(len(buttons) == 1 and buttons[0].get('clickable') == 'true',
                'Missing or ambiguous recent servers shortcut')
        tap(buttons[0])
        for frame in SUB['app_screens']():
            labels = [LAB['label'](node) for node in frame]
            if any(labels.count(label) != 1 for label in (RECENT, CLEAR, previous)):
                continue
            row = frame[labels.index(previous)]
            target = frame[labels.index(action)]
            if ('Добавлен вручную' in SUB['label_lines'](row)
                    and target.get('clickable') == 'true' and target.get('enabled') == 'true'):
                tap(target)
                break
        else:
            raise LAB['Failure']('Missing recent server or clear action')
    # Require the toolbar, full count, current SNI and VPN state after dismissal.
    home_screen(192, cleared=True)
    restart('South192')
    home_screen(192, cleared=True)
    SIGNED['choose']('South192', 'front193.invalid', 'North193', 'front193.invalid',
                     'VLESS · TCP · REALITY', check_count=True, total=193)


def run(args):
    require(args.disposable, 'Requires --disposable')
    recent = getattr(args, 'recent', False)
    if recent:
        require(args.official and args.preview == 14, '--recent requires --official --preview 14')
    if args.hosted:
        require(args.official, 'Hosted shortcut checks require an official APK')
        PREP['guard']()
    apk, code = GEO['candidate'](args)
    if recent:
        require(code > 29000, '--recent requires a candidate newer than beta.1')
    UPGRADE['install'](apk, code, replace=False)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    if args.hosted and args.preview >= 9 and code >= 19008:
        SECTIONS['empty_imports'](isolated_clipboard=True, deny_camera=True)
        UPGRADE['guard'](installed=True)
        print('PASS empty Home, Servers and Subscriptions, manual import, empty paste and QR denial',
              flush=True)
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    SUB['import_file'](data=fixture(), first='North001',
                       preview='JSON Xray · новых профилей — 193 из 193',
                       submit='Добавить только серверы')
    # Local import saves standalone profiles. The 191-member Auto card
    # requires a connected subscription, as tested by the HTTPS probe.
    choose = SIGNED['choose']
    choose('North001', 'front190.invalid', 'South190', 'front190.invalid',
           'VLESS · XHTTP · TLS', check_count=True, total=193)
    restart('South190')
    choose('South190', 'front192.invalid', 'South192', 'front192.invalid',
           'VLESS · XHTTP · TLS', check_count=True, total=193)
    restart('South192')
    choose('South192', 'front193.invalid', 'North193', 'front193.invalid',
           'VLESS · TCP · REALITY', check_count=True, total=193)
    if args.preview >= 9 and code >= 19008:
        if recent:
            recent_selection()
            print('PASS recent servers return and clear, 193 profiles retained, VPN off', flush=True)
        home_selection()
        print('PASS scrolled home selection and restart, VPN off', flush=True)
    UPGRADE['guard'](installed=True)
    print(f'PASS signed versionCode={code} DocumentsUI 193 local profiles, '
          'South190 and South192 retained across restarts, North193 selected by SNI', flush=True)


def expanded_parser():
    parser = SIGNED['signed_parser'](__doc__, allow_official=True)
    parser.add_argument('--recent', action='store_true',
                        help='Check beta.2 recent servers with --official --preview 14.')
    parser.add_argument('--hosted', action='store_true',
                        help='Require the hosted disposable AVD with a private empty Xvfb clipboard.')
    return parser


if __name__ == '__main__':
    parser = expanded_parser()
    try:
        run(parser.parse_args())
    except (LAB['Failure'], GEO['LAB']['Failure'],
            PREP['LAB']['Failure'], PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
