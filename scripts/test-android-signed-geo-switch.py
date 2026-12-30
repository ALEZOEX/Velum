#!/usr/bin/env python3
"""Switch a live signed VPN away from and back to the updated GeoIP RU profile.

Use the fresh isolated English AOSP 34 VelumLab, loopback-only namespaces,
three synthetic /32 local routes and two pinned snapshots described in
test-android-signed-geo-revision.py. No forwarding. Discard the AVD on exit.

python3 -IB scripts/test-android-signed-geo-switch.py --disposable
--previous alpha5.apk --apk candidate.apk --preview 8 --ndk "$NDK" --snapshots DIR

For consecutive published previews use --previous preview10.apk
--apk preview11.apk --preview 11 --official to check the pinned signer on both.
"""
from contextlib import ExitStack
import json
from pathlib import Path
import runpy
import secrets
import subprocess
import threading
import zipfile
import zlib


REV = runpy.run_path(str(Path(__file__).with_name('test-android-signed-geo-revision.py')))
VPN, SIGNED, LAB, PREP, PEER, ROUTES, TRAFFIC, UPGRADE, CATALOG = (
    REV[k] for k in ('VPN', 'SIGNED', 'LAB', 'PREP', 'PEER', 'ROUTES', 'TRAFFIC', 'UPGRADE', 'CATALOG'))
require, shell, tap, ui = (VPN[k] for k in ('require', 'shell', 'tap', 'ui'))
GEO, ADDED, REMOVED, INSIDE = (REV[k] for k in ('PROFILE', 'ADDED', 'REMOVED', 'INSIDE'))
LOCAL = 'Lab policy'
DENY = 'sub.route.test'
POLICY = json.dumps(dict(format='velum-routing', name=LOCAL, routeMode='rules', rules=[
    dict(type='domainExact', value=DENY, action='block'),
    dict(type='ip', value=ADDED, action='block'),
    dict(type='ip', value=INSIDE, action='proxy'),
])).encode()


def editor():
    tap(ui('Настройки', VPN['NAME'], unique=True))
    tap(ui('Профили маршрутизации', 'Приложения VPN', unique=True))


def prepare(new):
    REV['restart_catalog'](REV['OLD'])
    with REV['pick'](REV['STAGE'], new):
        tap(ui('Подготовить', 'Подготовить из файла?', 'Отмена',
               f'{REV["NEW"]}. Проверены размер и SHA-256. Установим из файла следующие наборы',
               unique=True, timeout=60))
        REV['choose'](REV['OLD'], REV['NEW'])
    REV['restart_catalog'](REV['NEW'])
    REV['stop']()
    UPGRADE['launch'](VPN['NAME'])
    editor()
    CATALOG['control'](GEO, 'Выбор профиля · 2')
    tap(ui('Действия с профилем', unique=True))
    with REV['pick']('Импорт из файла', POLICY):
        tap(ui('Сохранить', 'Имя нового профиля', 'Отмена', unique=True, timeout=60))
        CATALOG['control'](GEO, 'Выбор профиля · 3')


def switch(source, target, *, cancel=False):
    print('STEP open live routing editor', flush=True)
    editor()
    print('STEP select current profile row', flush=True)
    tap(CATALOG['control'](source, 'Выбор профиля · 3'))
    print('STEP select target profile', flush=True)
    tap(ui(target, 'Выбор профиля', source, unique=True))
    print('STEP cancel switch' if cancel else 'STEP confirm switch', flush=True)
    title = f'Переключить на «{target}»?'
    button = ui('Переподключиться', title, 'Отмена', unique=True)
    tap(ui('Отмена', title, unique=True) if cancel else button)
    print('STEP verify selected profile', flush=True)
    CATALOG['control'](source if cancel else target, 'Выбор профиля · 3')
    shell('input keyevent BACK')
    tap(ui('VPN', 'Профили маршрутизации', unique=True))
    LAB['active'](VPN['NAME'])


def dns(snapshot, name, blocked):
    for index, kind in enumerate(('A', 'AAAA')):
        query = ROUTES['dns_query'](name, (1, 28)[index])
        expected = None if blocked else PEER['DOMAINS'][name][index]
        ROUTES['witness'](snapshot, {(kind, name)}, blocked, lambda: ROUTES['check_dns'](
            query, ROUTES['exchange']('UDP', '172.28.0.2', 53, query), expected))


def blocked_tcp(snapshot):
    port = TRAFFIC['PORT']
    request = (f'GET /{secrets.token_hex(16)} HTTP/1.1\r\nHost: {ADDED}\r\nConnection: close\r\n\r\n').encode()

    def probe():
        result = ROUTES['exchange']('TCP', ADDED, port, request)
        require(result in (b'EOF\n', b'RESET\n'), 'Expected TCP rejection on the added prefix')

    ROUTES['witness'](snapshot, {('TCP', ADDED, port)}, True, probe)


def check(snapshot, markers, accepted, identity, profile, *, cancelled=False):
    PREP['PEER']['isolation']()
    current, before = ROUTES['connection']()
    require(current == identity, 'VPN network or TUN replaced during profile change')
    if profile == GEO:
        REV['traffic'](snapshot, markers, REV['NEW'])
    else:
        # Positive controls bracket the rejection. A reset alone cannot
        # distinguish a policy block from a failed direct connection.
        TRAFFIC['http'](snapshot, INSIDE, INSIDE)
        blocked_tcp(snapshot)
        TRAFFIC['http'](snapshot, REMOVED, REMOVED)
    dns(snapshot, DENY, profile == LOCAL)
    # Use a fresh allowed name after cancellation on the unchanged core.
    dns(snapshot, 'route.test' if cancelled else 'other.test', False)
    current, after = ROUTES['connection']()
    require(current == identity and all(a > b for a, b in zip(after, before, strict=True)),
            'VPN changed or TUN counters did not advance in both directions')
    if profile == LOCAL:
        require(not accepted.is_set(), 'Direct connection with the non-Geo profile')
    print('PASS TCP and DNS A/AAAA', profile, 'after cancellation' if cancelled else '', flush=True)


def session(snapshot, markers, accepted, start, target):
    REV['stop']()
    UPGRADE['launch'](VPN['NAME'])
    tap(ui('Подключить VPN', VPN['NAME'], unique=True))
    LAB['active'](VPN['NAME'])
    failure = None
    try:
        identity, _ = ROUTES['connection']()
        check(snapshot, markers, accepted, identity, start)
        if start == GEO:
            # Keep this latch armed until explicitly switching back, including
            # cancellation and the next cold start.
            accepted.clear()
        switch(start, target)
        check(snapshot, markers, accepted, identity, target)
        if target == LOCAL:
            switch(LOCAL, GEO, cancel=True)
            check(snapshot, markers, accepted, identity, LOCAL, cancelled=True)
    except Exception as error:
        failure = error
        raise
    finally:
        try:
            tap(ui('Отключить VPN', VPN['NAME'], unique=True))
            ui('VPN выключен', 'Подключить VPN')
            LAB['expect_tunnels'](0)
            UPGRADE['guard'](installed=True)
        except Exception as cleanup:
            if failure is None:
                raise
            # The editor may still obscure Home. Report the first failing
            # assertion and always discard this guest after a cleanup error.
            print('FAIL VPN cleanup also failed', type(cleanup).__name__, flush=True)
            raise failure from cleanup


def run(args):
    require(args.disposable, 'Requires --disposable')
    PREP['guard'](disposable_local=True)
    apk, code = SIGNED['candidate'](args)
    old, new, damaged = REV['fixtures'](args.snapshots)
    PEER['enable_geo']()
    PEER['GEO_TCP'].update((ADDED, REMOVED))
    accepted = threading.Event()
    with ExitStack() as stack:
        markers = {ip: stack.enter_context(TRAFFIC['direct_sink'](accepted, address=ip))
                   for ip in (INSIDE, ADDED, REMOVED)}
        snapshot = stack.enter_context(PEER['route_peer']())
        stack.enter_context(TRAFFIC['guest_probe'](args.ndk))
        for ip, marker in markers.items():
            accepted.clear()
            TRAFFIC['http'](snapshot, ip, ip, marker, preflight=True)
            require(accepted.is_set(), 'Missing direct sink preflight')
        UPGRADE['install'](apk, code, replace=False)
        REV['install_profile'](old, damaged)
        VPN['exercise'](snapshot, lambda counter: REV['traffic'](counter, markers, REV['OLD']))
        prepare(new)
        session(snapshot, markers, accepted, GEO, LOCAL)
        session(snapshot, markers, accepted, LOCAL, GEO)
    print(f'PASS signed versionCode={code} live routing, cancellation, cold start and Geo return', flush=True)


if __name__ == '__main__':
    parser = REV['snapshot_parser'](__doc__)
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], REV['PRESET']['LAB']['Failure'],
            ROUTES['LAB']['Failure'], PREP['LAB']['Failure'], PREP['PEER']['Failure'],
            PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, snapshots, NDK and APK inputs.\n')
