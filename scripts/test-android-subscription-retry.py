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


def screen(target, *context, absent=(), timeout=30):
    # Check every attribute, including text/hint masked by a content description.
    for nodes in X['app_screens'](timeout=timeout):
        require(not any(marker in value.lower() for node in nodes for value in node.attrib.values()
                        for marker in PRIVATE), 'Private fixture data exposed in Android UI')
        labels = [line for node in nodes for line in X['label_lines'](node)]
        if not set((target, *context)) <= set(labels) or set(absent).intersection(labels):
            continue
        matches = [node for node in nodes if target in X['label_lines'](node)]
        require(len(matches) == 1, 'Ambiguous retry control')
        return matches[0]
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
    retry = screen(RETRY, REASON, COUNTS, HTTPS['FIRST'], 'Подключить VPN', timeout=60)
    if after_notice:
        tap(screen('Подписки', HTTPS['FIRST'], 'Подключить VPN',
                   absent=(RETRY, REASON, COUNTS)))
        reveal(screen('Ссылка подписки', HTTPS['TITLE'], 'Серверы · 4'))
        retry = screen(COMPARE, REASON)
    # Merely opening the comparison must not start another request.
    tap(retry)
    screen('Проверить ответ', REASON)
    before = compact(short)
    reveal(screen('Полный список Xray'))
    check = screen('Проверить', absent=('Сохранить',))
    consumed(server)
    # With one pending step AutomaticProvider accepts only /velum?format=xray.
    server.steps.append(full)
    tap(check)
    reveal(screen(*SUMMARY, timeout=60))
    save = screen('Сохранить')
    consumed(server)
    require(compact(short) == before, 'Preview modified the four saved servers')
    tap(save)
    if after_notice:
        # A tap returns before the local save finishes. Require the old
        # warning to clear before navigating away from the source card.
        tap(screen('VPN', 'Проверить ответ подписки', absent=(COMPARE, REASON)))
    home = screen('Серверы', HTTPS['FIRST'], 'Подключить VPN',
                  absent=('Проверенный список серверов сохранён.',), timeout=60)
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
