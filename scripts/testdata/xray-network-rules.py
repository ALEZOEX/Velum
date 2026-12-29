"""Check the pinned Xray's network matching with actual TCP and UDP echoes.

Loaded by test-linux-network.py before creating the first external interface.
Two loopback source addresses distinguish a match from a routing fallthrough.
"""
import json
import secrets
import socket
import struct
import subprocess


HOST = '127.0.0.1'
MATCH, MISS = '127.0.0.2', '127.0.0.3'
SOCKS = (HOST, 19380)


def _address(target):
    return b'\x01' + socket.inet_aton(target[0]) + struct.pack('!H', target[1])


def _read(stream, length):
    data = stream.read(length)
    if len(data) != length:
        raise EOFError('Short Xray SOCKS response')
    return data


def _exchange(udp):
    kind = socket.SOCK_DGRAM if udp else socket.SOCK_STREAM
    with socket.socket(socket.AF_INET, kind) as echo, socket.create_connection(SOCKS, 4) as control, \
            control.makefile('rb') as reply:
        echo.bind((HOST, 0))
        echo.settimeout(4)
        if not udp:
            echo.listen()
        control.sendall(b'\x05\x01\x00')
        assert _read(reply, 2) == b'\x05\x00'
        request = b'\x03' if udp else b'\x01'
        target = ('0.0.0.0', 0) if udp else echo.getsockname()
        control.sendall(b'\x05' + request + b'\x00' + _address(target))
        ack = _read(reply, 10)
        assert ack[:4] == b'\x05\x00\x00\x01'
        nonce = secrets.token_bytes(32)
        if udp:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
                sender.bind((HOST, 0))
                sender.settimeout(4)
                packet = b'\0\0\0' + _address(echo.getsockname()) + nonce
                sender.sendto(packet, (HOST, struct.unpack('!H', ack[-2:])[0]))
                data, peer = echo.recvfrom(1024)
                assert data == nonce
                echo.sendto(data, peer)
                assert sender.recv(1024) == packet
        else:
            control.sendall(nonce)
            conn, peer = echo.accept()
            with conn, conn.makefile('rb') as received:
                conn.settimeout(4)
                data = _read(received, len(nonce))
                assert data == nonce
                conn.sendall(data)
                assert _read(reply, len(data)) == nonce
        return peer[0]


def _rule(network, label=None):
    item = {'type': 'field', 'network': network, 'outboundTag': 'match'}
    if label:
        item['ruleTag'] = label
    return item


def check(lab, folder):
    lab.require_isolation(is_peer=False)
    if socket.if_nameindex() != [(1, 'lo')]:
        raise RuntimeError('Xray network rule checks require loopback only')
    settings = {'finalRules': [{'action': 'allow', 'ip': ['127.0.0.1/32']}, {'action': 'block'}]}
    cfg = {
        'inbounds': [{'protocol': 'socks', 'settings': {'udp': True, 'ip': HOST},
                      'listen': HOST, 'port': SOCKS[1]}],
        'outbounds': [{'tag': tag, 'protocol': 'freedom', 'sendThrough': ip, 'settings': settings}
                      for tag, ip in [('miss', MISS), ('match', MATCH)]],
    }
    config = folder / 'rule-match.json'

    def ready():
        with socket.create_connection(SOCKS, timeout=.5):
            return True

    cases = (
        ([_rule(['TCP', 'udp'])], (MATCH, MATCH)),
        ([_rule('tcp,udp', 'default')], (MATCH, MATCH)),
        ([_rule(['UDP'], 'u'), _rule('Tcp', 't')], (MATCH, MATCH)),
        ([_rule('tcp', 't'), _rule('udp', 'u')], (MATCH, MATCH)),
        ([_rule('tcp')], (MATCH, MISS)),
        ([_rule(['tcp,udp'])], (MISS, MISS)),
        ([_rule('tcp, udp')], (MATCH, MISS)),
        ([_rule('tcp', 't'), dict(_rule('udp', 'u'), port='1')], (MATCH, MISS)),
    )
    def verify(routing, expected):
        cfg['routing'] = {'domainStrategy': 'AsIs', **routing}
        config.write_text(json.dumps(cfg))
        with (folder / 'rule-match.log').open('a') as log:
            core = subprocess.Popen([lab.XRAY, 'run', '-c', config], stdout=log, stderr=log)
            try:
                lab.wait_for(ready, core)
                actual = _exchange(False), _exchange(True)
                assert actual == expected, (routing, actual, expected)
                assert core.poll() is None
            finally:
                lab.stop(core)
    for rules, expected in cases:
        verify({'rules': rules}, expected)
    print('PASS pinned Xray network rules, 16 verified TCP/UDP paths', flush=True)

    # Each selector finds at most one outbound. Empty selections use the
    # default 'miss' outbound without requiring a health observatory.
    for selector, expected in (
        ('absent,mat', MATCH),
        (['absent,mat'], MISS),
        (['absent', 'mat'], MATCH),
        ('absent,Mat', MISS),
        ('absent, mat', MISS),
    ):
        verify({
            'balancers': [{'tag': 'group', 'selector': selector}],
            'rules': [{'type': 'field', 'network': 'tcp,udp', 'balancerTag': 'group'}],
        }, (expected, expected))

    for ip, expected in (
        ('127.0.0.1/32', MATCH),
        ('127.0.0.2/32', MISS),
        ('127.0.0.2/32,127.0.0.1/32', MATCH),
    ):
        verify({'rules': [dict(_rule('tcp,udp'), ip=ip)]}, (expected, expected))
    print('PASS pinned Xray selectors and string IPs, 16 verified TCP/UDP paths', flush=True)
