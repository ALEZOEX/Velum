#!/usr/bin/env python3
"""Retry a failed automatic Xray lookup from the Android notice or source card.

Run python3 -IB scripts/test-android-subscription-retry.py --disposable --apk lab.apk
in a fresh isolated AOSP 34 VelumLab with the subscription debug entry point
from test-android-subscription-https.py. Discard the lab and build afterwards.
Repeat with --after-notice in a fresh lab to use the persistent card action.
Only synthetic data and the loopback HTTPS fixture are used. Leave VPN off.
"""
import argparse
import base64
from pathlib import Path
import runpy
import subprocess
import time
import zipfile


EXPANDED = runpy.run_path(str(Path(__file__).with_name('test-android-expanded-xray.py')))
HTTPS, X, LAB, UPGRADE = (EXPANDED[key] for key in ('HTTPS', 'X', 'LAB', 'UPGRADE'))
require, shell, tap, consumed = (EXPANDED[key] for key in ('require', 'shell', 'tap', 'consumed'))
RETRY = 'Проверить полный список'
COMPARE = 'Сравнить с полным списком Xray'
COUNTS = 'Импортировано 4 из 4. Пропущено дублей 0.'
REASON = 'Список Xray не принят. Подписка вернула HTTP 503.'
SUMMARY = ('Ранее — 4 · Получено — 193', *EXPANDED['SUMMARY'][1:])
CANARY = 'lab-private-503'
FAULT = (503, CANARY.encode(), None)
PRIVATE = (CANARY, '10.0.2.2:19443/velum', 'vless://', '00000000-0000-4000-8000-000000000001')
SAVED = 'Проверенный список серверов сохранён.'
NOTICE = (RETRY, REASON, COUNTS, HTTPS['FIRST'], 'Подключить VPN')


def import_notice():
    return screen(*NOTICE, timeout=60, submitting=True)


def submitted_field(nodes, labels):
    # The URL precedes the paste row. The optional name field follows it.
    if 'Добавление...' in labels or not {
            'Вставить', 'Файл', 'Отмена', 'Добавить провайдера'} <= labels:
        return None
    for node in nodes:
        if 'Вставить' in X['label_lines'](node):
            break
        if node.get('class') == 'android.widget.EditText':
            if node.get('focusable') != 'true' or node.get('enabled') != 'true':
                return None
            return node
    return None


def screen(target, *context, absent=(), timeout=30, submitting=False, trace_preview=False):
    observed = set()
    details = set()
    start = time.monotonic()
    frames = 0
    home_at = None
    for nodes in X['app_screens'](timeout=timeout):
        labels = {line for node in nodes for line in X['label_lines'](node)}
        # Never exempt a mixed hierarchy or a later frame after any result.
        submitting = submitting and labels.isdisjoint((*NOTICE, 'Добавление...'))
        field = submitted_field(nodes, labels) if submitting else None
        for node in nodes:
            for attr, value in node.attrib.items():
                if node is field and attr == 'text' and value == HTTPS['URL']:
                    continue
                normalized = value.lower()
                for marker, category in zip(PRIVATE, ('canary', 'URL', 'payload', 'UUID'), strict=True):
                    if marker not in normalized:
                        continue
                    # Only report fixed categories, never hierarchy values.
                    stage = 'import' if submitting else 'result'
                    kind = attr if attr in ('text', 'hint', 'content-desc') else 'other'
                    raise LAB['Failure'](
                        f'Private fixture data exposed in Android UI ({stage}, {kind}, {category})')
        if trace_preview:
            frames += 1
            probes = ('Проверить ответ', 'Полный список Xray', 'Проверить', 'Проверяем…',
                      *SUMMARY, 'Сохранить', COMPARE, REASON)
            details.add(''.join('1' if label in labels else '0' for label in probes))
        if target == RETRY:
            frames += 1
            if frames == 1:
                print(f'First readable import frame after {time.monotonic() - start:.1f}s', flush=True)
            if home_at is None and set(NOTICE[-2:]) <= labels:
                home_at = time.monotonic() - start
                print(f'First selected server and power together after {home_at:.1f}s', flush=True)
            exact = ''.join('1' if label in labels else '0' for label in NOTICE)
            observed.add(exact)
            # Fragments diagnose merged or shortened labels, never authorize a tap.
            probes = ('Скрыть результат импорта', RETRY, 'Список Xray не принят',
                      'HTTP 503', 'Импортировано', '4 из 4', 'Пропущено дублей')
            partial = ''.join('1' if any(key in line for line in labels) else '0'
                              for key in probes)
            details.add(f'{exact}/{partial}')
        if not set((target, *context)) <= set(labels) or set(absent).intersection(labels):
            continue
        matches = [node for node in nodes if target in X['label_lines'](node)]
        require(len(matches) == 1, 'Ambiguous retry control')
        return matches[0]
    if target == RETRY:
        print(f'Readable import frames: {frames}', flush=True)
        print('Import frames exact(action/reason/count/selected/power) / '
              'contains(close/action/rejected/http503/imported/ratio/duplicates): '
              + (','.join(sorted(details)) or 'no frames'), flush=True)
        raise LAB['Failure']('Missing retry notice (action/reason/count/selected/power): '
                             + (','.join(sorted(observed)) or 'no frames'))
    if trace_preview:
        print(f'Readable preview frames: {frames}. '
              'Exact(title/full/check/busy/count/import/SNI/transports/format/save/compare/503): '
              + (','.join(sorted(details)) or 'no frames'), flush=True)
    raise LAB['Failure']('Missing retry control or context for ' + target)


def reveal(node):
    x, y = LAB['control_center'](node)
    shell(f'input swipe {x} {y} {x} {y // 3} 400')


def compact(short):
    rows, sub = HTTPS['snapshot'](0, 4, expected_format='encodedLinks')
    links = base64.b64decode(short[1], validate=True).decode().splitlines()
    fields = EXPANDED['FULL']['link_fields']
    require([fields(row['uri']) for row in rows] == list(map(fields, links)),
            'Fallback changed the original VLESS links')
    require(not sub.get('fullXray') and not sub.get('autoTransports'),
            'Failed discovery committed full-list settings')
    return rows, sub


def exercise(server, short, full, *, after_notice=False):
    server.RequestHandlerClass = EXPANDED['FULL']['AutomaticProvider']
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    HTTPS['submit_url']()
    # Don't consume the first home hierarchy in a separate wait. UIAutomator
    # can take several seconds per dump, longer than the notice lifetime.
    retry = import_notice()
    # Both paths require the complete notice and exactly the compact request
    # followed by the failed discovery before accepting any user action.
    consumed(server)
    if after_notice:
        tap(screen('Подписки', HTTPS['FIRST'], 'Подключить VPN',
                   absent=(RETRY, REASON, COUNTS)))
        reveal(screen('Ссылка подписки', HTTPS['TITLE'], 'Серверы · 4'))
        retry = screen(COMPARE, REASON)
    # Merely opening the comparison must not start another request.
    tap(retry)
    screen('Проверить ответ', REASON)
    before = compact(short)
    if after_notice:
        # A cold start loses the transient HTTP error. The manual review
        # must still be discoverable without another provider request.
        consumed(server)
        UPGRADE['guard'](installed=True)
        shell('am force-stop app.velum')
        require(not shell('pidof app.velum || true').strip(), 'Old process still running')
        UPGRADE['launch'](HTTPS['FIRST'])
        require(compact(short) == before, 'Restart changed the four saved servers')
        tap(screen('Подписки', HTTPS['FIRST'], 'Подключить VPN', absent=(RETRY, REASON)))
        reveal(screen('Ссылка подписки', HTTPS['TITLE'], 'Серверы · 4'))
        tap(screen(COMPARE, absent=(REASON, RETRY)))
        screen('Проверить ответ', absent=(REASON, RETRY))
        consumed(server)
        print('PASS manual Xray comparison survived restart without a new request', flush=True)
    reveal(screen('Полный список Xray'))
    check = screen('Проверить', absent=('Сохранить',))
    consumed(server)
    # With one pending step AutomaticProvider accepts only /velum?format=xray.
    server.steps.append(full)
    tap(check)
    try:
        summary = screen(*SUMMARY, timeout=60, trace_preview=after_notice)
    except LAB['Failure']:
        if after_notice:
            print(f'Preview fixture pending={len(server.steps)} '
                  f'unexpected={int(bool(server.unexpected))}', flush=True)
        raise
    reveal(summary)
    save = screen('Сохранить')
    consumed(server)
    require(compact(short) == before, 'Preview modified the four saved servers')
    tap(save)
    if after_notice:
        # A tap returns before the local save finishes. Require the old
        # warning to clear before navigating away from the source card.
        tap(screen('VPN', 'Проверить ответ подписки', absent=(COMPARE, REASON, SAVED)))
    home = screen('Серверы', HTTPS['FIRST'], 'Подключить VPN',
                  absent=(SAVED,), timeout=60)
    saved = EXPANDED['discovered'](short)
    _, sub = saved
    require(sub['id'] == before[1]['id'] and sub['lastUpdated'] != before[1]['lastUpdated'],
            'Approval replaced the subscription or left a stale timestamp')
    tap(home)
    screen('Авто', 'Профилей 191 · VelumLab', 'Профилей 193  ·  TCP-адресов 1')
    consumed(server)
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    UPGRADE['launch'](HTTPS['FIRST'])
    require(EXPANDED['discovered'](short) == saved, 'Approved profiles changed after restart')
    consumed(server)
    UPGRADE['guard'](installed=True)


def run(args):
    HTTPS['install_lab'](args)
    short, full, _ = EXPANDED['responses']()
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=[short, FAULT]) as server:
        exercise(server, short, full, after_notice=args.after_notice)
    action = 'card' if args.after_notice else 'notice'
    print(f'PASS HTTP 503 from {action}, retained 4 until save, 193 profiles and 191 Auto after restart',
          flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--after-notice', action='store_true')
    parser.add_argument('--apk', type=Path, required=True)
    try:
        run(parser.parse_args())
    except LAB['Failure'] as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, IndexError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab and APK inputs.\n')
