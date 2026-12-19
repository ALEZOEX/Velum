# Linux TUN endpoint changes

Before F10, Velum resolved the profile hostname once, then wrote a numeric
server address into sing-box or Xray and excluded that address from the TUN.
A controlled resolver with a one-second TTL reproduced the stale address on
the F2 daemon. Hysteria2, Reality/Vision and XHTTP all continued carrying
traffic through the old server after the answer changed. No core query for
the new address or change to kernel routing was observed in that experiment.

sing-box 1.12.12 skips its FQDN lookup for a numeric destination
([dialer source](https://github.com/SagerNet/sing-box/blob/v1.12.12/common/dialer/resolve.go)).
The Xray configuration likewise contains a numeric remote VLESS address,
independently of its TLS server name and the local SOCKS bridge
([system dialer](https://github.com/XTLS/Xray-core/blob/v26.10.31/transport/internet/system_dialer.go)).
The experiment used Velum-generated configurations.

## Connection lifecycle

A Linux TUN connection uses one numeric transport address and one uplink.
The daemon resolves both A and AAAA before replacing the connection.
It preserves the original TLS name and checks the selected interface.
Before stopping a live TUN, Velum checks the route to the proposed IP,
including on a reconnect to the same IP. It connects a UDP socket bound
to the selected uplink without sending a datagram and checks that the
kernel chose a source address on that link. A failed preflight leaves
the current TUN and its rules in place. The old peer can still be offline.

The supervisor also needs a path to the peer between removal of the old
rules and installation of the new endpoint exception. A successful bound
probe can hide a later denial. The current UID 0 rule reaches the old
peer through `main`, and another early lookup can reach a new on-link
address. For both IPv4 and IPv6, Velum compares the active supervisor's
journal with the kernel rule dump. It excludes only the exact recorded
rules for the candidate's address family from the policy check.

The check looks for a `main` lookup that applies to the destination and
UID 0. An earlier denial or a conflicting rule at the same priority
prevents replacement. A matching destination-specific lookup before a
denial can allow replacement. Lookups in tables with no matching route
do not establish or block a path. A `suppress_prefixlength 0` rule
can select a confirmed connected route while suppressing the default
route. The daemon checks the candidate's address family, so an IPv4
reconnect does not require the standard IPv6 lookup in `main`. F2 still
checks both families for resource conflicts after teardown, including
references to empty tables in reserved priorities.

When the current TUN disables application IPv6, its own policy can
make a new IPv6 peer appear unreachable. For
that error only, the daemon checks the existing IPv6 prohibition, the
uplink's source addresses and the route in `main` required by the new
transport rule. A route in an unrelated table cannot satisfy that rule.
The longest matching prefix wins, followed by the lowest metric. The
selected route must be unicast and name the physical interface.
In this case ambiguous routes, multipath, unsupported nexthop objects
and any foreign rule in the reserved range prevent replacement. Incomplete
route or rule dumps also prevent replacement in either family. These
conservative checks can refuse a working custom routing setup.

Before stopping a running core for a Linux TUN request, the daemon checks
the [guard](linux-guard.md) journal if present. An unfinished transaction,
an unsupported or damaged journal or a conflicting `suppress_ifgroup 0`
rule prevents replacement. The supervisor repeats the check when choosing
a new device group. The daemon neither finalizes pending transactions nor
changes nftables. An administrator can use the guard's `recover` command
to reconcile an interrupted operation.

Immediately before creating the replacement TUN, the supervisor checks
the bound kernel route and source address again, with the old rules removed.
It installs the journaled rules before starting sing-box. Xray starts after
the Linux supervisor reports readiness. A successful route check confirms
the local source selection. A handshake and data transfer test reachability.

While the connection runs, the daemon checks the interface and the route to
the pin. Domain profiles are queried again after the minimum relevant DNS
TTL, with a polling interval bounded between five seconds and five minutes.
A DNS error backs off to 10, 20, 40, then 60 seconds. An IP literal only needs
interface checks. The observer holds no network lease and cannot modify
the core, policy rules or journal.

If the pin disappears from the answer set or the uplink changes, the current
session stays in place. A new API status snapshot contains
`endpoint.needsReconnect`, a human-readable `error` and `endpoint.message`.
The endpoint object also exposes the pin, latest successful answer set,
interface, expiry and consecutive DNS error count. A DNS-only failure
preserves the last usable answer. The warning clears on recovery when the
pin and uplink are valid again. A running local core can outlive connectivity
to its server. Use a data-plane check for end-to-end reachability.

An explicit reconnect resolves again, advances to the next advertised
address when the same session has multiple candidates, and replaces the
pin through the F2 supervisor. Validation or DNS failure before teardown
keeps the previous session. A failure after teardown is reported, with
the supervisor performing exact journal-based cleanup. Replacement can
interrupt application traffic. TUN management alone does not block physical
traffic between sessions. The optional [Linux guard](linux-guard.md)
has a separate lifecycle and an IPv4 transport constraint. The daemon
limits reconnect attempts after a core crash. Manual disconnect supersedes
stale work.

## Why reconnect

| Approach | Operational trade-off |
| --- | --- |
| Edit live route exclusions when DNS changes | Both transports use immutable numeric configurations. Editing only routes leaves the old dialer active. Coordinating two cores and rolling back mid-update adds another failure path. |
| Observe the endpoint and replace the session on request | Reuses one F2 writer, bounded DNS and a full validation/cleanup cycle. A user may need to reconnect after a move. |
| Separate controller for automatic live handover | Needs acknowledgement from each transport, overlapping leases and a crash-safe commit across routing and core configuration. Useful if uninterrupted migration becomes a requirement. |

## Limits and verification

- The resolver reads local hosts entries and configured numeric nameservers
  with search domains and ndots. A system DNS stub can provide split DNS.
  Custom NSS plugins, mDNS and direct discovery of per-link resolvers are
  outside this resolver. If the only nameserver requires a failed transport,
  refresh can report a DNS error until that resolver becomes reachable. A
  systemd-resolved stub can have this dependency when its per-link DNS
  points into the existing TUN.
- The physical exception matches UID 0 and one exact address. Other root
  processes can also match it. F2 retains its assumptions about competing
  privileged writers and cannot guarantee an atomic handover against them.
- Transport changes are scoped to Linux TUN. Windows and proxy-only
  connections retain their platform resolver and do not run this observer.
- `scripts/test-linux-dynamic-endpoint.py` uses a private resolver, peer,
  mount and network namespaces, real cores, HTTP payloads and kernel route
  checks. With either address family, a denial at priority 30000 must
  leave the current TUN and HTTP path in place for the same address
  and a new on-link peer. Adding a matching lookup at priority 29999
  must allow reconnection without changing external rules. With
  `suppress_prefixlength 0`, the connected routes must still work
  even when the IPv4 test omits the standard IPv6 lookup in `main`.
  With application IPv6 disabled it tests a new AAAA reachable
  only via an unrelated table, a host prohibition over a connected subnet
  and default route, a denial at priority 30000 and a missing default
  lookup in `main`. The existing peer must still deliver HTTP.
  It refuses host root or a shared namespace. Use the same pinned
  binaries as [the F2 tests](linux-tun-ownership.md). Optional binary
  overrides are `VELUM_TEST_CORE` and `VELUM_TEST_DAEMON`.
- `scripts/linux-guard/test_guard.py` interrupts `allow-tun` after the
  kernel accepts the batch. Before recovery a rejected reconnect must
  preserve the original core, TUN index, policy, journal and HTTP traffic.
- [WireGuard TUN tests](wireguard.md) remove the prospective peer's
  address family from the uplink while the old peer is still working.
  They also remove the route to the current IPv6 peer, check that a failed
  reconnect keeps direct IPv4 blocked and restore the link with a new
  source address.
