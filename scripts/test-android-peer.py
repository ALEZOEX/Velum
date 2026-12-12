#!/usr/bin/env python3
"""Local-only SOCKS5 fixture for the Android emulator in a private Linux netns."""
import argparse
import http.client
import ipaddress
import os
import re
import secrets
import select
import socket
import socketserver
import struct
import sys
import threading

HOST = '127.0.0.1'
EMULATOR_ALIAS = '10.0.2.2'
SOCKS = (HOST, 19080)
HTTP_PORT = 18080
DOMAIN = 'velum.test'
IPV4, IPV6 = '198.51.100.10', '2001:db8::10'
RECORDS = {1: ipaddress.ip_address(IPV4).packed, 28: ipaddress.ip_address(IPV6).packed}
QNAME = b'\x05velum\x04test\x00'
# SOCKS5 UDP header, no fragmentation, only 192.0.2.53:53.
DNS_HEADER = b'\x00\x00\x00\x01' + socket.inet_aton('192.0.2.53') + struct.pack('!H', 53)


def isolated():
    # NET_NS_INIT_INO from Linux uapi/linux/nsfs.h. Reading /proc/1/ns/net
    # requires privileges that an unprivileged user namespace does not have.
    return (sys.platform == 'linux' and os.stat('/proc/self/ns/net').st_ino != 0xEFFFFFF9
            and [name for _, name in socket.if_nameindex()] == ['lo'])


def dns_reply(packet):
    if not packet.startswith(DNS_HEADER):
        return None
    data = packet[len(DNS_HEADER):]
    end = 12 + len(QNAME)
    if len(data) < end + 4 or data[12:end].lower() != QNAME:
        return None
    ident, flags, questions, answers, authority, _ = struct.unpack_from('!6H', data)
    kind, qclass = struct.unpack_from('!HH', data, end)
    if flags & 0xf800 or (questions, answers, authority, qclass) != (1, 0, 0, 1) or kind not in RECORDS:
        return None
    address = RECORDS[kind]
    # Echo the question including its case. Do not copy optional EDNS records.
    header = struct.pack('!6H', ident, 0x8480 | (flags & 0x0100), 1, 1, 0, 0)
    answer = struct.pack('!HHHIH', 0xc00c, kind, 1, 30, len(address)) + address
    print(f'DNS {DOMAIN} {"A" if kind == 1 else "AAAA"}', flush=True)
    return DNS_HEADER + header + data[12:end + 4] + answer


def take(stream, count):
    data = stream.read(count)
    if len(data) != count:
        raise EOFError
    return data


class Peer(socketserver.StreamRequestHandler):
    timeout = 10

    def reply(self, status, host=HOST, port=0):
        self.wfile.write(bytes([5, status, 0, 1]) + socket.inet_aton(host) + struct.pack('!H', port))

    def handle(self):
        try:
            if self.client_address[0] != HOST or not isolated():
                return
            version, count = take(self.rfile, 2)
            if version != 5 or 0 not in take(self.rfile, count):
                self.wfile.write(b'\x05\xff')
                return
            self.wfile.write(b'\x05\x00')
            version, command, reserved, kind = take(self.rfile, 4)
            if version != 5 or reserved:
                return
            if kind in (1, 4):
                host = str(ipaddress.ip_address(take(self.rfile, 4 if kind == 1 else 16)))
            elif kind == 3:
                size = take(self.rfile, 1)[0]
                host = take(self.rfile, size).decode('ascii').lower().removesuffix('.')
            else:
                self.reply(8)
                return
            port = int.from_bytes(take(self.rfile, 2), 'big')
            if command == 1 and host in (IPV4, IPV6, DOMAIN) and port == HTTP_PORT:
                self.reply(0)
                self.http(host)
            elif command == 3 and ((host in ('0.0.0.0', '::', HOST, '::1') and port == 0)
                                   or (host == '192.0.2.53' and port == 53)):
                self.associate()
            else:
                self.reply(2)
        except (EOFError, OSError, UnicodeError):
            return

    def http(self, host):
        request = self.rfile.readline(2048)
        if not request.startswith(b'GET /') or not request.endswith(b'\r\n'):
            return
        remaining = 16384
        while remaining:
            header = self.rfile.readline(remaining)
            if header == b'\r\n':
                body = self.server.nonce
                self.wfile.write(b'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n'
                                 b'Connection: close\r\nCache-Control: no-store\r\n'
                                 + f'Content-Length: {len(body)}\r\n\r\n'.encode() + body)
                print(f'HTTP {host}:{HTTP_PORT}', flush=True)
                return
            if not header:
                return
            remaining -= len(header)

    def associate(self):
        # The guest reaches the host loopback through 10.0.2.2. sing-box
        # dials BND.ADDR literally, so advertising 127.0.0.1 would hit Android.
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as relay:
            relay.bind((HOST, 0))
            self.reply(0, EMULATOR_ALIAS, relay.getsockname()[1])
            sender = None
            while True:
                ready, _, _ = select.select([self.connection, relay], [], [], 120)
                if self.connection in ready or relay not in ready or not isolated():
                    return
                packet, source = relay.recvfrom(4096)
                if source[0] != HOST or (sender is not None and sender != source):
                    continue
                reply = dns_reply(packet)
                if reply is not None:
                    sender = source
                    relay.sendto(reply, source)


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True


def check(ok, description):
    if not ok:
        raise RuntimeError(description)


def negotiate(connection, command, target, port, expected=0):
    with connection.makefile('rb') as stream:
        connection.sendall(b'\x05\x01\x00')
        check(take(stream, 2) == b'\x05\x00', 'SOCKS negotiation failed')
        connection.sendall(bytes([5, command, 0]) + target + struct.pack('!H', port))
        reply = take(stream, 10)
        check(reply[:4] == bytes([5, expected, 0, 1]), 'Unexpected SOCKS reply')
        return socket.inet_ntoa(reply[4:8]), int.from_bytes(reply[8:], 'big')


def self_test(nonce):
    targets = [b'\x01' + RECORDS[1], b'\x04' + RECORDS[28], b'\x03\x0avelum.test']
    for target in targets:
        with socket.create_connection(SOCKS, timeout=3) as connection:
            negotiate(connection, 1, target, HTTP_PORT)
            connection.sendall(b'GET / HTTP/1.1\r\nHost: velum.test:18080\r\n\r\n')
            with http.client.HTTPResponse(connection) as response:
                response.begin()
                check(response.status == 200 and response.read() == nonce, 'Unexpected HTTP body')
    for target, port in [(b'\x01\x7f\x00\x00\x01', HTTP_PORT), (targets[0], 80)]:
        with socket.create_connection(SOCKS, timeout=3) as connection:
            negotiate(connection, 1, target, port, expected=2)
    with socket.create_connection(SOCKS, timeout=3) as control, socket.socket(type=socket.SOCK_DGRAM) as udp:
        host, port = negotiate(control, 3, b'\x01' + bytes(4), 0)
        check(host == EMULATOR_ALIAS and port != 0, 'Wrong emulator relay')
        udp.connect((HOST, port))  # Emulate the alias without ever dialing 10.0.2.2.
        udp.settimeout(3)
        for kind, address in RECORDS.items():
            question = QNAME + struct.pack('!HH', kind, 1)
            extra = struct.pack('!BHHIH', 0, 41, 1232, 0, 0) if kind == 28 else b''
            packet = DNS_HEADER + struct.pack('!6H', kind, 0x0100, 1, 0, 0, bool(extra)) + question + extra
            udp.send(packet)
            data = udp.recv(512)
            check(data.startswith(DNS_HEADER + struct.pack('!6H', kind, 0x8580, 1, 1, 0, 0) + question)
                  and data.endswith(address), 'Unexpected DNS reply')
        udp.settimeout(0.25)
        udp.send(packet.replace(b'velum', b'other'))
        udp.send(packet[:9] + b'\x36' + packet[10:])
        check(not select.select([udp], [], [], 0.3)[0], 'Unexpected response for a forbidden target')
    print('PASS: HTTP IPv4, IPv6, domain, DNS A/AAAA and destination refusal')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--nonce', default=secrets.token_hex(16))
    parser.add_argument('--self-test', action='store_true')
    args = parser.parse_args()
    if not isolated():
        parser.error('A private Linux network namespace containing only lo is required')
    if not re.fullmatch(r'[A-Za-z0-9._-]{1,128}', args.nonce):
        parser.error('Use 1 to 128 ASCII letters, digits, dots, underscores or hyphens')
    with Server(SOCKS, Peer) as server:
        server.nonce = args.nonce.encode('ascii')
        if args.self_test:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                self_test(server.nonce)
            finally:
                server.shutdown()
                thread.join()
        else:
            print(f'READY socks5://{HOST}:{SOCKS[1]} nonce={args.nonce}', flush=True)
            server.serve_forever()


if __name__ == '__main__':
    main()
