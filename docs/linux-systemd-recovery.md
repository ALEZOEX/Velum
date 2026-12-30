# Disposable systemd installation and TUN recovery tests

The wrapper runs QEMU/KVM as an ordinary user with `-nic none`, a temporary
qcow2 overlay and a read-only NoCloud ISO. No TAP, bridge, host port forwarding
or shared host filesystem is configured. The installer, systemd operations,
signals and all network changes run inside the guest. The wrapper never invokes
sudo or falls back to the host if isolation fails.

## Run on a hosted builder

Select **Build** in GitHub Actions, choose the test branch and leave
`publish` unchecked. With `linux_vm=guarded`, two separate Ubuntu runners
verify the same packaged tarball and boot one guest each. The `guard` case
tests firewall recovery. The `resolved` case tests the resolver and forced
sockets described below. Select `split-diagnostic` for the separate, strict
unguarded lookup. Select `split-recovery` to test an explicit DNS suffix
under the guard. The `recovery-suite` includes the guard, resolved,
split-recovery and boot cases. The default `off` runs no guests. These modes do not
publish releases. Missing KVM access fails the selected job.

The [CI helper](../scripts/test-linux-archive-ci.sh) pins Debian image
`20261217-2695` by SHA-512. The runner grants only its own account access
to the KVM device. Each package for the guest is pinned in the VM wrapper.
The serial console stays on the disposable runner. CI prints a limited
set of DNS counters, stack locations and the test result.

## Run locally

Use an x86-64 Linux host with KVM access, `qemu-system-x86_64`, `qemu-img`,
`genisoimage`, Python 3 and the project build tools. From the repository root,
prepare a verified Debian 13 genericcloud amd64 image and static Linux binaries.
The example downloads the image and its SHA-512 checksum from the
[Debian cloud archive](https://cloud.debian.org/images/cloud/trixie/).
Verify a signed checksum file as well when available.

```sh
set -eu
work=$(mktemp -d)
image=debian-13-genericcloud-amd64.qcow2
url=https://cloud.debian.org/images/cloud/trixie/latest
(
  cd "$work"
  curl -fsSLO "$url/SHA512SUMS"
  curl -fsSLO "$url/$image"
  grep -F "  $image" SHA512SUMS | sha512sum --check -
)
CGO_ENABLED=0 make core daemon
make xray
python3 scripts/test-linux-systemd-vm.py \
  --image "$work/$image" \
  --core bin/sing-box --daemon bin/velumd --xray bin/xray \
  --log "$work/velum-systemd.log"
```

The wrapper uses the supplied image as the backing file without modifying it.
It removes the overlay and ISO on exit. The caller keeps the image, checksum
file and serial log in `$work`. If Xray is unavailable, omit `make xray` and
`--xray bin/xray`. That run switches between two VLESS Vision endpoints and
reports `"xray": false`.

## Packaged Polkit and reboot tests

The following commands require the same verified Debian guest image
(`IMAGE`), release archive (`PACKAGE`) and a private empty directory
(`WORK`). Supply a directory containing the pinned `pkexec.deb` in
`POLKIT` and the nftables packages described below in `NFT`.
The wrapper checks package hashes before boot. Run each command as an
ordinary user on a machine with KVM access.

```sh
python3 -IB scripts/test-linux-systemd-vm.py --image "$IMAGE" \
  --polkit-package "$PACKAGE" --polkit-debs "$POLKIT" --log "$WORK/polkit.serial"
python3 -IB scripts/test-linux-systemd-vm.py --image "$IMAGE" \
  --guard-package "$PACKAGE" --nft-debs "$NFT" --guard-polkit \
  --polkit-debs "$POLKIT" --log "$WORK/guard-polkit.serial"
python3 -IB scripts/test-linux-systemd-vm.py --image "$IMAGE" \
  --guard-package "$PACKAGE" --nft-debs "$NFT" --guard-reboot --log "$WORK/reboot.serial"
```

The text agent runs the Dart LinuxServiceController from the checkout
beside the unpacked GUI. Its test runner checks the actual command line
and lets pkexec inherit a guest PTY for authentication. It covers install,
stop, start, restart, reinstall and uninstall. A separate direct request
without an agent must be denied without changing the running service.
This does not exercise a graphical prompt or click Flutter buttons.

The `guard-polkit` case uses a separate action (`app.velum.guard.control`).
An inactive caller must receive a policy denial. The guest starts a local
logind session on seat0 via PAM. The compiled Dart controller submits the
plan to the installed helper. The test verifies two independent administrator
prompts for enabling and releasing the lock, without adding Polkit rules or
granting cached authorization. Between them it checks actual WireGuard
traffic and kills the service cgroup before reconnecting.

The reboot test requires two distinct guest boot IDs.
It distinguishes persistence after a killed daemon from loss of the filter
on a new boot. A foreign table must survive the reactivation attempt.

## What runs inside the guest

The fixture requires QEMU/KVM virtualization, an explicit disposable marker
and loopback as the sole initial interface. It creates a dummy uplink, foreign
IPv4/IPv6 rules and routes, and a private token for a new unprivileged user.
The read-only ISO contains the repository layout with the installer scripts,
Python module, Polkit policy, control helper and supplied binaries. All files
are root-owned on the ISO. Executable files retain their execute bits.

The guest runs the production installer, which generates the service unit,
installs the binaries and starts the daemon. The tests check the following
properties.

- The service starts enabled and disconnected, accepts the GUI token and
  reports systemd mode with TUN allowed. Installed paths have the expected
  permissions. The private system token matches the GUI token.
- A real TUN opens on connect. A reconnect recreates the interface with the
  same active profile. A second connect while running changes the active
  profile and endpoint. With Xray supplied, the second profile uses XHTTP
  Reality and the API reports `sing-box+xray`. Disconnect restores the original
  IPv4/IPv6 routes and policy rules.
- Restart through the installed control helper and reinstall through the
  installed `install-service.sh` each begin with an active TUN. Each produces
  a new systemd invocation with a disconnected daemon and clean network.
  Reinstall preserves the interface setting, unit and manifest without
  passing `--bin-dir`.
- Normal stop preserves the private runtime directory. A source-bound route
  lookup for UID 1000 cannot use the root-only direct path. Foreign IPv4/IPv6
  rules at the same priority and routes in the same table survive stop.
- SIGSTOP followed by SIGKILL of the whole cgroup prevents Go cleanup.
  A temporary override disables restart so that `ExecStopPost` must clean up
  without help from a replacement daemon. A second crash checks the default
  automatic restart and a fresh connection.
- Suppressing `ExecStopPost` for one crash leaves a recovery journal and stale
  rules. Corrupting the journal must block startup, reinstall and uninstall
  while preserving the original files and network state. After repair, a
  second `ExecStartPre` command checks that the production hook removes the
  journal before the main process can attempt recovery.
- Repeated connect/disconnect cycles restore the network after recovery.
  The installed uninstaller stops an active tunnel and removes the managed
  files and enable link while preserving the unprivileged user's token.

Between independent scenarios the fixture runs `systemctl reset-failed` for
`velum.service` before a manual start. This avoids accumulating unrelated
starts against systemd's rate limit. The limit stays enabled, and the fixture
leaves the automatic restart after SIGKILL entirely to systemd.

The wrapper requires one successful result marker and a zero guest exit code.
A missing marker, timeout, failed assertion or denied KVM access fails the test.
Serial getty is masked only in the guest so it cannot interrupt the serial
test output. Network wait-online can time out during boot because the VM has
no external interface.

The `--core` checks cover the authenticated daemon API, local process lifecycle and
kernel network state. The example endpoints have no remote VPN servers.
For actual traffic through local test servers use `make test-network` in its
separate network namespaces. This VM also leaves GUI interaction, interactive
Polkit authorization, desktop DNS and other operating systems untested.

## Packaged WireGuard, nftables and systemd

The separate `--guard-package` mode boots the same offline guest. Prepare a
trusted Linux package with the [desktop build procedure](packaging.md) and
verify its SHA-256. Use the same `work` and `image` variables as above.
Download the following amd64 files as an ordinary user. Do not install
these packages on the host.

```sh
set -eu
mkdir "$work/nft-debs"
while read -r name path; do
  curl -fsS --proto '=https' --max-filesize 2000000 \
    "https://deb.debian.org/debian/pool/main/$path" -o "$work/nft-debs/$name.deb"
done <<'PACKAGES'
libbsd0 libb/libbsd/libbsd0_0.12.2-2_amd64.deb
libedit2 libe/libedit/libedit2_3.1-20250104-1_amd64.deb
libjansson4 j/jansson/libjansson4_2.14-2+b3_amd64.deb
libmd0 libm/libmd/libmd0_1.1.0-2+b1_amd64.deb
libnftables1 n/nftables/libnftables1_1.1.3-1_amd64.deb
nftables n/nftables/nftables_1.1.3-1_amd64.deb
PACKAGES
python3 -I scripts/test-linux-systemd-vm.py --image "$work/$image" \
  --guard-package dist/velum-linux-x64.tar.gz --nft-debs "$work/nft-debs" \
  --log "$work/velum-guard.log"
```

The wrapper checks all six packages against SHA-256 values from the signed
Debian trixie index of 2026-11-21. If mirrors rotate the files, use a Debian
snapshot with matching hashes. Review new pins against signed metadata
before upgrading. The guest extracts the packages without running their
installer scripts or starting nftables.service.

The installed systemd service opens a real TUN. A second network namespace
in the VM hosts the WireGuard peer and answers only local test traffic.
The guest checks new HTTP and UDP payloads over both address families,
DNS A and AAAA interception, and explicit refusal of physical UDP sends
to the test origins and DNS port. It kills the entire service cgroup, waits
for an automatic restart, recovers the lock and switches to another peer IP.
The retired peer must lose its UDP exception. The managed case deliberately
makes the multihomed WireGuard peer reply from the retired address.
Guest-only counters on both sides of the lock must see the approved
handshake leave, a later send attempt to the retired IP and zero packets
to that IP after filtering. A timeout alone cannot pass this test. After
restoring the correct reply address, the guest reconnects with a fresh TUN
without a manual allow command and checks the new session after a second
crash. Uninstall must refuse while the lock is active, without
stopping the service or changing the recovery helper. The guest must be able
to uninstall after explicit unlock. The final physical probes,
foreign nftables table, routes and policy rules are compared with the
baseline. The guest does not test a reboot, desktop DNS integration or
persistence of ephemeral firewall objects across a reboot.

## Optional systemd-resolved and split DNS test

Add `--resolved-debs` to select a separate run. Keep the six pinned nftables
packages and the trusted Linux archive above. This run also requires the
amd64 `systemd-resolved` package matching the guest's `systemd` and
`libsystemd-shared` version, 257.13-1~deb13u1. The wrapper verifies the
additional SHA-256 pin against the bytes copied onto the read-only ISO.
Use the corresponding Debian snapshot if the mirror has rotated the file.
Never install these packages on the host.

```sh
set -eu
mkdir "$work/resolved-debs"
curl -fsS --proto '=https' --max-filesize 2000000 \
  https://deb.debian.org/debian/pool/main/s/systemd/systemd-resolved_257.13-1~deb13u1_amd64.deb \
  -o "$work/resolved-debs/systemd-resolved.deb"
python3 -I scripts/test-linux-systemd-vm.py --image "$work/$image" \
  --guard-package dist/velum-linux-x64.tar.gz --nft-debs "$work/nft-debs" \
  --resolved-debs "$work/resolved-debs" --log "$work/velum-resolved.log"
```

In the disposable guest the fixture extracts the package, creates the
service user with `systemd-sysusers`, reloads D-Bus policy and starts the
real resolver. It leaves `/etc/resolv.conf` alone. Each probe sends a new
random name directly to the UDP stub at `127.0.0.53:53`. The two record
types, A and AAAA, are checked independently. The peer records each
question and returns distinct answers on three listeners.

| Resolver path | Test address | Expected use |
|---|---|---|
| Global DNS | `198.18.0.2` | Ordinary names before connection and after unlock |
| Physical link DNS | `fd00:18::2` | Only `~corp.velum.example.org` before connection and after unlock |
| WireGuard | `10.77.0.1` mapped to peer loopback | Ordinary names with `~.` on `velum0` |

The first connection checks ordinary names without the guard. On the next
connection with the guard locked, the physical route-only domain still has
a more specific match than `~.`. A split query must either reach the
WireGuard responder or produce a proven refusal. A timeout alone fails.
For each family the guest looks up TCP and UDP routes for ports 53 and
853 using the actual resolver UID. Ordinary lookups must select `velum0`.
The guest checks the ordered lookup and unreachable rules in both families.
Port 8081 on the same link must remain routable. A forced uplink lookup
has its own verdict. Fewer than eight `ENETUNREACH` results give
`boundRouteCheck=FAIL`, even if the firewall independently stops every
packet. In particular Linux 6.12 can return an on-link IPv4 route when
the socket explicitly selects a physical device.

The guest then runs eight unprivileged socket probes as `systemd-resolve`.
Each uses `SO_BINDTODEVICE` and a distinct source port. An early
`ENETUNREACH` requires zero attempts at the nft output hook. An `EPERM`
requires one matching attempt before the guard and one traced drop.
No packet may pass the guard.
TCP may retransmit SYNs even when local policy discarded the first one.
For each UDP datagram or TCP SYN counted before the guard the guest
requires a matching kernel
[trace policy drop](https://github.com/torvalds/linux/blob/v6.12/net/netfilter/nf_tables_trace.c)
in `inet velum_guard output`, with the same interface, destination,
transport protocol and port pair. For UDP the length must also match the
probe. This distinguishes a guard drop from an unrelated filter returning
`EPERM`. Only verified TCP drops may explain a connect timeout.
Socket setup failure, any missing trace or a timeout alone fails the test.
For a split stub query refused before the hook, the guest also requires a
fresh stub request, proof of the specific route and socket failure and no
peer receipt. Otherwise the firewall attempt counter must increase.
The guest compares nftables counters before and after the guard,
and checks each fresh answer against the peer's receipt. A physical DNS
packet fails the run even if a tunnel answer also arrived.

The peer first drops UDP 51820 while the physical DNS servers remain
reachable. Then its veth goes down and the guest verifies loss of carrier.
Fresh queries must fail while outbound DNS attempts are visible on the TUN.
When carrier returns, fresh answers must arrive through the same TUN index
and service invocation. Killing the Velum cgroup must remove the tunnel's
resolver settings while the guard continues to block physical DNS. The
guest reconnects, disconnects, explicitly unlocks and repeats both physical
controls. It also checks the physical link's DNS settings and compares
routes and policy rules to the original snapshot.

A passing `resolved-package` result includes seven scenarios, eight proven
blocks (`boundSocketRefusals` plus `boundTCPTraceDrops`), a separate route
verdict with its count, and three packet counts. `wgDrops` must be positive,
`directDNS` must stay zero from
the first connect through the final disconnect, and `restoredDNS` must be
at least four after unlock. The separate `--guard-package` run still covers
uninstall, HTTP, UDP and endpoint changes.

The physical monitor covers TCP and UDP destination ports 53 and 853 on
the guest veth. DNS-over-HTTPS, nonstandard ports, libc/NSS selection,
NetworkManager, a resolver restart, multiple physical uplinks and an
unguarded physical split domain are outside the seven scenarios. The WireGuard
profile uses IPv4 for its endpoint and upstream DNS. AAAA checks the
answer content. IPv6 DNS transport is exercised by the physical split
control. The outage is short and keeps the original interface identity.

To test the more specific route-only domain **without** the guard, add
`--probe-unguarded-split` to the resolver command and choose a new log path.
This shorter diagnostic repeats the physical controls and the ordinary
WireGuard lookup, then queries both A and AAAA under `~corp.velum.example.org`.
It requires answers via WireGuard and fails on physical DNS egress. The
diagnostic has a separate `unguarded-split` result. A successful locked
run alone gives no assurance about this case.

Before either split question the diagnostic checks the resolver UID's
routes with read-only `RTM_GETROUTE` requests. For example, the line
`DNS split UDP/53 unbound velum0 bound ENETUNREACH bound UDP/8081 f2uplink`
would mean that forcing the uplink prevents the DNS lookup from using
the TUN, even though the same uplink can route to that server on port
8081. This checks kernel route selection. It cannot establish which
socket options the real resolver used. Only the locked scenario sends
device-bound test packets. The unguarded probe logs a stub `SERVFAIL`
separately from a receive `timeout` and continues to AAAA if A fails.
Either failure still fails the diagnostic. Physical egress during either
question takes precedence in the error report.

On the Debian 13.8 guest, four IPv4 combinations still selected the
physical interface. This agrees with Linux 6.12.122's
[IPv4 route output path](https://github.com/gregkh/linux/blob/v6.12.122/net/ipv4/route.c#L2631-L2661).
After a failed FIB lookup, an explicit output device outside a VRF can
produce an on-link route. Consequently an unreachable policy rule alone
cannot protect those sockets. Keep the route probe result separate from
the delivery counters and the OUTPUT trace. A locked test can pass with
`boundRouteCheck=FAIL` only if no physical delivery took place.

[Debian's systemd-resolved routing rules](https://manpages.debian.org/trixie/systemd-resolved/systemd-resolved.8.en.html#PROTOCOLS_AND_ROUTING)
explain why setting `DefaultRoute=yes` on `velum0` cannot solve this case.
The physical suffix has more matching labels than `~.`. Copying the
suffix to the TUN ties the two links, so resolved can query both in
parallel. A longer suffix would cover only part of the zone. No choice
of TUN routing domains alone makes the TUN the exclusive match for every
name in this zone while preserving the original physical settings.

### Resolver containment

Use the resolver command above with `--dns-containment-matrix` in a fresh
offline VM. The Build workflow also runs this as `dns-containment` inside
`recovery-suite`. The independent guard stays off. Each combination of
IPv4/IPv6 DNS server and route-only/search suffix needs a working physical
control before and after the session, fresh ordinary A and AAAA answers
via WireGuard, and zero physical deliveries during the session. Private
queries must reach the local stub and stay off both upstreams. The guest
checks the captured nonces again after disconnect to catch late retries.
It also verifies the lifetime of the owner table, foreign routes and the
other VPN's firewall table. The separate `--probe-unguarded-matrix`
diagnostic still requires a positive answer via WireGuard for those
private names. A blocked query fails that diagnostic by design.

The separate `--split-recovery` case uses the packaged
[`route-domain` command](linux-guard.md#домен-физической-сети-через-vpn).
Under a verified OUTPUT lock, the administrator can explicitly send
the route-only zone to the VPN resolver. The guest checks refusal of an
unrelated zone, a repeated command and refusal to unlock while the link
exists. Both ordinary and split questions require fresh A and AAAA
answers from the WireGuard peer. The test checks peer and carrier loss,
recovery on the same TUN, cgroup death, a new TUN and normal teardown.
After the previous TUN disappears the new one must start with only `~.`.
No physical resolver delivery is allowed before explicit unlock.
The daemon alone does not mirror domains. The IPv4 results below rule
out relying on the resolver UID routing rules alone for that experiment.

On 2026-12-20 a Debian 13.8 guest (kernel 6.12.122) with the resolver UID
rules passed both ordinary queries through WireGuard but **failed** this
diagnostic. The first split query reached the stub with no answer. Neither
the TUN counter nor the physical counter advanced. That observation proves
neither successful split resolution nor protection against all physical
DNS egress.

The stock Debian guest also runs `systemd-timesyncd`. In an initial run
its configured NTP pool name `2.debian.pool.ntp.org` appeared in A and AAAA
questions at the physical resolver while the first unguarded TUN was being
created. The physical counter advanced from four to six before the first
ordinary WireGuard query. This fails the test even though subsequent
queries took the tunnel. A resolver's forwarding UID alone cannot identify
the application that requested a lookup.

For a separate comparison add `--isolate-guest-time` to either resolver
command. The fixture checks that the guest time service was running and
stops it for the unguarded stage. The full scenario starts it again under
the lock before connecting. The shorter split diagnostic powers off after
the unguarded stage. This switch keeps the same traffic checks. The host
requires the matching `isolatedGuestTime` value in the guest report.
Success with that control does not establish leak-free startup with active
background applications. The ordinary run leaves the service untouched.

## Optional NetworkManager uplink change

Use the verified Debian image, Linux archive, nftables and resolved packages
above. The extra packages below supply NetworkManager 1.52.1, nmcli and the
runtime libraries missing from the image. The wrapper checks SHA-256 pins
from the same signed trixie index. Only the disposable guest extracts them.

```sh
set -eu
mkdir "$work/nm-debs"
while read -r name path; do
  curl -fsS --proto '=https' --max-filesize 2500000 \
    "https://deb.debian.org/debian/pool/main/$path" -o "$work/nm-debs/$name.deb"
done <<'PACKAGES'
network-manager n/network-manager/network-manager_1.52.1-1_amd64.deb
libcurl3t64-gnutls c/curl/libcurl3t64-gnutls_8.14.1-2+deb13u7_amd64.deb
libngtcp2-16 n/ngtcp2/libngtcp2-16_1.11.0-1+deb13u1_amd64.deb
libngtcp2-crypto-gnutls8 n/ngtcp2/libngtcp2-crypto-gnutls8_1.11.0-1+deb13u1_amd64.deb
libndp0 libn/libndp/libndp0_1.9-1+b1_amd64.deb
libnm0 n/network-manager/libnm0_1.52.1-1_amd64.deb
PACKAGES
python3 -I scripts/test-linux-systemd-vm.py --image "$work/$image" \
  --guard-package dist/velum-linux-x64.tar.gz --nft-debs "$work/nft-debs" \
  --resolved-debs "$work/resolved-debs" --network-manager-debs "$work/nm-debs" \
  --log "$work/velum-network-manager.log"
```

The `network-manager` run uses two static Ethernet profiles on separate
guest veth pairs. NetworkManager supplies DNS to systemd-resolved and leaves
`velum0` unmanaged. Each profile has IPv4 and IPv6 default routes and a
different IPv4 DNS server. Fresh A and AAAA queries to the resolved stub
must first get the primary server's answers and then the WireGuard peer's
answers with the guard enabled.

The first cycle changes the active primary device's IPv4 DNS server using
`nmcli device modify`. This models the resolver update from a lease renewal
without running DHCP. The fixture checks the new server in resolved, removal
of the old address, both default routes and the original TUN index. Fresh
A and AAAA questions must still receive the WireGuard peer's unique answers.

The second cycle reconnects WireGuard, deactivates the primary profile and
takes down its peer veth. After verifying carrier loss, the fixture activates
the backup profile and changes its DNS server in place. The service stays
pinned to the primary interface. Lookups must reach the TUN and fail both
before and after the backup DNS update.

In each cycle the guard must block physical DNS attempts after disconnect.
After explicit unlock, both answers and matching per-question receipts must
come from the newly selected server. The host requires all stages, zero
direct DNS packets while locked and at least two packets per cycle for each
of the tunnel, blocked and restored controls. Counters cover TCP and UDP
ports 53 and 853 across both uplinks. The guest also compares third-party
IPv4 and IPv6 rules and blackhole routes in table 2022 during each renewal
and after release. DHCP negotiation, Wi-Fi roaming, suspend, automatic VPN
migration and application resolver selection remain untested.

## Verification record

On 2026-12-20, two hosted guests tested the same archive from `fdb9af6`
on Debian image `20261217-2695`, kernel 6.12.122 and systemd 257.13.
All four [guard scenarios](https://github.com/ALEZOEX/Velum/actions/runs/50629743841/job/156229226007)
and seven [resolver scenarios](https://github.com/ALEZOEX/Velum/actions/runs/50629743841/job/156229225996)
passed with the stock time service. The route-only verdict was **FAIL (4/8)**.
All eight device-bound probes used the resolver UID and ports 53 and 853.

| Transport | Evidence in this run |
|---|---|
| IPv6 TCP and UDP | All four route lookups and sockets failed with `ENETUNREACH` before OUTPUT. |
| IPv4 UDP | Both lookups selected the uplink. Both sends returned `EPERM` with an attempt before the guard and no observed egress. |
| IPv4 TCP | Both lookups selected the uplink. Both connects timed out. The kernel traced a policy drop for all four SYNs including retransmissions. |

This run predates the UDP trace requirement. It did not establish which
chain dropped the UDP probes. No monitored DNS packets crossed the
physical output hook while locked.
The split name received no answer under the lock. After unlock all four
physical control queries succeeded. This does not resolve the separate
unguarded split-name failure described above.

### Earlier installation and TUN tests

The tested `debian-13-genericcloud-amd64.qcow2` matched Debian's SHA-512 entry.

```text
5edd7292735159fc16780bd3a4316e35a3efd1cfd0bf4f8696ebb59142c764d793a4b274bbae704c7cf63b8de8dc8bff03ac8ec2c4f6e1d5e7bd0d13607afb9b
```

On 2026-12-12, both runs passed all 14 scenarios on Debian 13.8 with
systemd 257.13-1~deb13u1 and kernel 6.12.121+deb13-cloud-amd64. One run used
Xray 26.10.31 and switched from Vision to XHTTP. The other omitted Xray and
switched between Vision endpoints. Each serial log contained one successful
result and `GUEST_EXIT:0`. The base image checksum still matched after both runs.
