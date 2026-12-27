#!/usr/bin/env python3
"""Exercise F9 on an unpacked Linux release, without a panel or VPN daemon.

Run python3 -IB scripts/test-linux-desktop-tray.py --bundle /absolute/bundle
with the same disposable namespaces, private mounts, fresh environment and
synthetic token as test-linux-desktop-ui.py. Requires Xvfb, libX11, gdbus,
dbus-daemon and PyGObject. The caller owns namespace setup and teardown.
"""
import argparse
from contextlib import closing, ExitStack
import ctypes as C
import importlib.util
import os
from pathlib import Path
import sys
import time

# Load the sibling by absolute path so -I need not add scripts to sys.path.
spec = importlib.util.spec_from_file_location(
    'desktop_ui', Path(__file__).resolve().with_name('test-linux-desktop-ui.py'))
ui = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ui)
require = ui.require
WATCHER = 'org.kde.StatusNotifierWatcher'
ITEM = 'org.kde.StatusNotifierItem'
BUS = 'org.freedesktop.DBus'
XML = f"""<node><interface name="{WATCHER}">
  <method name="RegisterStatusNotifierItem"><arg type="s" direction="in"/></method>
  <property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
  <property name="RegisteredStatusNotifierItems" type="as" access="read"/>
  <property name="ProtocolVersion" type="i" access="read"/>
  <signal name="StatusNotifierItemRegistered"><arg type="s"/></signal>
</interface></node>"""


def registration(pid, sender, service, lookup):
    # A path registration uses the sender's unique name. Velum checks for
    # the PID-qualified service in the list, so verify its actual owner too.
    require(lookup('GetConnectionUnixProcessID', sender) == pid, 'foreign SNI sender')
    if service.startswith('/'):
        names = [name for name in lookup('ListNames')
                 if name.startswith(f'{ITEM}-{pid}-') and lookup('GetNameOwner', name) == sender]
        require(len(names) == 1, 'missing or ambiguous SNI owner')
        name, path = names[0], service
    else:
        name, path = service, '/StatusNotifierItem'
    require(name.startswith(f'{ITEM}-{pid}-') and
            lookup('GetConnectionUnixProcessID', name) == pid, 'foreign SNI owner')
    return name, path


class Panel:
    """One combined watcher and host. Each appearance owns a new connection."""
    def __init__(self, Gio, GLib):
        self.variant = GLib.Variant
        self.app = None
        self.item = None
        self.reads = 0
        self.failed = False
        flags = Gio.DBusConnectionFlags
        self.conn = Gio.DBusConnection.new_for_address_sync(
            os.environ['DBUS_SESSION_BUS_ADDRESS'],
            flags.AUTHENTICATION_CLIENT | flags.MESSAGE_BUS_CONNECTION, None, None)
        self.info = Gio.DBusNodeInfo.new_for_xml(XML)
        try:
            self.obj = self.conn.register_object('/StatusNotifierWatcher',
                self.info.interfaces[0], self.register, self.get, None)
            for name in (f'org.kde.StatusNotifierHost-{os.getpid()}-1', WATCHER):
                require(self.call(BUS, '/org/freedesktop/DBus', BUS, 'RequestName',
                                  '(su)', (name, 4)) == 1, 'D-Bus name unavailable')
        except Exception:
            self.conn.close_sync(None)
            raise

    def close(self):
        self.conn.unregister_object(self.obj)
        self.conn.close_sync(None)

    def call(self, name, path, interface, method, signature, args):
        return self.conn.call_sync(name, path, interface, method, self.variant(signature, args),
                                   None, 0, 1500, None).unpack()[0]

    def lookup(self, method, *args):
        return self.call(BUS, '/org/freedesktop/DBus', BUS, method,
                         '(s)' if args else '()', args)

    def register(self, connection, sender, path, interface, method, params, invocation):
        try:
            require(method == 'RegisterStatusNotifierItem', 'unexpected SNI request')
            self.item = registration(self.app.pid, sender, params.unpack()[0], self.lookup)
            invocation.return_value(None)
            connection.emit_signal(None, path, interface, 'StatusNotifierItemRegistered',
                                   self.variant('(s)', (''.join(self.item),)))
        except Exception:
            self.failed = True
            invocation.return_dbus_error('org.freedesktop.DBus.Error.Failed', 'SNI registration')

    def get(self, connection, sender, path, interface, prop):
        if prop == 'IsStatusNotifierHostRegistered':
            return self.variant('b', True)
        if prop == 'RegisteredStatusNotifierItems':
            self.reads += 1
            return self.variant('as', [''.join(self.item)] if self.item else [])
        return self.variant('i', 0)

    def verify_item(self):
        require(self.item, 'no SNI registration')
        name, path = self.item
        owner = self.lookup('GetNameOwner', name)
        require(self.lookup('GetConnectionUnixProcessID', owner) == self.app.pid,
                'SNI owner changed')
        status = self.call(owner, path, BUS + '.Properties', 'Get', '(ss)', (ITEM, 'Status'))
        require(status in ('Active', 'NeedsAttention'), 'SNI item inactive')


# Xlib ABI. XEvent reserves 24 native longs, including on LP64.
Window = C.c_ulong
Display = C.c_void_p
Int = C.c_int


class Message(C.Structure):
    _fields_ = [('type', Int), ('serial', C.c_ulong), ('send_event', Int),
                ('display', Display), ('window', Window), ('message_type', Window),
                ('format', Int), ('data', C.c_long * 5)]


class Event(C.Union):
    _fields_ = [('client', Message), ('pad', C.c_long * 24)]


class Attributes(C.Structure):
    _fields_ = [('geometry', Int * 6), ('visual', C.c_void_p), ('root', Window),
                ('attributes', Int * 4), ('planes', C.c_ulong), ('pixel', C.c_ulong),
                ('save_under', Int), ('colormap', Window), ('map_installed', Int),
                ('map_state', Int), ('masks', C.c_long * 3), ('override_redirect', Int),
                ('screen', C.c_void_p)]


class XServer:
    def __init__(self):
        lib = C.CDLL('libX11.so.6')
        pointer = C.POINTER
        for name, result, *args in (
            ('XOpenDisplay', Display, C.c_char_p),
            ('XCloseDisplay', Int, Display),
            ('XDefaultRootWindow', Window, Display),
            ('XInternAtom', Window, Display, C.c_char_p, Int),
            ('XQueryTree', Int, Display, Window, pointer(Window), pointer(Window),
             pointer(pointer(Window)), pointer(C.c_uint)),
            ('XGetWindowProperty', Int, Display, Window, Window, C.c_long, C.c_long, Int,
             Window, pointer(Window), pointer(Int), pointer(C.c_ulong), pointer(C.c_ulong),
             pointer(C.c_void_p)),
            ('XGetWindowAttributes', Int, Display, Window, pointer(Attributes)),
            ('XSendEvent', Int, Display, Window, Int, C.c_long, pointer(Event)),
            ('XFlush', Int, Display),
            ('XFree', Int, C.c_void_p),
        ):
            fn = getattr(lib, name)
            fn.restype, fn.argtypes = result, args
        self.lib = lib
        self.display = lib.XOpenDisplay(b':77')
        require(self.display, 'cannot open private display')

    def close(self):
        self.lib.XCloseDisplay(self.display)

    def atom(self, name):
        return self.lib.XInternAtom(self.display, name, False)

    def property(self, window, name, kind, bits):
        actual, fmt, count, left = Window(), Int(), C.c_ulong(), C.c_ulong()
        data = C.c_void_p()
        result = self.lib.XGetWindowProperty(
            self.display, window, self.atom(name), 0, 64, False, kind,
            C.byref(actual), C.byref(fmt), C.byref(count), C.byref(left), C.byref(data))
        try:
            if result or actual.value != kind or fmt.value != bits or left.value or not data.value:
                return None
            if bits == 8:
                return C.string_at(data, count.value)
            return C.cast(data, C.POINTER(C.c_ulong))[:count.value]
        finally:
            if data.value:
                self.lib.XFree(data)

    def own(self, window, pid):
        return (self.property(window, b'_NET_WM_PID', self.atom(b'CARDINAL'), 32) == [pid]
                and self.property(window, b'_NET_WM_NAME', self.atom(b'UTF8_STRING'), 8) == b'Velum')

    def find(self, pid):
        root, parent, children, count = Window(), Window(), C.POINTER(Window)(), C.c_uint()
        require(self.lib.XQueryTree(self.display, self.lib.XDefaultRootWindow(self.display),
                C.byref(root), C.byref(parent), C.byref(children), C.byref(count)), 'XQueryTree')
        try:
            matches = [children[i] for i in range(count.value) if self.own(children[i], pid)]
            require(len(matches) <= 1, 'ambiguous Velum window')
            return matches[0] if matches else None
        finally:
            if children:
                self.lib.XFree(children)

    def mapped(self, window, pid):
        require(self.own(window, pid), 'lost Velum window')
        attrs = Attributes()
        require(self.lib.XGetWindowAttributes(self.display, window, C.byref(attrs)),
                'window attributes unavailable')
        require(attrs.map_state in (0, 2), 'unexpected X11 map state')
        return attrs.map_state == 2

    def delete(self, window, pid):
        require(self.mapped(window, pid), 'cannot close hidden window')
        delete = self.atom(b'WM_DELETE_WINDOW')
        require(delete in (self.property(window, b'WM_PROTOCOLS', self.atom(b'ATOM'), 32) or []),
                'WM_DELETE_WINDOW unavailable')
        event = Event()
        event.client.type = 33  # ClientMessage
        event.client.window = window
        event.client.message_type = self.atom(b'WM_PROTOCOLS')
        event.client.format = 32
        event.client.data[0] = delete
        require(self.lib.XSendEvent(self.display, window, False, 0, C.byref(event)),
                'WM_DELETE_WINDOW failed')
        self.lib.XFlush(self.display)


def exercise(launch, x, context, make_panel):
    def until(label, predicate):
        end = time.monotonic() + 15
        while time.monotonic() < end:
            require(app.poll() is None, 'Velum exited during ' + label)
            for _ in range(64):
                if not context.iteration(False):
                    break
            result = predicate()
            if result:
                return result
            time.sleep(.02)
        raise ui.Failure('timeout during ' + label)

    def visible():
        return x.mapped(window, app.pid)

    with ExitStack() as children:
        for cycle in (1, 2):
            with closing(make_panel()) as panel:
                if cycle == 1:
                    app = children.enter_context(launch())
                panel.app = app
                if cycle == 1:
                    window = until('Velum window', lambda: x.find(app.pid))
                    until('initial mapping', visible)
                    until('initial SNI registration', lambda: panel.item)
                    panel.verify_item()
                x.delete(window, app.pid)
                until('hide to tray', lambda: not visible())
                # Wait through the immediate recheck and at least one timer poll.
                baseline = panel.reads

                def polled():
                    require(not panel.failed and not visible(), 'lost tray while host present')
                    return panel.reads >= baseline + 2

                until('hidden tray polling', polled)
                panel.verify_item()
                require(not visible(), 'premature window recovery')
            until('automatic recovery after host loss', visible)
            print(f'Cycle {cycle}: active SNI, hidden window, restored after host loss', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', required=True, type=Path)
    args = parser.parse_args()
    ui.check_isolation()
    binary = args.bundle / 'velum'
    require(binary.is_absolute() and binary.is_file() and os.access(binary, os.X_OK),
            'expected absolute path to unpacked bundle')
    env = ui.private_env(os.environ)
    env.pop('GTK_MODULES')
    env['NO_AT_BRIDGE'] = '1'
    os.environ.clear()
    os.environ.update(env)
    os.umask(0o077)
    os.chdir(env['HOME'])
    with ui.process('Xvfb', ':77', '-screen', '0', '1440x1024x24', '-nolisten', 'tcp') as xvfb, \
            ui.process('dbus-daemon', '--session', '--nofork',
                       '--address=' + env['DBUS_SESSION_BUS_ADDRESS']) as bus:
        ui.wait(xvfb, 'Xvfb', Path('/tmp/.X11-unix/X77').is_socket)
        ui.wait(bus, 'D-Bus', (Path(env['XDG_RUNTIME_DIR']) / 'ui-bus').is_socket)
        from gi.repository import Gio, GLib
        with closing(XServer()) as x:
            exercise(lambda: ui.process(binary), x, GLib.MainContext.default(),
                     lambda: Panel(Gio, GLib))
            require(xvfb.poll() is None and bus.poll() is None, 'private session exited')


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        import traceback
        print('Location:', traceback.extract_tb(error.__traceback__)[-1].lineno, file=sys.stderr)
        print('Desktop tray check failed:', error if isinstance(error, ui.Failure)
              else type(error).__name__, file=sys.stderr)
        sys.exit(1)
