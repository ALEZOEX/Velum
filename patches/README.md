# Pinned networking changes

## WireGuard UDP destinations

On Linux, Windows and Android the private build uses
[`wireguard-go v0.0.1-beta.7`](https://github.com/SagerNet/wireguard-go/blob/v0.0.1-beta.7/conn/bind_std.go).
The upstream `StdNetBind.Send` can reuse a four-byte IP slice for an IPv6
destination. Go's `copy` writes only four bytes before the slice grows.
The [address fix](../scripts/wireguard_compat.py) changes the order of
these two operations for both address families. It changes no packet
format or keys. The Go module checksum and source hash are pinned.
The shared Go module cache stays unchanged.

Run `python3 -IB scripts/build-desktop-core.py --target linux --test`
or use `--target windows` on Windows. The test uses a closed loopback
socket and a deterministic reused buffer. The isolated Linux traffic test
also checks the reply destinations on the dual-stack peer. A single
fixed-family client session may never exercise this path.
When updating the module, review the new Bind API first. Retire this
change only after both tests pass on the upstream implementation.

## DNS over UDP

In [sing-box v1.12.12](https://github.com/SagerNet/sing-box/blob/v1.12.12/dns/transport/udp.go),
concurrent DNS queries share a UDP socket. Cancelling one query can close
the socket and interrupt other pending queries. The Linux and Windows
builds apply the [DNS fix](../scripts/dns_transport_compat.py) to a private
copy of sing-box. Cancellation ends only the affected query. A network
reset or transport shutdown still closes the shared socket.

## Linux TUN descriptor

`sing-box-1.12.12-tun-fd.patch` exposes sing-tun's existing `FileDescriptor`
option through sing-box JSON. The daemon passes FD 3 only on Linux TUN starts.
No routing or cleanup code from sing-tun is used in this mode. The patch adds
one JSON field and forwards it; sing-tun itself remains unmodified.

This is necessary because stock 1.12.12 has no JSON FD option and setting
`auto_route=false` still installs/removes an IPv6 rule by priority. A core
built without the adapter rejects the configuration before any TUN is created;
there is deliberately no fallback to unsafe native routing.

Build from the pinned Go module with `make core` on Linux (Python 3 and patch
required). The script copies source to a temporary directory, applies with
`--fuzz=0`, and never edits the Go module cache. It checks the expected version
and Go module checksum. The original GPL license remains applicable; upstream
source and this patch are available to reproduce the binary. The Windows
target omits the FD adapter. Review FD ownership and cleanup again on every
dependency update before carrying forward the adapter.
