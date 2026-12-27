#!/usr/bin/env python3
"""Opt-in offline UI check for an unpacked Linux release.

Run python3 -IB scripts/test-linux-desktop-ui.py --bundle /absolute/bundle
inside a disposable unshare --map-root-user --mount --pid --fork --mount-proc
--net environment with private tmpfs /tmp and /run. Supply fresh HOME,
XDG_RUNTIME_DIR, VELUM_CONFIG_DIR and a synthetic VELUM_TOKEN_FILE on them.
The caller owns isolation and teardown. No desktop or bus is reused.
Requires Xvfb, GTK 3, dbus-daemon, AT-SPI and PyGObject.
"""
import argparse
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time

NAME = 'VelumOfflineUI'
URI = ('vless://11111111-2222-4333-8444-555555555555@192.0.2.1:443'
       '?type=tcp&security=tls&sni=ui.invalid#' + NAME)
ADD = 'Добавить'
PASTE = 'Вставить'
SAVE = 'Добавить сервер'
FIELD = 'Ссылка или WireGuard .conf'
PREVIEW = 'новых профилей — 1 из 1'
DETAILS = 'Параметры сервера'
INSPECTOR = 'Профиль JSON'
TABS = 'QR и Параметры'
DELETE = 'Удалить сервер'
PROMPT = 'Удалить сервер?'
CONFIRM = 'Продолжить'
LABELS = (ADD, SAVE, FIELD, PREVIEW, DETAILS, INSPECTOR, TABS, DELETE, PROMPT, CONFIRM, NAME,
          'Отмена', 'Закрыть импорт', PASTE, 'Серверы', 'Подключить', 'Мои серверы', 'VLESS', 'TCP', 'TLS',
          'Ожидание ссылки', 'Не удалось распознать данные')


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
                GDK_BACKEND='x11', LIBGL_ALWAYS_SOFTWARE='1', GTK_MODULES='atk-bridge',
                ATSPI_DBUS_IMPLEMENTATION='dbus-daemon',
                GSETTINGS_BACKEND='memory', DBUS_SESSION_BUS_ADDRESS='unix:path=' + str(bus),
                DBUS_SYSTEM_BUS_ADDRESS='unix:path=/run/no-system-bus')


@contextmanager
def process(*argv):
    with subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL) as child:
        try:
            yield child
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
    for node, name, actions in rows:
        known = [label for label in LABELS if label in name]
        safe = [a for a in actions if a in ('click', 'tap', 'activate', 'press')]
        print(node.get_role().value_nick, known, safe, len(actions), bool(name), flush=True)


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


def icon_action(rows, label):
    # Flutter Linux can omit IconButton tooltips. Bound the group between
    # the synthetic profile and the next named control, never by screen position.
    if label not in (DETAILS, DELETE):
        return None
    starts = [i for i, (_, name, _) in enumerate(rows)
              if (NAME in name and 'VLESS' in name if label == DETAILS else name == NAME)]
    if len(starts) != 1:
        return None
    icons = []
    for node, name, actions in rows[starts[0] + 1:]:
        if name:
            if label == DETAILS and name == ADD and len(icons) == 1:
                return icons[0]
            # Inspector header contains favorite, delete and close in that order.
            if label == DELETE and TABS in name and len(icons) == 3 and find(rows, INSPECTOR):
                return icons[1]
            return None
        if actions:
            if node.get_role().value_nick != 'button' or 'tap' not in actions:
                return None
            icons.append((node, actions.index('tap')))
    return None


def isolated_clipboard():
    import gi
    gi.require_version('Gtk', '3.0')
    gi.require_version('Gdk', '3.0')
    from gi.repository import Gdk, Gtk
    return Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)


def exercise(desktop, GLib, binary, diagnostic):
    config = Path(os.environ['VELUM_CONFIG_DIR']) / 'profiles.json'
    for reopening in (False, True):
        with process(binary) as app:
            rows = []

            def refresh():
                nonlocal rows
                while GLib.MainContext.default().iteration(False):
                    pass
                try:
                    rows = snapshot(desktop, app.pid)
                except GLib.Error:
                    rows = []
                return rows

            def see(label):
                return wait(app, label, lambda: find(refresh(), label))

            def press(label):
                node, index = wait(app, label, lambda: find(refresh(), label, True)
                                   or icon_action(rows, label))
                require(node.do_action(index), 'failed action ' + label)

            try:
                if not reopening:
                    see(ADD)
                    if diagnostic:
                        diagnose(rows)
                    press(ADD)
                    see(FIELD)
                    if diagnostic:
                        diagnose(rows)
                    # Flutter may acknowledge EditableText without running its input formatter.
                    # GTK serves the synthetic clipboard via refresh() on this private X server.
                    clipboard = isolated_clipboard()
                    clipboard.set_text(URI, -1)
                    try:
                        press(PASTE)
                        see(PREVIEW)
                    finally:
                        clipboard.clear()
                    press(SAVE)
                    wait(app, 'profile save', lambda: stored(config, True))
                    see(NAME)
                    print('Imported one local profile', flush=True)
                else:
                    see(NAME)
                    if diagnostic:
                        diagnose(rows)
                    press(DETAILS)
                    see(INSPECTOR)
                    if diagnostic:
                        diagnose(rows)
                    press(DELETE)
                    see(PROMPT)
                    see(NAME)
                    press(CONFIRM)
                    wait(app, 'profile deletion', lambda: stored(config, False))
                    wait(app, 'empty home', lambda: find(refresh(), SAVE)
                         and not find(rows, NAME))
                    print('Reopened and removed the profile', flush=True)
            except Exception:
                if diagnostic:
                    diagnose(rows)
                raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', required=True, type=Path)
    parser.add_argument('--diagnostic', action='store_true', help='show allowlisted AT-SPI metadata')
    args = parser.parse_args()
    check_isolation()
    binary = args.bundle / 'velum'
    require(binary.is_absolute() and binary.is_file() and os.access(binary, os.X_OK),
            'expected absolute path to unpacked bundle')
    env = private_env(os.environ)
    os.environ.clear()
    os.environ.update(env)
    os.umask(0o077)
    os.chdir(env['HOME'])
    with process('Xvfb', ':77', '-screen', '0', '1440x1024x24', '-nolisten', 'tcp') as x, \
            process('dbus-daemon', '--session', '--nofork',
                    '--address=' + env['DBUS_SESSION_BUS_ADDRESS']) as bus:
        wait(x, 'Xvfb', Path('/tmp/.X11-unix/X77').is_socket)
        wait(bus, 'D-Bus', (Path(env['XDG_RUNTIME_DIR']) / 'ui-bus').is_socket)
        with process('/usr/lib/at-spi-bus-launcher', '--launch-immediately') as launcher:
            subprocess.run(['gdbus', 'wait', '--session', '--timeout', '5', 'org.a11y.Bus'],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            require(launcher.poll() is None, 'AT-SPI launcher exited')
            import gi
            gi.require_version('Atspi', '2.0')
            from gi.repository import Atspi, GLib
            Atspi.init()
            try:
                exercise(Atspi.get_desktop(0), GLib, binary, args.diagnostic)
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
