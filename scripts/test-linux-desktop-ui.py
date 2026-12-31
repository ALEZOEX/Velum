#!/usr/bin/env python3
"""Opt-in offline UI check for an unpacked Linux release.

Run python3 -IB scripts/test-linux-desktop-ui.py --bundle /absolute/bundle
inside a disposable unshare --map-root-user --mount --pid --fork --mount-proc
--net environment with private tmpfs /tmp and /run. Supply fresh HOME,
XDG_RUNTIME_DIR, VELUM_CONFIG_DIR and a synthetic VELUM_TOKEN_FILE on them.
The caller owns isolation and teardown. No desktop or bus is reused.
Requires Xvfb, GTK 3, dbus-daemon, AT-SPI and PyGObject. The subscription
pass also needs xdotool for GTK's native chooser and a masked /dev/net/tun.
Run --subscription-traffic separately with a TUN device in an equally
isolated user, PID, mount and network namespace. The two passes cover
different device conditions.
"""
import argparse
from contextlib import contextmanager, nullcontext
import fcntl
from functools import partial
import importlib.util
import json
import os
import runpy
import select
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

NAME = 'VelumOfflineUI'
URI = ('vless://11111111-2222-4333-8444-555555555555@192.0.2.1:443'
       '?type=tcp&security=tls&sni=ui.invalid#' + NAME)
ADD = 'Добавить'
PASTE = 'Вставить'
SAVE = 'Добавить сервер'
FIELD = 'Ссылка или WireGuard .conf'
PREVIEW = 'новых профилей — 1 из 1'
XRAY_PREVIEW = 'JSON Xray · новых профилей — 194 из 194'
DETAILS = 'Параметры сервера'
INSPECTOR = 'Показать JSON'
HIDE_ACCESS = 'Скрыть данные доступа'
COPY_JSON = 'Копировать JSON'
COPY_SNI = 'Скопировать SNI'
SNI_COPIED = 'SNI скопирован'
DELETE = 'Удалить сервер'
PROMPT = 'Удалить сервер?'
CONFIRM = 'Продолжить'
LIBRARY = Path(__file__).resolve().parent / 'testdata' / 'linux-desktop-library.py'
LOCAL_START = 'Запустить без службы'
LOCAL_READY = 'Локальный режим'
IDLE = 'Нажмите для подключения'
SOURCE = 'Atlas 001'
PROVIDER = 'Boreal'
FIRST = 'Boreal 001'
SECOND = 'Boreal 002'
APPLICATIONS = 'Приложения для этой подписки'
CONSENT = 'Согласен на прямой выход в обход VPN. Он может раскрыть мой реальный IP.'
PROBE = '/tmp/home/VelumProbe'
LABELS = (LOCAL_START, LOCAL_READY, XRAY_PREVIEW, IDLE, SOURCE, PROVIDER, FIRST, SECOND,
          ADD, SAVE, FIELD, PREVIEW, DETAILS, INSPECTOR, DELETE, PROMPT, CONFIRM, NAME,
          HIDE_ACCESS, COPY_JSON, COPY_SNI, SNI_COPIED,
          'Отмена', 'Закрыть импорт', PASTE, 'Серверы', 'Подключить', 'Мои серверы', 'VLESS', 'TCP', 'TLS',
          'Ожидание ссылки', 'Не удалось распознать данные', 'Добавить провайдера',
          'HTTPS-подписка', 'Правила подписки', 'Принять правила', 'Геобаз готово',
          'Загрузка геобаз', 'Повторить загрузку', 'VelumLab', 'North001', 'Подписки',
          'Обновить подписку', 'Подписка обновлена', 'SouthAlias', 'SouthRenamed', 'South002',
          'North099', 'South100', 'North101', 'Избранное', 'Сбросить фильтры',
          'Настройки подписки', 'Локальный прокси', 'Весь трафик · TUN', 'Системный туннель TUN',
          APPLICATIONS, 'Выбрать файл', 'Удалить подписку', 'Напрямую', 'Обход',
          'Выбранные', 'Сохранить', 'Серверов к удалению', CONSENT, PROBE, 'Open File',
          'Open', 'Cancel', 'VelumProbe', 'Location', 'Search', 'Home',
          'Настройки', 'Служба Velum', 'Управление службой Linux', 'Ошибка проверки systemd')


class Failure(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Failure(message)


def mount_id(path):
    fd = os.open(path, os.O_DIRECTORY | os.O_PATH)
    try:
        for line in Path(f'/proc/self/fdinfo/{fd}').read_text().splitlines():
            if line.startswith('mnt_id:'):
                return line.split()[1]
        raise Failure('missing mount ID')
    finally:
        os.close(fd)


def check_mounts(mountinfo, visible):
    # Covered mounts and their descendants remain in mountinfo after unshare.
    roots = {visible['/tmp'], visible['/run']}
    required = {'/tmp': 'tmpfs', '/run': 'tmpfs', '/proc': 'proc'}
    for line in mountinfo.splitlines():
        fields, fs = line.split(' - ', 1)
        parts = fields.split()
        target = parts[4]
        if parts[1] in roots:
            raise Failure('unexpected nested mount')
        if parts[0] == visible.get(target):
            require(parts[3] == '/' and fs.split()[0] == required.pop(target)
                    and not any(p.startswith('shared:') for p in parts[6:]),
                    'expected private tmpfs and proc mounts')
    require(not required, 'missing private mounts')


def check_isolation():
    uid_map = Path('/proc/self/uid_map').read_text().split()
    require(os.getuid() == 0 and len(uid_map) == 3 and uid_map[0] == '0'
            and int(uid_map[1]) > 0 and uid_map[2] == '1',
            'requires single unprivileged --map-root-user')
    check_mounts(Path('/proc/self/mountinfo').read_text(),
                 {p: mount_id(p) for p in ('/tmp', '/run', '/proc')})
    user = Path('/proc/self/ns/user').stat()
    for name in ('mnt', 'pid', 'net'):
        with open('/proc/self/ns/' + name, 'rb') as ns:
            owner = fcntl.ioctl(ns, 0xb701)  # NS_GET_USERNS
            try:
                require(os.path.samestat(os.fstat(owner), user),
                        'namespace must belong to this user namespace')
            finally:
                os.close(owner)
    require(Path('/proc/1/ns/pid').samefile('/proc/self/ns/pid')
            and [name for _, name in socket.if_nameindex()] == ['lo'],
            'expected private PID and loopback-only network namespaces')


def private_env(source):
    env = {}
    for key in ('HOME', 'XDG_RUNTIME_DIR', 'VELUM_CONFIG_DIR', 'VELUM_TOKEN_FILE'):
        path = Path(source.get(key, ''))
        require(path.is_absolute() and len(path.parts) >= 3
                and path.parts[1] in ('tmp', 'run') and path.resolve() == path,
                'expected private ' + key)
        env[key] = str(path)
    require(Path(env['VELUM_TOKEN_FILE']).is_file(), 'missing synthetic token file')
    config = Path(env['VELUM_CONFIG_DIR'])
    require(not config.exists() or all(p == Path(env['VELUM_TOKEN_FILE'])
                                        for p in config.iterdir()), 'expected empty config')
    bus = Path(env['XDG_RUNTIME_DIR']) / 'ui-bus'
    require(not any(c in str(bus) for c in ',;=%'), 'unsafe runtime directory')
    require(not bus.exists() and not Path('/tmp/.X11-unix/X77').exists(),
            'expected unused display and bus')
    return dict(env, PATH='/usr/bin:/bin', LANG='C.UTF-8', DISPLAY=':77',
                GDK_BACKEND='x11', LIBGL_ALWAYS_SOFTWARE='1', LP_NUM_THREADS='2',
                GTK_MODULES='atk-bridge',
                ATSPI_DBUS_IMPLEMENTATION='dbus-daemon',
                GSETTINGS_BACKEND='memory', DBUS_SESSION_BUS_ADDRESS='unix:path=' + str(bus),
                DBUS_SYSTEM_BUS_ADDRESS='unix:path=/run/no-system-bus')


def startup_diagnostic(data):
    # Never print a crash dump, command line, log line, or arbitrary filename.
    for token, description in (
        (b'libGLESv2.so', 'GLESv2 library'),
        (b'libEGL.so', 'EGL library'),
        (b'libGLX.so', 'GLX library'),
        (b'GLIBCXX_', 'C++ runtime version'),
        (b'GLIBC_', 'C runtime version'),
        (b'undefined symbol', 'unresolved symbol'),
        (b'cannot open shared object file', 'missing shared library'),
        (b'cannot open display', 'display unavailable'),
        (b'Failed to create EGL', 'EGL initialization'),
        (b'Failed to initialize EGL', 'EGL initialization'),
        (b'OpenGL', 'OpenGL initialization'),
    ):
        if token in data:
            return description
    return 'unclassified'


@contextmanager
def process(*argv, env=None):
    with tempfile.TemporaryFile(dir='/tmp') as errors, \
            subprocess.Popen(argv, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=errors) as child:
        try:
            yield child
        except Failure:
            code = child.poll()
            if code is not None:
                # Only this lab's private tmpfs holds the unfiltered output.
                data = os.pread(errors.fileno(), 16384, 0)
                print(f'Child status {code}, {startup_diagnostic(data)}', file=sys.stderr)
            raise
        finally:
            child.terminate()
            try:
                child.wait(timeout=4)
            except subprocess.TimeoutExpired:
                child.kill()


def wait(child, label, predicate, timeout=15):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        require(child.poll() is None, 'process exited during ' + label)
        result = predicate()
        if result:
            return result
        time.sleep(.15)
    raise Failure('timeout during ' + label)


def stored(path, present):
    if not path.is_file():
        return False
    data = json.loads(path.read_bytes())
    rows = data.get('profiles')
    if data.get('subscriptions') != [] or not isinstance(rows, list):
        return False
    if not present:
        return rows == []
    return (len(rows) == 1 and rows[0].get('uri') == URI and rows[0].get('name') == NAME
            and rows[0].get('subscriptionId') is None)


def walk(node):
    yield node
    for i in range(node.get_child_count()):
        child = node.get_child_at_index(i)
        if child is not None:
            yield from walk(child)


def snapshot(desktop, pid):
    rows = []
    for i in range(desktop.get_child_count()):
        app = desktop.get_child_at_index(i)
        if not app or app.get_process_id() != pid:
            continue
        for node in walk(app):
            name = (node.get_name() or node.get_description() or '').strip()
            actions = []
            if node.get_action_iface() is not None:
                actions = [(node.get_action_name(j) or '').lower() for j in range(node.get_n_actions())]
            rows.append((node, name, actions))
    return rows


def diagnose(rows):
    # Only emit fixed UI labels, never arbitrary accessible text, links or logs.
    print('AT-SPI nodes:', len(rows), flush=True)
    for _, name, actions in rows:
        known = [label for label in LABELS if label in name]
        safe = [a for a in actions if a in ('click', 'tap', 'activate', 'press')]
        # A stale accessibility object may throw while reporting the failure.
        # Render the captured fields only and preserve the original exception.
        print(known, safe, len(actions), bool(name), flush=True)


def find(rows, label, action=False):
    matches = []
    for node, name, actions in rows:
        if action and name == label:
            for index, verb in enumerate(actions):
                if verb in ('click', 'tap', 'activate', 'press'):
                    matches.append((node, index))
                    break
        elif not action and label in name:
            return node
    require(len(matches) <= 1, 'ambiguous control ' + label)
    return matches[0] if matches else None


def load_library():
    spec = importlib.util.spec_from_file_location('desktop_library', LIBRARY)
    library = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(library)
    return library


def launcher_path():
    for directory in ('/usr/libexec', '/usr/lib/at-spi2-core', '/usr/lib'):
        launcher = Path(directory) / 'at-spi-bus-launcher'
        if launcher.is_file() and os.access(launcher, os.X_OK):
            return launcher
    raise Failure('missing executable at-spi-bus-launcher')


def profile_action(rows, target, selected):
    # InkWell merges the name with protocol and transport on separate lines.
    # Restrict the relaxed match to synthetic profile rows on the idle screen.
    if not find(rows, IDLE) or find(rows, SOURCE):
        return None
    profiles = [(node, name.split('\n', 1)[0], actions)
                for node, name, actions in rows]
    if selected and (sum(name == selected for _, name, _ in profiles) != 1
                     or find(profiles, selected, True)):
        return None
    return find(profiles, target, True)


def isolated_clipboard():
    import gi
    gi.require_version('Gtk', '3.0')
    gi.require_version('Gdk', '3.0')
    from gi.repository import Gdk, Gtk
    return Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)


@contextmanager
def window(desktop, GLib, binary, diagnostic, env=None):
    with process(binary, env=env) as app:
        rows = []
        latest = []

        def refresh():
            nonlocal rows, latest
            while GLib.MainContext.default().iteration(False):
                pass
            try:
                rows = snapshot(desktop, app.pid)
                if rows:
                    latest = rows
            except GLib.Error as err:
                if diagnostic:
                    print('AT-SPI refresh interrupted', int(err.code), flush=True)
                rows = []
            return rows

        def see(label, timeout=15):
            return wait(app, label, lambda: find(refresh(), label), timeout=timeout)

        def press(label, timeout=15, *, closed=None, visible=None):
            nonlocal latest

            def target():
                rows = refresh()
                if closed and find(rows, closed):
                    return None
                if visible and not find(rows, visible):
                    return None
                return find(rows, label, True)

            previous = None

            def ready():
                nonlocal previous
                candidate = target()
                if closed and candidate != previous:
                    previous = candidate
                    return None
                return candidate

            node, index = wait(app, label, ready, timeout=timeout)
            # A transport error can follow successful delivery. Never replay it.
            try:
                accepted = node.do_action(index)
            except GLib.Error as err:
                latest = None
                phase = 'action after dialog' if closed else 'action'
                raise Failure(f'AT-SPI {phase} code {int(err.code)}') from None
            require(accepted, 'failed action ' + label)

        try:
            yield app, refresh, see, press
        except Exception:
            if diagnostic and latest is not None:
                diagnose(latest)
            raise


def accessible_text(node):
    if node.get_text_iface() is None:
        return ''
    from gi.repository import Atspi
    return Atspi.Text.get_text(node, 0, -1) or ''


def check_private_inspector(rows):
    # Flutter exposes SelectableText values through AT-SPI Text, and can
    # leave the accessible name empty. Never log the text, even on failure.
    values = [value for node, name, _ in rows for value in (name, accessible_text(node))]
    require(find(rows, INSPECTOR, True) and any('ui.invalid' in v for v in values),
            'expected hidden credentials and the fixture SNI')
    credential = URI.split('@')[0].removeprefix('vless://')
    require(not find(rows, HIDE_ACCESS) and not find(rows, COPY_JSON)
            and all(credential not in v for v in values),
            'unexpected credential disclosure in server details')


def exercise(desktop, GLib, binary, diagnostic):
    config = Path(os.environ['VELUM_CONFIG_DIR']) / 'profiles.json'
    library = load_library()
    for stage in ('import', 'delete', 'choose', 'reopen'):
        if stage == 'choose':
            library.seed(config)
            require(library.matches(config, SOURCE), 'invalid library seed')
        with window(desktop, GLib, binary, diagnostic) as (app, refresh, see, press):
            if stage == 'import':
                see(ADD)
                if diagnostic:
                    diagnose(refresh())
                press(ADD)
                see(FIELD)
                if diagnostic:
                    diagnose(refresh())
                # Flutter may acknowledge EditableText without running its input formatter.
                # GTK serves the synthetic clipboard via refresh() on this private X server.
                clipboard = isolated_clipboard()
                # Preview a raw Xray array, then replace the draft. Only the
                # single URI may reach storage when the user confirms.
                for payload, expected in ((library.xray_feed(), XRAY_PREVIEW), (URI, PREVIEW)):
                    clipboard.set_text(payload, -1)
                    try:
                        press(PASTE)
                        see(expected)
                    finally:
                        clipboard.clear()
                print('Previewed 194 JSON Xray records and replaced the draft', flush=True)
                press(SAVE)
                wait(app, 'profile save', lambda: stored(config, True))
                see(NAME)
                print('Imported one local profile', flush=True)
            elif stage == 'delete':
                see(NAME)
                if diagnostic:
                    diagnose(refresh())
                press(DETAILS)
                see(INSPECTOR)
                check_private_inspector(refresh())
                clipboard = isolated_clipboard()
                try:
                    press(COPY_SNI)
                    see(SNI_COPIED)
                    require(clipboard.wait_for_text() == 'ui.invalid', 'wrong SNI clipboard content')
                finally:
                    clipboard.clear()
                press(INSPECTOR)
                see(COPY_JSON)
                press(HIDE_ACCESS)
                see(INSPECTOR)
                check_private_inspector(refresh())
                print('Copied only SNI, revealed and hid JSON in server details', flush=True)
                if diagnostic:
                    diagnose(refresh())
                press(DELETE)
                see(PROMPT)
                see(NAME)
                press(CONFIRM)
                wait(app, 'profile deletion', lambda: stored(config, False))
                wait(app, 'empty home', lambda: find(visible := refresh(), SAVE)
                     and not find(visible, NAME))
                print('Reopened and removed the profile', flush=True)
            else:
                see(SOURCE)
                press(PROVIDER)
                # The selected row has no tap action. After restart the other
                # row must still be actionable, ruling out a disabled screen.
                if stage == 'choose':
                    previous, target, other = SOURCE, FIRST, SECOND
                else:
                    previous, target, other = FIRST, SECOND, FIRST
                require(library.matches(config, previous), 'unexpected library on launch')
                node, index = wait(app, 'select ' + target, lambda: profile_action(
                    refresh(), target, previous if stage == 'reopen' else None))
                require(node.do_action(index), 'failed selection ' + target)
                wait(app, 'save ' + target, lambda: library.matches(config, target))
                wait(app, 'selected ' + target,
                     lambda: profile_action(refresh(), other, target))
                print('Selected ' + target + ' among 194 profiles', flush=True)


def press_titled_row(app, refresh, title):
    # GTK exposes the ListTile as "title\ncurrent policy". Only the first
    # line identifies the tile. Neither a subtitle nor a partial title does.
    def tile():
        return find([(node, name.partition('\n')[0], actions)
                     for node, name, actions in refresh()], title, True)

    node, index = wait(app, title, tile)
    require(node.do_action(index), 'failed action ' + title)


def desktop_x(*args, search=False):
    result = subprocess.run(['/usr/bin/xdotool', *args], stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, timeout=6, text=True)
    if search and result.returncode == 1 and not result.stdout:
        return None
    require(result.returncode == 0, 'desktop input command failed')
    return result.stdout.strip()


def check_server_jump(app, refresh, config, idle):
    def selected(index, title):
        data = json.loads(config.read_bytes())
        return data['selected'] == index and data['profiles'][index]['name'] == title

    def search(title):
        require(desktop_x('getwindowfocus') == win, 'Velum lost focus')
        desktop_x('key', 'ctrl+f')
        desktop_x('type', '--delay', '45', title.lower())

        def filtered():
            rows = refresh()
            # "north00" already includes North001, but Submit is ignored
            # until Flutter advertises exactly one selectable result.
            return (find(rows, title) and find(rows, 'Сбросить фильтры')
                    and find(rows, 'Enter — выбрать сервер')
                    and not find(rows, 'North099') and not find(rows, 'North101'))

        wait(app, 'filtered list for ' + title, filtered)

    def choose(index, title):
        search(title)
        desktop_x('key', 'Return')
        wait(app, 'save ' + title, lambda: selected(index, title))
        require(idle(), 'VPN active after selecting ' + title)

    def restored():
        rows = refresh()
        return (find(rows, 'North099') and find(rows, 'South100') and find(rows, 'North101')
                and not find(rows, 'Сбросить фильтры'))

    require(selected(0, 'North001') and idle(), 'unexpected initial server or VPN state')
    wait(app, 'initial server list', lambda: find(refresh(), 'South002'))
    win = desktop_x('search', '--onlyvisible', '--all', '--pid', str(app.pid), '--name', '^Velum$')
    require(win.isdecimal() and desktop_x('getwindowpid', win) == str(app.pid),
            'non-unique or foreign Velum window')
    desktop_x('windowfocus', '--sync', win)
    choose(99, 'South100')
    search('North001')
    filtered_rows = refresh()
    require(not find(filtered_rows, 'South100') and selected(99, 'South100') and idle(),
            'search did not hide the selected server or changed VPN state')
    require(find(filtered_rows, 'К выбранному серверу (Ctrl+J) — сбросить фильтры', True),
            'no accessible action to reveal the selected server')
    require(desktop_x('getwindowfocus') == win, 'Velum lost focus before Ctrl+J')
    desktop_x('key', 'ctrl+j')
    wait(app, 'Ctrl+J restoring row 100 and its neighbours', restored)
    require(selected(99, 'South100') and idle(), 'Ctrl+J changed selection or connected VPN')
    print('Ctrl+J cleared search and restored rows 99–101, South100 still selected, VPN off', flush=True)
    # Restore the original selection before the existing restart and traffic checks.
    choose(0, 'North001')
    # Ctrl+J intentionally keeps the filter once its result is selected.
    # The save can finish before that frame reaches the accessibility tree.
    def reset_visible_filter():
        rows = refresh()
        if find(rows, 'К выбранному серверу (Ctrl+J)', True):
            return find(rows, 'Сбросить фильтры', True)

    reset, index = wait(app, 'selected North001 in filtered list', reset_visible_filter)
    require(reset.do_action(index), 'failed to clear search after selecting North001')
    wait(app, 'original list', lambda: find(refresh(), 'South002'))


def pick_probe(app, refresh):
    # Only ever type into this GUI's own GTK dialog on the private Xvfb.
    # The selected executable is not started.
    require(os.environ.get('DISPLAY') == ':77' and os.getpid() == 1
            and Path('/tmp/.X11-unix/X77').is_socket(),
            'expected a private subscription display')

    x = desktop_x
    win = wait(app, 'native GTK file chooser',
               lambda: x('search', '--onlyvisible', '--all', '--pid', str(app.pid),
                         '--name', '^Open File$', search=True))
    require(win.isdecimal() and x('getwindowpid', win) == str(app.pid),
            'non-unique or foreign GTK file chooser')
    x('windowfocus', '--sync', win)
    wait(app, 'GTK chooser buttons', lambda: find(refresh(), 'Open File'))
    require(x('getwindowfocus') == win, 'native GTK chooser lost focus')
    x('key', 'ctrl+l')
    from gi.repository import Atspi

    def location():
        for node, _, _ in refresh():
            if (node.get_editable_text_iface() is not None
                    and node.get_state_set().contains(Atspi.StateType.FOCUSED)):
                return node
        return None

    editor = wait(app, 'GTK location entry', location)
    require(editor.set_text_contents(PROBE) and Atspi.Text.get_text(editor, 0, -1) == PROBE,
            'GTK picker did not accept exact probe path')
    require(x('getwindowfocus') == win, 'native GTK chooser lost focus')

    def open_button():
        target = find(refresh(), 'Open', True)
        if target and target[0].get_state_set().contains(Atspi.StateType.SENSITIVE):
            return target
        return None

    button, idx = wait(app, 'enabled native Open', open_button)
    require(Atspi.Text.get_text(editor, 0, -1) == PROBE and button.do_action(idx),
            'GTK picker failed to open probe')


def app_mode(path, mode):
    sub, = json.loads(path.read_bytes())['subscriptions']
    if mode == 'provider':
        return 'sourceApps' not in sub
    return sub.get('sourceApps') == dict(mode=mode, processes=[PROBE])


API_SOCKET = ('tcp', f'0100007F:{27841:04X}')


def listeners():
    # /proc/net is scoped to the test's private network namespace.
    result = []
    for table in ('tcp', 'tcp6', 'udp', 'udp6'):
        path = Path('/proc/net') / table
        if table.endswith('6') and not path.exists():
            continue
        for line in path.read_text().splitlines()[1:]:
            fields = line.split()
            if fields[3] == ('0A' if table.startswith('tcp') else '07'):
                result.append((table, fields[1], fields[9]))
    return result


def console_status(status):
    expected = dict(serviceMode='console', state='disconnected', connectionPending=False,
                    tunAllowed=False, mode='proxy', engineState='stopped', reconnectAttempts=0)
    for key, value in expected.items():
        require(type(status.get(key)) is type(value) and status[key] == value,
                'unexpected local daemon ' + key)


def owns_tcp(pid, source, destination):
    """Prove that the origin was reached by this test's server, not directly."""
    local, remote = (f'0100007F:{port:04X}' for port in (source, destination))
    sockets = set()
    for row in Path('/proc/net/tcp').read_text().splitlines()[1:]:
        fields = row.split()
        if fields[1:4] == [local, remote, '01']:
            sockets.add('socket:[' + fields[9] + ']')
    if len(sockets) != 1:
        return False
    for fd in Path('/proc', str(pid), 'fd').iterdir():
        try:
            if os.readlink(fd) in sockets:
                return True
        except FileNotFoundError:
            pass
    return False


def exercise_local_proxy(app, binary, root, see, press, status_read, owner):
    """Drive the bundled XHTTP bridge and verify the actual last hop."""
    import http.client
    import uuid
    # Share only the portable XHTTP fixture and HTTP nonce, never invoke
    # the platform-specific runtime runner.
    peers = runpy.run_path(str(LIBRARY.parent.parent / 'tests' / 'windows_runtime.py'))

    def check_peer(source, destination):
        require(server.poll() is None and owns_tcp(server.pid, source, destination),
                'HTTP origin did not receive data from the XHTTP server')

    with peers['fixture'](check_peer) as (origin, nonce):
        with socket.socket() as reserve:
            reserve.bind(('127.0.0.1', 0))
            port = reserve.getsockname()[1]
        identity = str(uuid.uuid4())
        config = root / 'server.json'
        config.write_text(json.dumps(peers['xhttp_config'](port, origin, identity)))
        with process(binary.parent / 'bin/xray', 'run', '-config', config) as server:
            wait(server, 'isolated XHTTP server',
                 lambda: any(row[:2] == ('tcp', f'0100007F:{port:04X}') for row in listeners()))
            press(ADD)
            see(FIELD)
            clipboard = isolated_clipboard()
            clipboard.set_text(f'vless://{identity}@127.0.0.1:{port}?type=xhttp'
                               '&security=none&path=%2Ftest-xhttp&mode=auto#VelumLocalTrial', -1)
            try:
                press(PASTE)
                see(PREVIEW)
            finally:
                clipboard.clear()
            press(SAVE)
            see('VelumLocalTrial')
            for attempt in range(3):
                press('Подключить')
                see('Отключить', timeout=35)
                status = status_read()
                require(status['state'] == 'running' and status['mode'] == 'proxy'
                        and status['engine'] == 'sing-box+xray'
                        and status['proxy'] == '127.0.0.1:2080' and status['tunAllowed'] is False,
                        'unexpected XHTTP state')
                client = http.client.HTTPConnection('127.0.0.1', 2080, timeout=16)
                client.set_tunnel('127.0.0.1', origin)
                peers['request_probe'](client, '/xhttp', nonce)
                if attempt == 2:
                    # The verified GUI started both cores through its child.
                    # Leave the transport up, then lose the GUI without Dart
                    # cleanup. The private pipe must release the whole tree.
                    for executable in ('sing-box', 'xray'):
                        children = [p for p in bundled_daemons(binary.parent / 'bin' / executable)
                                    if f'PPid:\t{owner}' in (p / 'status').read_text().splitlines()]
                        require(len(children) == 1, 'unexpected local proxy child')
                    require(app.poll() is None, 'GUI exited before crash exercise')
                    app.kill()
                    print('Verified live XHTTP before GUI SIGKILL', flush=True)
                    return
                press('Отключить')
                wait(app, 'XHTTP disconnect', lambda: status_read().get('state') == 'disconnected')
                console_status(status_read())
                require(all(s[:2] != ('tcp', f'0100007F:{2080:04X}') for s in listeners()),
                        'local proxy still listening')
                print('Verified GUI XHTTP proxy and disconnect', attempt + 1, flush=True)


def bundled_daemons(daemon):
    for proc in Path('/proc').glob('[0-9]*'):
        try:
            if (proc / 'exe').samefile(daemon):
                yield proc
        except FileNotFoundError:
            continue


def local_child(app, daemon):
    sockets = listeners()
    if not sockets:
        return None
    require(len(sockets) == 1 and sockets[0][:2] == API_SOCKET,
            'expected only the loopback API listener')
    for proc in bundled_daemons(daemon):
        try:
            args = (proc / 'cmdline').read_bytes().split(b'\0')
            stdin = proc / 'fd/0'
            require(b'--gui-stdin' in args and (stdin.is_fifo() or stdin.is_socket())
                    and f'PPid:\t{app.pid}' in (proc / 'status').read_text().splitlines(),
                    'expected GUI-owned console daemon')
            if any(fd.readlink() == Path('socket:[' + sockets[0][2] + ']')
                   for fd in (proc / 'fd').iterdir()):
                return int(proc.name)
        except FileNotFoundError:
            continue
    return None


def first_launch(desktop, GLib, binary, diagnostic, get):
    require(not Path('/dev/net/tun').exists(), 'desktop UI test requires a masked TUN device')
    daemon = binary.parent / 'bin/velumd'
    with tempfile.TemporaryDirectory(dir='/tmp') as home:
        config = Path(home) / 'config'
        config.mkdir()
        env = dict(os.environ, HOME=home, VELUM_CONFIG_DIR=str(config), TMPDIR=home)
        env.pop('VELUM_TOKEN_FILE', None)
        token = config / 'token'

        def status_read():
            return get('status', token_path=token)

        require(not listeners() and not any(bundled_daemons(daemon)), 'expected no initial daemon')
        with window(desktop, GLib, binary, diagnostic, env=env) as (app, refresh, see, press):
            wait(app, LOCAL_START, lambda: find(refresh(), LOCAL_START, True))
            require(not listeners() and not any(bundled_daemons(daemon))
                    and not list(Path(home).glob('velum-core-*')),
                    'daemon started before consent')
            press(LOCAL_START)
            pid = wait(app, 'GUI daemon listener', lambda: local_child(app, daemon))
            see(LOCAL_READY)
            require(not token.is_symlink() and token.is_file() and token.stat().st_mode & 0o777 == 0o600,
                    'expected fresh private token')
            console_status(status_read())
            press('Остановить локальный режим')
            see(LOCAL_START)
            require(not listeners() and not Path(f'/proc/{pid}').exists()
                    and not list(Path(home).glob('velum-core-*')), 'explicit stop incomplete')
            press(LOCAL_START)
            pid = wait(app, 'restart local process', lambda: local_child(app, daemon))
            see(LOCAL_READY)
            console_status(status_read())
            print('Verified fresh private token, explicit local stop and restart', flush=True)
            dirs = list(Path(home).glob('velum-core-*'))
            require(len(dirs) == 1 and dirs[0].is_dir() and dirs[0].stat().st_mode & 0o077 == 0,
                    'expected private daemon runtime')
            exercise_local_proxy(app, binary, Path(home), see, press, status_read, pid)
        # The namespace init adopts the daemon when the GUI is killed.
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            try:
                os.waitpid(pid, os.WNOHANG)
            except ChildProcessError:
                pass
            if (not Path(f'/proc/{pid}').exists() and not listeners() and not dirs[0].exists()
                    and not any(bundled_daemons(daemon.parent / 'sing-box'))
                    and not any(bundled_daemons(daemon.parent / 'xray'))):
                print('Verified local proxy tree, runtime and listeners gone after GUI SIGKILL', flush=True)
                return
            time.sleep(.15)
        raise Failure('GUI daemon did not release process, API and runtime')


def check_app_traffic(peer, mode, app, see, press, config, lab, *, selected=1, server='South002'):
    """Prove the saved choice was used by a connection made from the GUI."""
    data = json.loads(config.read_bytes())
    require(data['selected'] == selected and data['profiles'][selected]['name'] == server
            and app_mode(config, mode), 'unexpected test profile or app policy')
    see('Системный туннель TUN')
    require(lab['idle'](), 'VPN started before explicit connect')
    press('Подключить')
    see('Отключить', timeout=35)
    status = lab['get']('status')
    require(status.get('state') == 'running' and status.get('mode') == 'tun'
            and status.get('engine') == 'sing-box+xray', 'wrong running engine or mode')
    try:
        peer.check(mode)
    except Exception:
        log = json.dumps(lab['get']('logs')).lower()
        flags = ('not allowed', 'connection refused', 'failed to dial', 'timeout', 'x509',
                 'certificate', 'no such host', 'connection reset', 'no route', 'not found',
                 'unexpected status', 'eof', 'failed to fetch', 'broken pipe', 'unsupported')
        print('Transport diagnostics', [word for word in flags if word in log], flush=True)
        raise
    press('Отключить')
    wait(app, 'disconnect', lab['idle'], timeout=35)
    see('Подключить')
    peer.clean()
    print('Verified GTK-controlled TUN, two processes and disconnect:', mode, flush=True)


@contextmanager
def auto_control(fixture):
    """Confirm the excluded profile really accepts TCP, without contacting any provider."""
    require(os.getpid() == 1 and os.environ.get('XDG_RUNTIME_DIR') == '/run/ui',
            'expected private subscription traffic lab')
    target = (fixture['DIRECT'], fixture['OUTSIDE_PORT'])
    with socket.socket() as listener:
        listener.settimeout(3)
        listener.bind(target)
        listener.listen(8)
        with socket.create_connection(target, timeout=3) as check:
            received, source = listener.accept()
            received.close()
            require(source == check.getsockname(), 'wrong Auto control connection')
        yield listener
        require(not select.select([listener], [], [], 0)[0], 'excluded server received TCP traffic')


def subscription(desktop, GLib, binary, diagnostic, catalog, *, traffic=False, original_json=False,
                 auto_probe=False, alias_refresh=False, renamed_refresh=False, jump=False):
    """Run the packaged GUI and daemon against a single isolated provider."""
    lab = runpy.run_path(str(LIBRARY.with_name('linux-desktop-https.py')))
    config = Path(os.environ['VELUM_CONFIG_DIR']) / 'profiles.json'
    matches = lab['LAB']['matches']
    count = len(lab['LAB']['LINKS'])
    selected = 1
    server = 'South002' if traffic else 'North001'
    refresh_defaults = alias_refresh or renamed_refresh
    url = lab['URL']
    live_feed = None
    control = nullcontext()
    if traffic:
        require(Path('/dev/net/tun').is_char_device(), 'private TUN is required for traffic')
        fixture = runpy.run_path(str(LIBRARY.with_name('linux-desktop-traffic.py')))
        public, private = fixture['identities'](binary)
        links, live_feed = fixture['live_feed'](lab['LAB'], public, auto_probe=auto_probe,
                                                alias_refresh=refresh_defaults)
        matches = partial(matches, links=links, auto_probe=auto_probe)
        if refresh_defaults:
            live_feed = lab['LAB']['alias_feed'](lab, live_feed)
            matches = partial(matches, inline_metadata=True)
        if auto_probe:
            control = auto_control(fixture)
        peer = fixture['traffic'](binary, links[1], Path(PROBE), private, alias_refresh=refresh_defaults)
    else:
        require(not Path('/dev/net/tun').exists(), 'desktop UI test requires a masked TUN device')
        with open(PROBE, 'xb') as file:
            file.write(Path('/usr/bin/true').read_bytes())
        Path(PROBE).chmod(0o700)
        peer = nullcontext()

    if original_json:
        url, live_feed = lab['LAB']['original_json'](lab, live_feed)

    def offline_start():
        first_launch(desktop, GLib, binary, diagnostic, lab['get'])

    with lab['peers'](catalog, before_listen=None if traffic else offline_start,
                      live_feed=live_feed) as geo, peer as probe, control as witness, process(
            binary.parent / 'bin' / 'velumd', '--tun',
            '--token-file', os.environ['VELUM_TOKEN_FILE']) as daemon:
        wait(daemon, 'console daemon', lab['idle'])
        require(lab['inventory'](False), 'unexpected preinstalled Geo data')
        print('Fresh Geo catalog, console daemon idle', flush=True)
        with window(desktop, GLib, binary, diagnostic) as (app, refresh, see, press):
            press(ADD)
            see(FIELD)
            clipboard = isolated_clipboard()
            clipboard.set_text(url, -1)
            try:
                press(PASTE)
                see('HTTPS-подписка')
            finally:
                clipboard.clear()
            press('Добавить провайдера')
            # Hold the response only until we can verify the persisted state.
            # Waiting for the first large GTK accessibility tree here can
            # consume the daemon HTTP deadline under software rendering.
            wait(app, 'automatic Geo request', geo.started.is_set, timeout=35)
            require(not geo.provider.steps and not geo.provider.unexpected,
                    'unexpected provider request')
            require(matches(config, url), 'wrong subscription or premature approval')
            source = 'original JSON' if original_json else 'four links'
            print(f'Observed {source}, {len(lab["LAB"]["LINKS"])} Xray servers, Auto and unapproved routing',
                  flush=True)
            geo.release.set()
            wait(app, 'two Geo responses', geo.finished.is_set)
            print('Observed both pinned Geo requests', flush=True)
            see('Правила подписки', timeout=35)
            see('Геобаз готово · 2 из 2')
            require(matches(config, url) and lab['inventory'](True) and lab['idle'](),
                    'unexpected Geo cache, approval or VPN state')
            print('Geo verified by the daemon before approval', flush=True)
            press('Принять правила')
            wait(app, 'save approval', lambda: matches(config, url, approved=True))
            print('Recorded explicit approval', flush=True)
            see('North001')
        with window(desktop, GLib, binary, diagnostic) as (app, refresh, see, press):
            see('North001')
            see(lab['LAB']['GROUP'])
            see('Проверить и выбрать')
            print('Observed named provider Auto and its selection control on Home', flush=True)
            require(matches(config, url, approved=True) and lab['inventory'](True)
                    and lab['idle'](), 'unexpected state after restart')
            print('Verified RU, Epic Games, explicit approval and GUI restart, VPN off', flush=True)
            press('Локальный прокси')
            press('Весь трафик · TUN')
            see('Системный туннель TUN')
            require(lab['idle'](), 'mode selection connected VPN')
            print('Selected TUN without connecting', flush=True)
            if jump:
                press('Серверы')
                see('Избранное')
                check_server_jump(app, refresh, config, lab['idle'])
                press('Подключение')
                see('Системный туннель TUN')
                see('Проверить и выбрать')
                require(matches(config, url, approved=True) and lab['idle'](),
                        'unexpected state after leaving the server list')
            if traffic:
                if auto_probe:
                    require(json.loads(config.read_bytes())['selected'] == 0,
                            'selection changed before Auto')
                    press('Проверить и выбрать')
                else:
                    press_titled_row(app, refresh, 'South002')
                wait(app, 'select second server', lambda: json.loads(config.read_bytes())['selected'] == 1,
                     timeout=35 if auto_probe else 15)
                if auto_probe:
                    require(not select.select([witness], [], [], 0)[0], 'Auto probed outside the group')
                    require(matches(config, url, approved=True), 'Auto altered the approved subscription')
                    print('Verified provider Auto selected South002 from 186 members, excluded peer untouched',
                          flush=True)
                require(lab['idle'](), 'selecting an idle server connected the VPN')
            if refresh_defaults:
                require(matches(config, url, approved=True), 'unexpected state before refresh')
                baseline = json.loads(config.read_bytes())
                previous, = baseline['subscriptions']
                require(type(baseline['selected']) is int and baseline['selected'] == 1,
                        'expected South002 before port refresh')

                # Only the initial compact response carries usage metadata.
                # A successful full refresh replaces the entire usage snapshot.
                matches = partial(matches, inline_metadata=False)

                def refresh_provider(reply, *, closed=None):
                    # AutomaticProvider expects format=xray for a single pending step.
                    require(not geo.provider.steps and not geo.provider.unexpected, 'premature refresh')
                    geo.provider.steps.append(reply)
                    press('Обновить подписку', timeout=35, closed=closed)
                    see('Подписка обновлена', timeout=35)
                    require(not geo.provider.steps and not geo.provider.unexpected, 'wrong refresh request')
                    refreshed, = json.loads(config.read_bytes())['subscriptions']
                    require(refreshed['intervalMinutes'] == 720 and refreshed['autoUpdate'] is False,
                            'subscription update preferences changed during refresh')
                    require(all(refreshed.get(k) is None for k in ('upload', 'download', 'total', 'expires')),
                            'stale usage from the initial compact reply')

                rotated, response = fixture['port_response'](links, live_feed[1])
                closed = None
                for expected, reply, index in ((rotated, response, 3), (links, live_feed[1], 1)):
                    refresh_provider(reply, closed=closed)
                    saved = json.loads(config.read_bytes())
                    current, = saved['subscriptions']
                    require(current['id'] == previous['id'] and not current.get('error'),
                            'subscription replaced or failed during port refresh')
                    require(type(saved['selected']) is int and saved['selected'] == index,
                            'lost South002 selection during port refresh')
                    require(matches(config, url, approved=True, links=expected),
                            'wrong port, SNI, Auto membership or routing after port refresh')
                    require(lab['inventory'](True) and lab['idle'](), 'unexpected Geo or VPN state after port refresh')
                    press('Отмена')
                    closed = 'Подписка обновлена'
                print('Verified South002 selection across ports 443, 8443 and 443, rows 2, 4 and 2', flush=True)
                updated, reply = fixture['alias_response'](links, live_feed[1], renamed=renamed_refresh)
                refresh_provider(reply, closed=closed)
                matches = partial(matches, links=updated, alias_refresh=alias_refresh,
                                  renamed_refresh=renamed_refresh)
                selected, count = 2, len(updated)
                saved = json.loads(config.read_bytes())
                current, = saved['subscriptions']
                require(current['id'] == previous['id'], 'unexpected subscription replacement')
                require(len(saved['profiles']) == count, 'unexpected profile count after refresh')
                require(type(saved['selected']) is int, 'invalid selection after refresh')
                require(saved['selected'] == selected,
                        f"wrong selection after XHTTP refresh: index {saved['selected']}, expected {selected}")
                require(matches(config, url, approved=True), 'unexpected Auto, XHTTP settings or routing')
                require(lab['inventory'](True) and lab['idle'](), 'unexpected Geo or VPN state after refresh')
                press('Отмена')  # Dismiss the optional TCP check.
                if renamed_refresh:
                    server = 'SouthRenamed'
                    see(server)
                    print('Verified South002 renamed to SouthRenamed in row 3, 187 unique Auto transports',
                          flush=True)
                else:
                    see('SouthAlias')
                    see('South002')
                    print('Verified South002 moved from row 2 to 3, 188 profiles and 187 Auto transports', flush=True)
            press('Настройки подписки', timeout=35, closed='Подписка обновлена' if refresh_defaults else None)
            see('Ссылка подписки')
            print('Subscription settings opened on Home', flush=True)
            see('Приложения для этой подписки')
            press_titled_row(app, refresh, APPLICATIONS)
            press('Напрямую')
            press('Выбрать файл')
            pick_probe(app, refresh)
            see(PROBE)
            see(CONSENT)
            require(app_mode(config, 'provider') and not find(refresh(), 'Сохранить', True),
                    'direct policy ready before explicit consent')
            press(CONSENT)
            press('Сохранить')
            wait(app, 'save direct app', lambda: app_mode(config, 'direct'))
            require(matches(config, url, approved=True) and lab['idle'](),
                    'saving an app replaced the approved policy or connected VPN')
            print('Saved direct app via native GTK picker after consent', flush=True)
        with window(desktop, GLib, binary, diagnostic) as (app, refresh, see, press):
            see(server)
            require(matches(config, url, approved=True) and app_mode(config, 'direct')
                    and lab['idle'](), 'unexpected policy after second restart')
            if traffic:
                check_app_traffic(probe, 'direct', app, see, press, config, lab, selected=selected, server=server)
            press('Настройки подписки')
            press_titled_row(app, refresh, APPLICATIONS)
            see(PROBE)
            press('Выбранные')
            see('выбранные приложения идут через VPN, остальной TCP и UDP — напрямую.')
            see(CONSENT)
            require(app_mode(config, 'direct') and not find(refresh(), 'Сохранить', True),
                    'selected-only policy reused direct consent')
            press(CONSENT)
            press('Сохранить')
            wait(app, 'save selected-only app', lambda: app_mode(config, 'only'))
            require(matches(config, url, approved=True) and lab['idle'](),
                    'selected-only changed provider approval or connected VPN')
            print('Verified explicit consent for selected-only mode', flush=True)
            if traffic:
                check_app_traffic(probe, 'only', app, see, press, config, lab, selected=selected, server=server)
            press('Настройки подписки')
            press_titled_row(app, refresh, APPLICATIONS)
            see(PROBE)
            press('Обход')
            press('Сохранить')
            wait(app, 'return to provider rules', lambda: app_mode(config, 'provider'))
            require(matches(config, url, approved=True), 'reset lost the approved policy')
            print('Verified direct app after restart and restored provider policy', flush=True)
            if traffic:
                check_app_traffic(probe, 'provider', app, see, press, config, lab, selected=selected, server=server)
            prompt = f'Серверов к удалению · {count}'
            for confirm in (False, True):
                press('Настройки подписки', closed=prompt if confirm else 'Сохранить',
                      visible=server)
                press('Удалить подписку')
                see(prompt)
                press(CONFIRM if confirm else 'Отмена')
                if not confirm:
                    see(server)
                    require(matches(config, url, approved=True), 'cancel removed subscription')
            wait(app, 'delete subscription', lambda: stored(config, False))
            require(lab['inventory'](True) and lab['idle'](), 'unexpected state after deletion')
            print('Verified cancellation and single-action subscription removal, VPN off', flush=True)
            # /run is private. The packaged app must open its status dialog
            # even if TUN is available but the host's systemd is unreachable.
            require(not Path('/run/systemd/system').exists(), 'unexpected system manager')
            press('Настройки')
            press_titled_row(app, refresh, 'Служба Velum')
            see('Управление службой Linux')
            see('Ошибка проверки systemd')
            press('Закрыть')
            require(lab['idle'](), 'opening service settings changed VPN state')
            print('Verified Linux service settings without access to systemd', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', required=True, type=Path)
    parser.add_argument('--diagnostic', action='store_true', help='show allowlisted AT-SPI metadata')
    parser.add_argument('--subscription-catalog', type=Path,
                        help='exercise isolated HTTPS with a pinned local Geo snapshot')
    parser.add_argument('--subscription-jump', action='store_true',
                        help='with --subscription-catalog, verify Ctrl+J clears search and restores '
                             'South100 without selecting another server or connecting')
    parser.add_argument('--subscription-original-json', action='store_true',
                        help='serve Xray directly at the exact signed lab URL without a title header')
    parser.add_argument('--subscription-traffic', action='store_true',
                        help='connect from GTK and verify application routing inside private namespaces')
    parser.add_argument('--subscription-auto', action='store_true',
                        help='select the live member via the provider Auto button before testing traffic')
    refresh = parser.add_mutually_exclusive_group()
    refresh.add_argument('--subscription-renamed-refresh', action='store_true',
                         help='with --subscription-traffic, rename and move a unique Auto member, '
                              'make XHTTP defaults explicit and test traffic after restart')
    refresh.add_argument('--subscription-alias-refresh', action='store_true',
                         help='refresh full Xray with an alias and explicit XHTTP defaults before traffic')
    args = parser.parse_args()
    if args.subscription_alias_refresh or args.subscription_renamed_refresh:
        variant = 'alias' if args.subscription_alias_refresh else 'renamed'
        require(args.subscription_traffic and not args.subscription_auto and not args.subscription_original_json,
                variant + ' refresh requires the traffic lab without Auto probing or original JSON')
    require(not args.subscription_auto or args.subscription_traffic, 'Auto requires the traffic lab')
    require(not args.subscription_jump or args.subscription_catalog is not None,
            'server jump requires a subscription catalog')
    check_isolation()
    catalog = args.subscription_catalog
    require(not args.subscription_traffic or catalog is not None, 'traffic requires a subscription catalog')
    require(not args.subscription_original_json or catalog is not None, 'original JSON requires a subscription catalog')
    if catalog is not None:
        require(os.getpid() == 1, 'subscription test must be the namespace init')
        catalog = catalog.resolve(strict=True)
    binary = args.bundle / 'velum'
    require(binary.is_absolute() and binary.is_file() and os.access(binary, os.X_OK),
            'expected absolute path to unpacked bundle')
    env = private_env(os.environ)
    os.environ.clear()
    os.environ.update(env)
    os.umask(0o077)
    os.chdir(env['HOME'])
    with process('Xvfb', ':77', '-noreset', '-screen', '0', '1440x1024x24', '-nolisten', 'tcp') as x, \
            process('dbus-daemon', '--session', '--nofork',
                    '--address=' + env['DBUS_SESSION_BUS_ADDRESS']) as bus:
        wait(x, 'Xvfb', Path('/tmp/.X11-unix/X77').is_socket)
        wait(bus, 'D-Bus', (Path(env['XDG_RUNTIME_DIR']) / 'ui-bus').is_socket)
        with process(launcher_path(), '--launch-immediately') as launcher:
            subprocess.run(['gdbus', 'wait', '--session', '--timeout', '5', 'org.a11y.Bus'],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            require(launcher.poll() is None, 'AT-SPI launcher exited')
            import gi
            gi.require_version('Atspi', '2.0')
            from gi.repository import Atspi, GLib
            Atspi.init()
            try:
                if catalog is None:
                    exercise(Atspi.get_desktop(0), GLib, binary, args.diagnostic)
                else:
                    subscription(Atspi.get_desktop(0), GLib, binary, args.diagnostic, catalog,
                                 traffic=args.subscription_traffic, original_json=args.subscription_original_json,
                                 auto_probe=args.subscription_auto, alias_refresh=args.subscription_alias_refresh,
                                 renamed_refresh=args.subscription_renamed_refresh, jump=args.subscription_jump)
            finally:
                Atspi.exit()


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        import traceback
        print('Location:', traceback.extract_tb(error.__traceback__)[-1].lineno, file=sys.stderr)
        print('Desktop UI check failed:', error if isinstance(error, Failure)
              else type(error).__name__, file=sys.stderr)
        sys.exit(1)
