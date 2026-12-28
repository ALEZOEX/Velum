#!/usr/bin/env python3
"""Import two independently padded Base64 Xray arrays (2 + 186 profiles).

Run python3 -IB scripts/test-android-signed-sections.py --disposable --previous
alpha5.apk --apk candidate.apk in a fresh isolated English AOSP 34 VelumLab
as in test-android-preserve.py. Only the signed x86_64 candidate is installed.
This tests DocumentsUI, search by group and SNI, and selection after restart.
No network, VPN or private storage access. Discard the AVD afterwards.
"""
import base64
from functools import partial
import json
from pathlib import Path
import runpy
import subprocess
import zipfile
import zlib


PROBE = runpy.run_path(str(Path(__file__).with_name('test-android-signed-groups.py')))
SIGNED, LAB, GEO = PROBE['SIGNED'], PROBE['LAB'], PROBE['GEO']
group_fixture = PROBE['GROUPS']['fixture']


def section(groups):
    raw = json.dumps(groups, separators=(',', ':')).encode()
    # JSON whitespace forces padding even if the payload ends on a triplet.
    if len(raw) % 3 == 0:
        raw += b' '
    return base64.b64encode(raw)


def fixture(*, nested_labels=False):
    groups = json.loads(group_fixture())
    for group in groups:
        if nested_labels:
            for outbound in group['outbounds']:
                outbound['name'] = group['remarks']
                outbound['remarks'] = outbound['tag']
            group['remarks'] = 'Lab'
        group['outbounds'].append({
            'tag': 'direct', 'protocol': 'freedom', 'settings': {}, 'streamSettings': {}, 'mux': {},
        })
    return section(groups[:1]) + b'\r\n\r\n' + section(groups[1:])


def empty_imports(*, isolated_clipboard=False, deny_camera=False):
    """Start and finish on empty Home. Opt in only on a fresh AVD with
    clipboard sync disabled before boot and no clipboard contents. Camera
    denial requires an isolated guest with a synthetic camera.
    """
    ui, tap = PROBE['SUB']['ui'], PROBE['SUB']['tap']
    plus = 'Добавить сервер или подписку'
    shortcuts = ('Добавить', 'Вставить ссылку', 'Сканировать QR-код')
    empty = 'В буфере обмена нет текста.'
    camera = runpy.run_path(str(Path(__file__).with_name('test-android-signed-camera.py')))

    def reveal_error(nodes):
        for node in nodes:
            if LAB['label'](node) == 'QR из файла':
                x, y = LAB['control_center'](node)
                LAB['shell'](f'input swipe {x} {y} {x} {y // 2} 400')
                return True
        return False

    for tab, title in [(None, 'Добавить сервер'), ('Серверы', 'Нет серверов'),
                       ('Подписки', 'Нет подписок')]:
        if tab:
            tap(ui(tab, plus, unique=True))
        for action in (plus, *shortcuts):
            target = ui(action, title, unique=True, timeout=90)
            if action == shortcuts[1] and not isolated_clipboard:
                continue
            if action == shortcuts[2]:
                if tab or not deny_camera:
                    continue
                camera['permission'](False)
            tap(target)
            if action == shortcuts[2]:
                camera['consent'](False)
                camera['screen'](camera['SCAN'], camera['FILE'], camera['ERROR'])
                camera['permission'](False)
            ui('Файл', 'Вставить', unique=True)
            if action == shortcuts[1]:
                ui(empty, on_missing=reveal_error)
            tap(ui('Закрыть импорт', unique=True, absent=() if action == shortcuts[1] else (empty,)))
            ui(title, *shortcuts, unique=True, absent=('Закрыть импорт',))
    tap(ui('VPN', 'Нет подписок', unique=True))
    ui(plus, 'Добавить сервер', *shortcuts, unique=True)


def run(args):
    first, last = PROBE['FIRST'], PROBE['LAST']
    if args.nested_labels:
        first, last = 'Lab · TCP · Group001', 'Lab · XHTTP · Group094'

    def import_sections(**kwargs):
        if args.isolated_clipboard:
            PROBE['SUB']['tap'](PROBE['SUB']['ui']('Закрыть импорт', unique=True))
            empty_imports(isolated_clipboard=True)
            PROBE['SUB']['tap'](PROBE['SUB']['ui']('Добавить', 'Добавить сервер', unique=True))
        PROBE['SUB']['import_file'](preview='JSON Xray в Base64 · новых профилей — 188 из 188',
                                    **kwargs)

    PROBE['run'](
        args, first=first, last=last, fixture=partial(fixture, nested_labels=args.nested_labels),
        import_file=import_sections)


def section_parser():
    parser = SIGNED['signed_parser'](__doc__)
    parser.add_argument('--nested-labels', action='store_true',
                        help='Put group identifiers in outbound names under repeated labels.')
    parser.add_argument('--isolated-clipboard', action='store_true',
                        help='Exercise paste only on a fresh empty AVD with clipboard sync '
                             'disabled before boot and an empty clipboard.')
    return parser


if __name__ == '__main__':
    parser = section_parser()
    try:
        run(parser.parse_args())
    except (LAB['Failure'], GEO['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
