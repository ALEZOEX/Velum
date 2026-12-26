#!/usr/bin/env python3
"""Check overlapping DNS exchanges on the signed APK in a fresh English AOSP 34 VelumLab.

Use the private loopback-only namespaces of test-android-signed-vpn.py with
port 19080 free. Supply trusted APKs and discard the AVD on any exit.
python3 -IB scripts/test-android-signed-dns-overlap.py --disposable
--previous alpha5.apk --apk candidate.apk --ndk "$NDK" [--preview [2]]
"""
from contextlib import contextmanager
from pathlib import Path
import runpy
import select
import socket
import subprocess
import threading
import time
import zipfile
import zlib


VPN = runpy.run_path(str(Path(__file__).with_name('test-android-signed-vpn.py')))
SIGNED, LAB, UPGRADE = VPN['SIGNED'], VPN['LAB'], VPN['UPGRADE']
ROUTES, PREP, PEER = VPN['ROUTES'], VPN['PREP'], VPN['PEER']
require, shell = VPN['require'], VPN['shell']
peer = PEER['peer']
A, B = 'route.test', 'other.test'
DEADLINE = 10  # sing-box 1.12.12 DNSTimeout

# Two connected UDP sockets keep the guest flows separate. A must remain
# unanswered for 11s. A socket error or an early B answer is not a timeout.
SOURCE = r"""
#include <arpa/inet.h>
#include <poll.h>
#include <stdio.h>
#include <sys/socket.h>
#include <unistd.h>

int main(void) {
    alarm(17);
    struct sockaddr_in dst = {.sin_family = AF_INET, .sin_port = htons(53)};
    if (inet_pton(AF_INET, "172.28.0.2", &dst.sin_addr) != 1) return 1;
    struct pollfd fds[2];
    unsigned char data[4096];
    for (int i = 0; i < 2; i++) {
        int fd = socket(AF_INET, SOCK_DGRAM, 0);
        if (fd < 0 || connect(fd, (struct sockaddr *)&dst, sizeof(dst))) return 1;
        fds[i] = (struct pollfd){.fd = fd, .events = POLLIN};
        int n = getchar();
        if (n <= 0 || fread(data, 1, n, stdin) != (size_t)n || send(fd, data, n, 0) != n)
            return 1;
        if (poll(fds, i + 1, i == 0 ? 5000 : 6000) != 0) return 1;
    }
    if (poll(fds, 2, 4000) != 1 || fds[1].revents != POLLIN) return 1;
    ssize_t n = recv(fds[1].fd, data, sizeof(data), 0);
    if (n <= 0 || n == (ssize_t)sizeof(data) || puts("DATA") < 0) return 1;
    return fwrite(data, 1, n, stdout) != (size_t)n;
}
"""


class Witness:
    def __init__(self):
        self.lock = threading.Lock()
        self.requests = []
        self.sent = None

    def receive(self, association, source, packet, now):
        if not packet.startswith(peer.DNS_HEADER):
            return None
        query = packet[len(peer.DNS_HEADER):]
        result = PEER['dns_reply'](query)
        if not result:
            return None
        (kind, name), reply = result
        if kind != 'A' or name not in (A, B):
            return None
        with self.lock:
            self.requests.append((name, association, source, query[:2], now))
            if len(self.requests) == 2 and name == B:
                # The guest also waits 11s. Allow for scheduling between the
                # two poll calls before releasing B on the original relay.
                return self.requests[0][-1] + DEADLINE + 1.5, peer.DNS_HEADER + reply
        return None

    def check(self):
        with self.lock:
            require([r[0] for r in self.requests] == [A, B], 'Missing, reordered or retried DNS queries')
            (_, first, src_a, id_a, start), (_, second, src_b, id_b, later) = self.requests
            require(first is second and src_a == src_b and id_a != id_b,
                    'Expected two DNS IDs on one SOCKS UDP association')
            require(0 < later - start < DEADLINE, 'B did not overlap A')
            require(self.sent is not None and start + DEADLINE < self.sent < later + DEADLINE,
                    'B was not answered between the two DNS deadlines')


class Resolver(PEER['RoutePeer']):
    def associate(self):
        witness = self.server.witness
        with socket.socket(type=socket.SOCK_DGRAM) as relay:
            relay.bind((peer.HOST, 0))
            self.reply(0, peer.EMULATOR_ALIAS, relay.getsockname()[1])
            sender = pending = None
            while not self.server.stopping.is_set():
                ready, _, _ = select.select([self.connection, relay], [], [], 0.1)
                if self.connection in ready or not peer.isolated():
                    return
                if relay in ready:
                    packet, source = relay.recvfrom(65535)
                    if source[0] != peer.HOST or sender not in (None, source):
                        continue
                    sender = source
                    pending = witness.receive(self, source, packet, time.monotonic()) or pending
                if pending and time.monotonic() >= pending[0]:
                    with witness.lock:
                        relay.sendto(pending[1], sender)
                        witness.sent = time.monotonic()
                    pending = None


@contextmanager
def resolver():
    with PEER['RouteServer']() as server:
        server.RequestHandlerClass = Resolver
        server.witness = Witness()
        thread = threading.Thread(target=server.serve_forever, args=(0.1,))
        thread.start()
        try:
            yield server.witness
        finally:
            server.stopping.set()
            server.shutdown()
            thread.join()


def traffic(witness):
    a, b = (ROUTES['dns_query'](name, 1) for name in (A, B))
    data = bytes([len(a)]) + a + bytes([len(b)]) + b
    try:
        raw = shell(ROUTES['CLIENT'], data=data, timeout=22)
    except LAB['Failure'] as error:
        witness.check()
        raise LAB['Failure']('Guest DNS probe failed despite SOCKS reply B') from error
    witness.check()
    ROUTES['check_dns'](b, raw, PEER['DOMAINS'][B][0])


def run(args):
    code = VPN['run_probe'](args, source=SOURCE, peer_factory=resolver, traffic=traffic)
    print(f'PASS signed versionCode={code} SOCKS5 shared UDP DNS, B answered after A timeout, disconnected',
          flush=True)


if __name__ == '__main__':
    parser = SIGNED['SIGNED']['signed_parser'](__doc__)
    parser.add_argument('--ndk', type=Path, required=True)
    try:
        run(parser.parse_args())
    except (LAB['Failure'], SIGNED['LAB']['Failure'], ROUTES['LAB']['Failure'],
            PREP['PEER']['Failure'], PREP['PEER']['LAB']['Failure']) as error:
        parser.exit(1, f'FAIL {error}\n')
    except (OSError, EOFError, ValueError, TypeError, KeyError, RuntimeError,
            subprocess.SubprocessError, zipfile.BadZipFile, zlib.error) as error:
        parser.exit(1, f'FAIL {type(error).__name__}. Check lab, NDK and APK inputs.\n')
