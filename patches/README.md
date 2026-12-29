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

## WireGuard TCP after a Linux core restart

A newly created userspace TCP stack can choose a client port that the
peer still associates with the previous connection to the same address.
The [Linux patch](sing-box-1.12.12-wireguard-tcp.patch) changes only the
inner TCP open in the pinned sing-box stack. If the handshake is still
pending after 3.5 seconds, it allows one new ephemeral port. The old
endpoint holds its reservation until the second bind completes, then
closes before the second connect. Both attempts use the original context,
destination, peer and interface. A refusal, cancellation or explicit
source port prevents this fallback. Callers get at most one stream.

Run the Linux command above to exercise the [in-memory link test](../scripts/testdata/wireguard_stack_tcp_test.go).
It drops SYNs by source port and checks what reaches a real gVisor listener.
When updating sing-box, test these cases without the patch first. See the
[isolated Linux traffic checks](../docs/wireguard.md#смена-адреса-и-потеря-связи)
for the outer address and transport changes.

## DNS over UDP

In [sing-box v1.12.12](https://github.com/SagerNet/sing-box/blob/v1.12.12/dns/transport/udp.go),
concurrent DNS queries share a UDP socket. Cancelling one query can close
the socket and interrupt other pending queries. Linux, Windows and Android
apply the [DNS fix](../scripts/dns_transport_compat.py) to a verified private
copy of sing-box. A timeout retires the socket only when no other request
is using it. Each socket has a single receive buffer for all EDNS sizes.
Network reset closes the socket and cancels pending dials. A dial that
finishes after reset cannot take over the next network's DNS connection.

The desktop `--test` command above and `scripts/build-android-core.sh --test`
exercise cancellation, EDNS growth, restart and delayed dials. In a disposable
Linux lab, `python3 -IB scripts/test-linux-network.py --dns-overlap`
holds the second reply until the first request has expired on the same
Hysteria2 path. Retest against the unmodified dependency before retiring
this overlay on an upgrade.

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

## Linux process routing

The [pinned Linux searcher](https://github.com/SagerNet/sing-box/blob/v1.12.12/common/process/searcher_linux_shared.go)
reads the first socket in a dump filtered by source port. A process using
the same port to reach another server can therefore take precedence.
The [Linux-only patch](sing-box-1.12.12-linux-process.patch) selects the
[socket lookup](socket_owner_linux.go) in Velum's private build. TCP requests
the exact local and remote addresses and ports. UDP checks an entire port
dump because an unconnected socket can serve several destinations. A truncated
reply or competing owners cannot supply an executable path. The process walk
skips unrelated PIDs that exited and rechecks the descriptor after reading
the executable.

The two address families share a 50 ms budget for blocking reads. Read a
queued reply first without blocking. A CPU quota can delay the reader even
when the kernel has already replied. After that budget only immediately
available data can complete the dump, for at most 100 ms more. A cancelled
context, incomplete dump or older snapshot still means unknown. This does
not make the check atomic with socket reuse. See the [Linux socket diagnostic interface](https://man7.org/linux/man-pages/man7/sock_diag.7.html)
and the kernel's [TCP](https://github.com/torvalds/linux/blob/v6.12/net/ipv4/inet_diag.c)
and [UDP](https://github.com/torvalds/linux/blob/v6.12/net/ipv4/udp_diag.c) handlers.

[The Linux pre-match patch](sing-box-1.12.12-linux-prematch.patch) omits a
discarded process lookup only for a TUN with no legacy inbound options
and an unconditional sniff as its first rule. The actual TCP route still
looks up the process and UDP uses the packet's captured owner. Verify
conditional sniff, early reject, FakeIP and DNS metadata handling on every
core upgrade.

Use the Linux desktop `--test` command for socket reply fixtures. Run
`scripts/test-linux-network.py` in the isolated CI VM to exercise two
different programs sharing a source port. Recheck both before retiring this
patch. The Android and Windows builds do not apply it. Socket lookup cannot
authenticate an executable, especially if a process shares descriptors,
changes its name or exits during inspection.

## Linux TUN UDP session ownership

The Linux desktop build also verifies and privately replaces
[sing v0.7.13](https://github.com/SagerNet/sing/blob/v0.7.13/common/udpnat2/service.go).
The [cache patch](sing-0.7.13-udp-lease.patch) enables ownership checks only
when the [TUN handler](sing-box-1.12.12-udp-lease.patch) supplies a lookup.
For Velum this happens with process rules. The unguarded path keeps its
source-only grouping. The Android and packaged Windows builds omit both
patches. The [Windows owner lab](../docs/windows-owner-lab.md) can opt into
the same cache checks with `--windows-owner-lab --windows-udp-lease`.
Its [separate lookup](udp_lease_windows.go) compares the owner PID and
process creation time across two table reads. These identify a process
instance, not a particular socket. The lab uses no Linux FD adapter.
The desktop packager rejects the experiment even if a lab binary is renamed.

The separate Windows release candidate uses `--windows-process-owner-v2`
and the stock sing-tun module. Only this build combines the
`velum_process_owner_v2` tag and `./velum-win-owner2` replacement. The
packager checks complete Go module records for consistency, then checks the
pair within a record. The daemon checks the tag and compiled dependency
before reporting `windowsTunOwnerVersion` 2. None of these checks establish
the identity of the installer or replace a packet test. The default Windows
package still uses the original core, so process rules in TUN are unavailable.

Guarded entries distinguish destinations. This can increase cache pressure
and create separate outbound mappings for a socket talking to several peers.
The [Linux lookup](udp_lease_linux.go) records the descriptor and executable
used to classify a new session. The route and validator share that result.
A hit requires a unique socket in a fresh diagnostic query and matching
descriptor and executable links in procfs. This costs a query per datagram
(two families for IPv4). The cache and a replacement route consume the
same socket observation. The process walk is only needed on a miss.
In a systemd installation, the core delegates procfs lookups to
[the desktop user's socket-activated helper](../docs/adr/0010-linux-process-routing.md).
The build copies the shared client and packet format from
`daemon/processowner` into the pinned core. The replacement suffix
`udp2-owner1` identifies this version. Standalone lookup still reads procfs
locally. Both paths reject executable paths marked as deleted.

Recorded owners are also checked before writing replies. Two failed socket
lookups do not identify a destination for a reply, so it is dropped. A session
without a resolved executable cannot serve another outbound packet. Existing
unknown-owner and DNS rules still govern its first packet. An idle entry for
a different destination may remain cached until use, expiry or eviction.

These checks address sequential reuse and overlapping binds visible in the
socket dump. They cannot establish who sent
a packet queued before a close, distinguish processes sharing an open file,
or detect every competing socket added after a successful lookup. A check
can race a socket change. Test the same tuple with two executables in the
isolated Linux network lab with `--udp-share`. Include an unchanged source
with multiple peers.
Run the Linux desktop core test command above for cache and descriptor tests.
On upgrade, review both upstream cache lifetime operations and the path from
the TUN handler to route matching before carrying these patches forward.
