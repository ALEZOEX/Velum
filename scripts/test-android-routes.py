#!/usr/bin/env python3
"""Check routing on a fresh isolated AOSP 34 VelumLab, with port 19080 free.

Use the local namespaces and AVD layout of test-android-prepare-ci.py:
python3 -IB scripts/test-android-routes.py --disposable --apk app-debug.apk --ndk "$NDK"
Discard the AVD on any exit. No existing profile or external resolver is used.
"""
import argparse
import ipaddress
import json
from pathlib import Path
import runpy
import secrets
import signal
import struct
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
PREP = runpy.run_path(str(HERE / 'test-android-prepare-ci.py'))
LAB = PREP['LAB']
shell, require = LAB['shell'], LAB['require']
CLIENT = '/data/local/tmp/velum-routes-' + secrets.token_hex(12)
RULES = [
    {'type': 'domainExact', 'value': 'route.test', 'action': 'proxy'},
    {'type': 'domain', 'value': 'route.test', 'action': 'block'},
    {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
    {'type': 'cidr', 'value': '198.51.100.8/30', 'action': 'block'},
    {'type': 'cidr', 'value': '2001:db8::10/127', 'action': 'block'},
    {'type': 'port', 'value': '18081', 'action': 'block'},
]

# Keep errno and EOF separate from timeouts and adb failures. The client runs
# as the unprivileged shell UID. Only the Python driver chooses destinations.
SOURCE = r"""
#include <errno.h>
#include <netdb.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int rejected(int tcp) {
    if (!tcp || (errno != ECONNRESET && errno != ECONNREFUSED)) return 1;
    return puts("RESET") < 0;
}

int main(int argc, char **argv) {
    if (argc != 5) return 1;
    alarm(9);
    signal(SIGPIPE, SIG_IGN);
    int tcp = !strcmp(argv[1], "TCP");
    struct addrinfo hints = {.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV,
                             .ai_socktype = tcp ? SOCK_STREAM : SOCK_DGRAM};
    struct addrinfo *addr;
    unsigned char data[4096];
    size_t len = strtoul(argv[4], NULL, 10);
    if (!len || len > sizeof(data) || fread(data, 1, len, stdin) != len ||
        getaddrinfo(argv[2], argv[3], &hints, &addr)) return 1;
    int fd = socket(addr->ai_family, hints.ai_socktype, 0);
    if (fd < 0) return 1;
    if (connect(fd, addr->ai_addr, addr->ai_addrlen)) return rejected(tcp);
    ssize_t sent = send(fd, data, len, 0);
    if (sent < 0) return rejected(tcp);
    if ((size_t)sent != len) return 1;
    size_t total = 0;
    do {
        ssize_t n = recv(fd, data + total, sizeof(data) - total, 0);
        if (n < 0) return total ? 1 : rejected(tcp);
        if (!n) break;
        total += n;
        if (total == sizeof(data)) return 1;
    } while (tcp);
    if (tcp && !total) return puts("EOF") < 0;
    if (!total || puts("DATA") < 0) return 1;
    return fwrite(data, 1, total, stdout) != total;
}
"""


def exchange(protocol, address, port, data):
    return shell(f'{CLIENT} {protocol} {address} {port} {len(data)}', data=data, timeout=14)


def dns_query(name, kind):
    labels = b''.join(bytes([len(label)]) + label.encode('ascii') for label in name.split('.'))
    return (secrets.token_bytes(2) + struct.pack('!5H', 0x0100, 1, 0, 0, 0)
            + labels + b'\0' + struct.pack('!HH', kind, 1))


def check_dns(query, raw, address):
    require(raw.startswith(b'DATA\n') and len(raw) >= 5 + len(query), 'Missing DNS response')
    reply = raw[5:]
    flags, questions, answers, authority, extra = struct.unpack_from('!5H', reply, 2)
    require(reply[:2] == query[:2] and reply[12:len(query)] == query[12:]
            and flags & 0xfa0f == (0x8005 if address is None else 0x8000)
            and (questions, answers, authority, extra) == (1, int(address is not None), 0, 0),
            'Wrong DNS transaction, question, status or record counts')
    record = reply[len(query):]
    if address is None:
        require(not record, 'Unexpected data after DNS REFUSED')
        return
    owner = b'\xc0\x0c' if record.startswith(b'\xc0\x0c') else query[12:-4]
    packed = ipaddress.ip_address(address).packed
    require(record.startswith(owner + query[-4:])
            and record[len(owner)+8:] == struct.pack('!H', len(packed)) + packed,
            'Wrong DNS owner, type or address')


def witness(snapshot, keys, blocked, operation):
    before = snapshot()
    operation()
    delta = snapshot() - before
    require((not delta if blocked else len(delta) == 1 and set(delta) <= keys),
            'Unexpected peer counters for ' + str(sorted(keys)))


def traffic(snapshot, domains, rules):
    def dns(name, index):
        blocked = rules and name == 'sub.route.test'
        query = dns_query(name, (1, 28)[index])
        expected = None if blocked else domains[name][index]
        key = (('A', 'AAAA')[index], name)
        witness(snapshot, {key}, blocked, lambda: check_dns(
            query, exchange('UDP', '172.28.0.2', 53, query), expected))
        print('PASS DNS', *key, expected or 'REFUSED', flush=True)

    def echo(address, *, port=18080, host=None, protocol='TCP', deny=False):
        blocked = rules and deny
        nonce = secrets.token_hex(16)
        data = (f'GET /{nonce} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n'
                if host else nonce + '\n').encode()
        keys = {(protocol, address, port)}
        if host:
            keys.add((protocol, host, port))

        def probe():
            raw = exchange(protocol, address, port, data)
            require(raw in (b'RESET\n', b'EOF\n') if blocked else raw == b'DATA\n' + data,
                    f'Unexpected {protocol} result for {host or address} port {port}')

        witness(snapshot, keys, blocked, probe)
        print('PASS', protocol, address, port, host or '', 'block' if blocked else 'proxy', flush=True)

    for index, target in enumerate((LAB['IPV4'], LAB['IPV6'])):
        for name in ('route.test', 'sub.route.test', 'other.test'):
            dns(name, index)
        outside = domains['other.test'][index]
        echo(outside)
        echo(target, deny=True)
        # Exact proxy must beat both the suffix and the blocked IP range.
        # Subdomain must be rejected even on an otherwise reachable address.
        echo(target, host='route.test')
        echo(outside, host='sub.route.test', deny=True)
        echo(outside, port=18081, deny=True)
        # UDP proxy must win over the same CIDR that rejected TCP.
        echo(target, protocol='UDP')
        echo(outside)


def profile(rules):
    data = json.loads(LAB['profiles'](None)[0])
    data['profiles'] = data['profiles'][:1]
    data['settings'].update(routeMode='rules' if rules else 'global', rules=RULES if rules else [])
    return data


def connection():
    names = LAB['tunnels']()
    network = LAB['uplinks']().get('VPN')
    require(len(names) == 1 and network, 'Expected one active VPN')
    name = names[0].decode()
    return (network, name), LAB['counters']()[name]


def phase(snapshot, domains, rules):
    data = profile(rules)
    shell("run-as app.velum sh -c 'umask 077; mkdir -p no_backup && cat >no_backup/profiles.json'",
          data=json.dumps(data).encode())
    shell(PREP['START'])
    LAB['tap'](LAB['wait_ui']('Подключить VPN', 'VelumLab', timeout=90))
    if not rules:
        ui, confirm = PREP['system_ui'], PREP['confirm']
        confirm(ui('com.android.vpndialogs', 'Connection request', 'CANCEL',
                   resource='android:id/button1'), 'OK')
        confirm(ui('com.android.permissioncontroller', 'Allow Velum to send you notifications?',
                   resource=':id/permission_allow_button'), 'Allow')
    LAB['active']('VelumLab')
    session = json.loads(shell('run-as app.velum cat no_backup/vpn-session.json'))
    require(session['uri'] == data['profiles'][0]['uri'] and session['exclusions'] == []
            and all(session['settings'].get(k) == v for k, v in data['settings'].items()),
            'Unexpected active routing settings')
    identity, initial = connection()
    traffic(snapshot, domains, rules)
    current, final = connection()
    require(current == identity and all(a > b for a, b in zip(final, initial)),
            'VPN changed or TUN traffic did not advance in both directions')
    LAB['tap'](LAB['wait_ui']('Отключить VPN'))
    LAB['wait_ui']('VPN выключен', 'Подключить VPN')
    LAB['expect_tunnels'](0)
    shell('am force-stop --user 0 app.velum')


def run(args):
    require(args.disposable, 'Disposable AVD required')
    PREP['guard'](disposable_local=True)
    PREP['check_apk'](args.apk)
    peer = runpy.run_path(str(HERE / 'test-android-route-peer.py'))
    adb = LAB['adb']
    with tempfile.TemporaryDirectory() as tmp, peer['route_peer']() as snapshot:
        client = Path(tmp) / 'probe'
        clang = args.ndk / 'toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android34-clang'
        subprocess.run([clang, '-std=c17', '-O2', '-Werror', '-Wall', '-Wextra',
                        '-x', 'c', '-', '-o', client], input=SOURCE.encode(), check=True, timeout=60)
        result = adb('install', '-t', str(args.apk.resolve(strict=True)), timeout=120)
        require(b'Success' in result.splitlines()
                and shell('pm list packages -3 -u').splitlines() == [b'package:app.velum'],
                'Could not confirm fresh Velum installation')
        try:
            adb('push', str(client), CLIENT)
            shell(f'chmod 700 {CLIENT}')
            shell("input keyevent KEYCODE_WAKEUP && wm dismiss-keyguard")
            for rules in (False, True):
                phase(snapshot, peer['DOMAINS'], rules)
        finally:
            LAB['emulator']()
            try:
                shell(f"rm -f {CLIENT} {LAB['UI_FILE']}")
            finally:
                require(b'Success' in adb('uninstall', 'app.velum', timeout=45).splitlines(),
                        'Uninstall not confirmed')
    print('PASS Android route controls and policy', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--disposable', action='store_true', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--ndk', type=Path, required=True)
    signal.signal(signal.SIGTERM, LAB['interrupt'])
    try:
        run(parser.parse_args())
    except (LAB['Failure'], PREP['PEER']['Failure']) as error:
        raise SystemExit(str(error)) from None
