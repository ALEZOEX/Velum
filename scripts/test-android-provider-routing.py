#!/usr/bin/env python3
"""Check review of shared Xray rules after ordinary HTTPS paste in VelumLab.

Run python3 -IB scripts/test-android-provider-routing.py --disposable --apk lab.apk
in the fresh isolated API 34 AVD with the debug entry point described in
test-android-subscription-https.py. Optionally add --catalog DIR (all local
fixtures as in test-android-geo-bundle.py) or --missing-geo on a fresh AVD.
No VPN or external provider. Discard the lab build and AVD afterwards.
"""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import runpy
import subprocess
import zipfile


FULL = runpy.run_path(str(Path(__file__).with_name('test-android-full-xray.py')))
GEO = runpy.run_path(str(Path(__file__).with_name('test-android-geo-bundle.py')))
HTTPS, LAB, UPGRADE, X = (FULL[key] for key in ('HTTPS', 'LAB', 'UPGRADE', 'X'))
require, shell, tap, ui = (FULL[key] for key in ('require', 'shell', 'tap', 'ui'))
COUNT = FULL['COUNT']
MISSING = 'velum-lab-missing'
ACCEPT = 'Принять правила'


def responses(site):
    first, full = FULL['responses']()
    links = FULL['initial_links'](first)
    short = (200, base64.b64encode('\n'.join(links).encode()), None)
    auto, *rows = json.loads(full[1])
    # The routing parser requires one unambiguous prefix, covering only VLESS.
    for candidate in auto['outbounds']:
        candidate['tag'] = 'node-' + candidate['tag']
    auto['outbounds'].extend(rows[0]['outbounds'][1:])
    auto['observatory']['subjectSelector'] = ['node-']
    group, = auto['routing']['balancers']
    group['selector'] = ['node-']
    for row in rows:
        policy = row['routing']
        policy['domainStrategy'] = 'AsIs'
        block, direct, _ = policy['rules']
        if site:
            block['domain'].insert(0, 'geosite:' + site)
        if site == 'epicgames':
            direct['ip'].append('geoip:ru')
    auto['routing']['domainStrategy'] = 'AsIs'
    auto['routing']['rules'][:0] = rows[0]['routing']['rules'][:-1]
    payload = json.dumps([auto, *rows], ensure_ascii=False, indent=2).encode()
    return short, (200, payload, None)


def expected_policy(site):
    rules = []
    if site:
        rules.append(dict(action='block', type='geosite', value=site))
    rules.extend(dict(action='block', type='domain', value=f'blocked{i}.invalid')
                 for i in range(92))
    rules.append(dict(action='direct', type='cidr', value='192.0.2.0/24'))
    if site == 'epicgames':
        rules.append(dict(action='direct', type='geoip', value='ru'))
    rules.extend(dict(action='proxy', type='protocol', value=p) for p in ('tcp', 'udp'))
    return dict(name='Xray', routeMode='rules', rules=rules)


def snapshot(policy, *, approved=False):
    rows, sub = FULL['snapshot'](0, COUNT)
    members = {hashlib.sha256(row['uri'].split('#')[0].encode()).hexdigest() for row in rows}
    require(len(members) == COUNT and len(sub.get('autoTransports', [])) == COUNT
            and set(sub['autoTransports']) == members, 'Unexpected leastPing membership')
    require(sub.get('suggestedRouting') == policy and not sub.get('unsupportedRouting'),
            'Missing or incorrect shared routing proposal')
    require(sub.get('approvedRouting') == policy if approved else 'approvedRouting' not in sub,
            'Unexpected routing approval state')
    state = json.loads(shell('run-as app.velum cat no_backup/profiles.json'))
    settings = state['settings']
    require(state['subscriptions'] == [sub] and state['profiles'] == rows
            and settings['routeMode'] == 'global' and settings['routeProfile'] == 'Основной'
            and settings['rules'] == [] and settings['routeProfiles'] == []
            and settings['dns'] == 'https://1.1.1.1/dns-query' and settings['directDns'] == 'local',
            'Unstable subscription store or changed global settings')
    return rows, sub, settings


def paste():
    # The ordinary import helper waits for Home. Here the review must open first.
    tap(ui('Добавить сервер или подписку', 'Добавить сервер', unique=True, timeout=90))
    ui('Вставить', 'Файл')
    tap(X['control']())
    require(X['control']().get('focused') == 'true', 'Import input has no focus')
    shell(f"input text {HTTPS['URL']}")
    HTTPS['hide_keyboard']()
    ui('HTTPS-подписка')
    x, y = LAB['control_center'](ui('Файл', unique=True))
    shell(f'input swipe {x} {y} {x} {y // 3} 400')
    tap(ui('Добавить провайдера', unique=True))
    ui('Правила подписки', 'Закрыть', timeout=60)


def review(site, count):
    # Scroll inside AlertDialog, keeping clear of the fixed Close action.
    close = ui('Закрыть', unique=True)
    _, bottom = LAB['control_center'](close)
    x, top = LAB['control_center'](ui('Правила подписки', unique=True))
    seen = set()
    required = {'Предложение провайдера', f'Все правила · {count}'}
    if site == MISSING:
        required.update({'Геобаз готово · 0 из 1', 'Не хватает геобаз · 1'})
    elif site:
        required.add('Геобаз готово · 2 из 2')
    for _ in range(6):
        nodes = next(X['app_screens'](), [])
        lines = {line for node in nodes for line in X['label_lines'](node)}
        seen.update(lines)
        if ACCEPT in lines and required <= seen:
            button = ui(ACCEPT, unique=True)
            require(button.get('enabled') == ('false' if site == MISSING else 'true'),
                    'Unexpected state of routing approval control')
            return close if site == MISSING else button
        start = bottom - (bottom - top) // 4
        end = top + (bottom - top) // 4
        shell(f'input swipe {x} {start} {x} {end} 500')
    raise LAB['Failure']('Incomplete provider routing review or Geo status')


def exercise(server, site):
    policy = expected_policy(site)
    shell('am start -W -n app.velum/.MainActivity', timeout=45)
    paste()
    FULL['consumed'](server)
    action = review(site, len(policy['rules']))
    rows, sub, settings = snapshot(policy)
    UPGRADE['guard'](installed=True)
    print(f'PASS proposed rules before consent, {COUNT} leastPing members, VPN off', flush=True)
    tap(action)
    ui(HTTPS['FIRST'], 'Подключить VPN', unique=True, timeout=60)
    approved = site != MISSING
    expected = (rows, dict(sub, approvedRouting=policy) if approved else sub, settings)
    require(snapshot(policy, approved=approved) == expected, 'Unexpected change after review')
    UPGRADE['guard'](installed=True)
    shell('am force-stop app.velum')
    require(not shell('pidof app.velum || true').strip(), 'App still running')
    UPGRADE['launch'](HTTPS['FIRST'])
    require(snapshot(policy, approved=approved) == expected, 'Restart changed subscription')
    FULL['consumed'](server)
    UPGRADE['guard'](installed=True)


def install_catalog(catalog, *, pending_subscription_home=None):
    files = GEO['CATALOG']['fixtures'](catalog, all_catalog=True)
    GEO['CATALOG']['open_catalog'](pending_subscription_home=pending_subscription_home)
    GEO['check_store']({})
    GEO['import_bundle'](GEO['bundle'](files), cancel_first=False)
    GEO['check_store'](files)
    shell('am force-stop app.velum')
    return files


def run(args):
    HTTPS['install_lab'](args)
    site = MISSING if args.missing_geo else 'epicgames' if args.catalog else None
    with HTTPS['local_provider'](HTTPS['DEFAULT_AGENT'], steps=list(responses(site))) as server:
        server.RequestHandlerClass = FULL['AutomaticProvider']
        if args.catalog:
            files = install_catalog(args.catalog)
        exercise(server, site)
        if args.catalog:
            GEO['check_store'](files)
    outcome = 'missing Geo blocked approval' if args.missing_geo else 'approved rules saved'
    print(f'PASS {outcome}, restart retained subscription, global routing unchanged', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    geo = parser.add_mutually_exclusive_group()
    geo.add_argument('--catalog', type=Path)
    geo.add_argument('--missing-geo', action='store_true')
    try:
        run(parser.parse_args())
    except (LAB['Failure'], GEO['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, catalog and APK inputs.\n')
