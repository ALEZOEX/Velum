"""Narrow fix for SagerNet's pooled UDP address across an IP-family change."""
import hashlib
from pathlib import Path

MODULE = 'github.com/sagernet/wireguard-go'
VERSION = 'v0.0.1-beta.7'
CHECKSUM = 'h1:ltgBwYHfr+9Wz1eG59NiWnHrYEkDKHG7otNZvu85DXI='
SOURCE = 'conn/bind_std.go'
SOURCE_HASH = 'ff8f77ff941ad370f6a8471f0fefab157b1a3126d7a271f8817d2d356f0d0d7e'


def patch_wireguard(module: Path):
    """Operate only on the caller's verified private copy, never GOMODCACHE."""
    target = module / SOURCE
    data = target.read_bytes()
    if hashlib.sha256(data).hexdigest() != SOURCE_HASH:
        raise SystemExit('Review WireGuard address reuse against the pinned source')
    # A previous IPv4 send leaves len(IP) == 4. Every byte must be
    # overwritten before the next datagram, even on a reused worker.
    for size in (16, 4):
        copy = f'\t\tcopy(ua.IP, as{size}[:])\n'.encode()
        resize = f'\t\tua.IP = ua.IP[:{size}]\n'.encode()
        if data.count(copy + resize) != 1:
            raise SystemExit('Unexpected WireGuard UDP address copy')
        data = data.replace(copy + resize, resize + copy)
    target.write_bytes(data)
