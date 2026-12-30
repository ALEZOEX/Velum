#!/usr/bin/env python3
"""Exercise the actual desktop daemon and Linux TUN in two private network namespaces."""

import argparse
import base64
import contextlib
import errno
import hashlib
import http.client
import http.server
import json
import os
import runpy
import secrets
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

src = Path(__file__).resolve().parents[1]
lab = runpy.run_path(str(src / "scripts/test-linux-network.py"))
OUTAGE_SECONDS = 190
RECEIPTS = Path("/run/wg-origin.receipts")


def timeout_for(long_outage, cycles):
    return 180 + (cycles - 1) * 90 + (OUTAGE_SECONDS + 45 if long_outage else 0)


# All physical routes must stay behind the policy with either outer family.
OUTSIDE = (
    "198.19.0.2", "fd00:19::2",  # Host routes via the physical peer
    "198.18.0.3", "fd00:18::3",  # Directly connected subnet
    "198.19.0.3", "fd00:19::3",  # Reachable only through the default route
)


def origin():
    lab["require_isolation"](is_peer=True)

    class IPv6Server(http.server.ThreadingHTTPServer):
        address_family = socket.AF_INET6

    with contextlib.ExitStack() as stack:
        # Listener pairs on the physical test network and behind the peer.
        for host in ("::1", "127.0.0.1", *OUTSIDE):
            server_type = IPv6Server if ":" in host else http.server.ThreadingHTTPServer
            server = stack.enter_context(server_type((host, 8080), lab["Origin"]))
            server.receipts = RECEIPTS
            threading.Thread(target=server.serve_forever, daemon=True).start()
        threading.Event().wait()


def prepare_guard(run):
    lab["require_isolation"](is_peer=False)
    # Verify the device number of the visible /run and the owning mount
    # namespace, even on systems that also mount the host /run on tmpfs.
    guard_dir = src / "scripts/linux-guard"
    run(
        sys.executable, "-I", "-B", "-c",
        "import sys; sys.path.insert(0,sys.argv[1]); import guard; guard.receipt_file()",
        str(guard_dir),
    )
    script = Path("/run/velum_guard.py")
    with script.open("xb") as file:
        file.write((guard_dir / "velum_guard.py").read_bytes())
    script.chmod(0o600)

    def guard(*args):
        return json.loads(run(sys.executable, "-I", "-S", str(script), *args))

    return guard


def check_direct_dns_blocked():
    for family, host in [(socket.AF_INET, "198.18.0.3"), (socket.AF_INET6, "fd00:18::3")]:
        with socket.socket(family, socket.SOCK_DGRAM) as probe:
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, b"lab0\0")
            try:
                probe.sendto(b"blocked", (host, 53))
            except PermissionError:
                continue
            raise AssertionError(("direct UDP/53 accepted", host))


def peer_issue(family, packets):
    # The previous family may still send packets. Only count handshake-sized
    # packets on the requested path, without claiming they were authenticated.
    if packets["wrongDestination"]:
        return "unexpected UDP destination"
    if packets["wrongRequestPath"]:
        return "unexpected UDP request path"
    if not packets[f"from{family}"]:
        return "no UDP request reached peer"
    if not packets[f"init{family}"]:
        return "no initiation-sized request reached peer"
    if not packets[f"to{family}"]:
        return "no UDP reply to client"
    if not packets[f"reply{family}"]:
        return "no response-sized reply from expected peer address"
    return None


def path_rules(is_peer):
    # No verdicts, logging or packet capture. The peer's userspace WireGuard
    # endpoint opens a separate TCP connection to the loopback HTTP origin.
    rules = {}
    uplink = "lab1" if is_peer else "lab0"
    for family, proto, target, origin in (
        (4, "ip", "10.77.0.1", "127.0.0.1"),
        (6, "ip6", "fd20::1", "::1"),
    ):
        for reply, port, size, label in (
            (False, "dport", 156, "init"),
            (True, "sport", 100, "reply"),
        ):
            hook = "output" if reply == is_peer else "input"
            interface = "oifname" if hook == "output" else "iifname"
            udp = f'{interface} "{uplink}" meta nfproto ipv{family} udp {port} 51820'
            rules[f"udp{family}{hook}"] = hook, udp
            rules[f"{label}{family}"] = hook, f"{udp} udp length {size}"
            # Include the handover source, but exclude truncated IPv6 replies.
            client = "198.18.0.1" if family == 4 else "{ fd00:18::1, fd00:18::4 }"
            server = "198.18.0.2" if family == 4 else "fd00:18::2"
            src_ip, dst_ip = (server, client) if reply else (client, server)
            pair = f"{proto} saddr {src_ip} {proto} daddr {dst_ip}"
            rules[f"matched{family}{hook}"] = hook, f"{udp} {pair}"

            hook = "output" if is_peer or not reply else "input"
            interface = "oifname" if hook == "output" else "iifname"
            address = "saddr" if reply else "daddr"
            local = origin if is_peer else target
            device = "lo" if is_peer else "velum0"
            tcp = f'{interface} "{device}" {proto} {address} {local} tcp {port} 8080'
            flags = f"{tcp} tcp flags & (syn | ack | rst)"
            if reply:
                rules[f"synAck{family}"] = hook, f"{flags} == (syn | ack)"
                rules[f"reset{family}"] = hook, f"{tcp} tcp flags & rst == rst"
            else:
                rules[f"syn{family}"] = hook, f"{flags} == syn"
                rules[f"ack{family}"] = hook, f"{flags} == ack"
    return rules


def udp_mib(net):
    # nft INPUT runs before UDP socket lookup. Compare it with namespace-wide
    # UDP reads and errors. These counters include other ports and cannot
    # prove that a particular process handled a particular packet.
    fields = ("InDatagrams", "NoPorts", "InErrors", "RcvbufErrors", "InCsumErrors")
    counts = {}
    for family, filename in ((4, "snmp"), (6, "snmp6")):
        try:
            lines = (net / filename).read_text().splitlines()
            if family == 4:
                names, values = (line.split()[1:] for line in lines if line.startswith("Udp:"))
                counters = dict(zip(names, values))
            else:
                counters = {name[4:]: value for name, value in
                            (line.split() for line in lines if line.startswith("Udp6"))}
            counts.update({f"udp{family}{field}": int(counters[field])
                           for field in fields if field in counters})
        except (OSError, ValueError):
            # Optional diagnostics. Keep nft evidence if procfs lacks a MIB.
            continue
    return counts


def path_counts(peer, peer_netns, *, install=False):
    lab["require_isolation"](is_peer=False)
    assert peer.poll() is None and os.readlink(f"/proc/{peer.pid}/ns/net") == peer_netns
    assert peer_netns != os.readlink("/proc/self/ns/net")
    counts = {}
    for side, prefix in (("client", []), ("peer", ["nsenter", "-t", str(peer.pid), "-n", "--"])):
        rules = path_rules(side == "peer")
        if install:
            # Tables live only for the lifetime of the two private namespaces.
            lines = ["create table inet wg_proof"]
            for hook in ("input", "output"):
                lines.append(f"add chain inet wg_proof {hook} {{ type filter hook {hook} priority -20; }}")
            for name, (hook, match) in rules.items():
                lines.append(f'add rule inet wg_proof {hook} {match} counter comment "{name}"')
            subprocess.run([*prefix, "nft", "-f", "-"], text=True, check=True,
                           input="\n".join(lines) + "\n")
            continue
        table = json.loads(lab["run"](*prefix, "nft", "-j", "list", "table", "inet", "wg_proof"))
        packets = {
            entry["rule"]["comment"]: expr["counter"]["packets"]
            for entry in table["nftables"] if "rule" in entry
            for expr in entry["rule"]["expr"] if "counter" in expr
        }
        counts[side] = {name: int(packets[name]) for name in rules}
        pid = "self" if side == "client" else str(peer.pid)
        counts[side].update(udp_mib(Path("/proc") / pid / "net"))
    return counts


def path_delta(before, after):
    return {
        side: {key: value - before[side][key] for key, value in counts.items() if key in before[side]}
        for side, counts in after.items()
    }


def frontend(long_outage, cycles):
    if not __debug__ or os.geteuid() == 0 or sys.platform != "linux":
        raise SystemExit("Run as an ordinary Linux user with Python assertions enabled")
    env = dict(
        os.environ,
        VELUM_NETWORK_HOST_NETNS=os.readlink("/proc/self/ns/net"),
        VELUM_NETWORK_HOST_MNTNS=os.readlink("/proc/self/ns/mnt"),
        VELUM_NETWORK_HOST_PIDNS=os.readlink("/proc/self/ns/pid"),
    )
    subprocess.run(
        [
            "unshare",
            "--user",
            "--map-root-user",
            "--mount",
            "--net",
            "--pid",
            "--fork",
            "--mount-proc",
            "--kill-child=KILL",
            sys.executable,
            __file__,
            "isolated", "--cycles", str(cycles),
            *(["--long-outage"] if long_outage else []),
        ],
        env=env,
        check=True,
        timeout=timeout_for(long_outage, cycles),
    )


def isolated(long_outage, cycles):
    lab["require_isolation"](is_peer=False)
    mapping = Path("/proc/self/uid_map").read_text().split()
    assert (
        len(mapping) == 3
        and mapping[0] == "0"
        and int(mapping[1]) > 0
        and mapping[2] == "1"
    )
    assert {n for i, n in socket.if_nameindex()} == {"lo"}
    run, wait, stop = lab["run"], lab["wait_for"], lab["stop"]
    core, daemon = src / "bin/sing-box", src / "bin/velumd"
    run("mount", "--make-rprivate", "/")
    old_run_device = os.stat("/run").st_dev
    run("mount", "-t", "tmpfs", "-o", "mode=0700", "tmpfs", "/run")
    assert os.stat("/run").st_dev != old_run_device
    os.chdir("/run")
    os.environ.update(
        TMPDIR="/run", DBUS_SYSTEM_BUS_ADDRESS="unix:path=/missing-velum-bus"
    )
    peer = subprocess.Popen(["unshare", "--net", "sleep", str(timeout_for(long_outage, cycles) + 5)])
    children = [peer]
    try:
        wait(
            lambda: (
                os.readlink(f"/proc/{peer.pid}/ns/net")
                != os.readlink("/proc/self/ns/net")
            ),
            peer,
        )
        net = ["nsenter", "-t", str(peer.pid), "-n", "--"]
        peer_netns = os.readlink(f"/proc/{peer.pid}/ns/net")
        for cmd in [
            "link set lo up",
            "link add lab0 type veth peer name lab1",
            f"link set lab1 netns {peer.pid}",
            "link set lab0 up",
            "addr add 198.18.0.1/24 dev lab0",
            "-6 addr add fd00:18::1/64 dev lab0 nodad",
            "route add 198.19.0.2/32 via 198.18.0.2",
            "-6 route add fd00:19::2/128 via fd00:18::2",
            "route add default via 198.18.0.2",
            "-6 route add default via fd00:18::2",
        ]:
            run("ip", *cmd.split())
        for cmd in [
            "link set lo up",
            "link set lab1 up",
            "addr add 198.18.0.2/24 dev lab1",
            "-6 addr add fd00:18::2/64 dev lab1 nodad",
            "addr add 198.18.0.3/24 dev lab1",
            "-6 addr add fd00:18::3/64 dev lab1 nodad",
            "-6 route add fd00:18::1/128 dev lab1 src fd00:18::2",
            "addr add 198.19.0.2/32 dev lo",
            "-6 addr add fd00:19::2/128 dev lo nodad",
            "addr add 198.19.0.3/32 dev lo",
            "-6 addr add fd00:19::3/128 dev lo nodad",
        ]:
            run(*net, "ip", *cmd.split())
        assert "src fd00:18::2" in run(*net, "ip", "-6", "route", "get", "fd00:18::1")
        wait(lambda: "tentative" not in run("ip", "-6", "addr", "show", "dev", "lab0"))
        # Foreign policy immediately outside Velum's priority range. Keep
        # these routes independent of lab0, whose addresses change in the switch tests.
        original = lab["routing_snapshot"]()
        for family, prefix in [("-4", "203.0.113.0/24"), ("-6", "2001:db8::/64")]:
            run("ip", family, "route", "add", "blackhole", prefix, "table", "27842")
            run("ip", family, "rule", "add", "priority", "27852", "to", prefix, "lookup", "27842")
        baseline = lab["routing_snapshot"]()
        foreign = set(baseline) - set(original)
        assert len(foreign) == 4

        def key():
            return [
                line.split(":", 1)[1].strip()
                for line in run(str(core), "generate", "wg-keypair").splitlines()
            ]

        sk, sp = key()
        ck, cp = key()
        psk = base64.b64encode(secrets.token_bytes(32)).decode()
        srv = {
            "log": {"disabled": True},
            "endpoints": [
                {
                    "type": "wireguard",
                    "tag": "server",
                    "system": False,
                    "listen_port": 51820,
                    "address": ["10.77.0.1/32", "fd20::1/128"],
                    "private_key": sk,
                    "peers": [
                        {
                            "public_key": cp,
                            "pre_shared_key": psk,
                            "allowed_ips": ["10.77.0.2/32", "fd20::2/128"],
                        }
                    ],
                }
            ],
            "outbounds": [{"type": "direct", "tag": "local"}],
            "route": {"final": "local"},
        }
        box = subprocess.Popen(
            [*net, str(core), "run", "-c", "stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        children.append(box)
        box.stdin.write(json.dumps(srv).encode())
        box.stdin.close()
        wait(lambda: "51820" in run(*net, "ss", "-unl"), box)
        RECEIPTS.touch(mode=0o600, exist_ok=False)
        http_peer = subprocess.Popen(
            [*net, sys.executable, str(Path(__file__).resolve()), "--origin"]
        )
        children.append(http_peer)
        wait(lambda: run(*net, "ss", "-ntl").count(":8080") == len(OUTSIDE) + 2, http_peer)
        token = secrets.token_hex(32)
        tokenfile = Path("/run/token")
        tokenfile.write_text(token)
        tokenfile.chmod(0o600)
        HTTP = lab["HTTP"]

        def api(path, body=None, expect=200):
            req = urllib.request.Request(
                "http://127.0.0.1:27841/v1/" + path,
                data=None if body is None else json.dumps(body).encode(),
                headers={
                    "Authorization": "Bearer " + token,
                    "Content-Type": "application/json",
                },
            )
            try:
                answer = HTTP.open(req, timeout=12)
            except urllib.error.HTTPError as ex:
                answer = ex
            with answer:
                data = answer.read()
            assert all(
                k.encode() not in data for k in [ck, sp, psk, sk, cp, "wireguard://"]
            )
            info = json.loads(data)
            assert answer.code == expect, (answer.code, path)
            return info

        def start_service():
            child = subprocess.Popen(
                [
                    str(daemon), "--tun", "--interface", "lab0",
                    "--core", str(core), "--token-file", str(tokenfile),
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            children.append(child)
            wait(lambda: api("status"), child)
            return child

        service = start_service()

        def check_physical():
            for host in OUTSIDE:
                nonce = secrets.token_hex(12)
                assert lab["http_proof"](host, nonce)["path"] == "/" + nonce

        check_physical()

        path_counts(peer, peer_netns, install=True)

        def snapshot():
            return path_counts(peer, peer_netns)

        def proof(*, switched_to=None, before=None):
            # For a fresh connection the first window includes the connect
            # itself. UDP also includes any late traffic from the old core.
            if before is None:
                before = snapshot()
            windows = {}
            # WireGuard retries an unanswered handshake after 5 s plus jitter.
            # Allow two tries, but never retry HTTP with a different nonce.
            for ip, source in [("10.77.0.1", "127.0.0.1"), ("fd20::1", "::1")]:
                assert "velum0" in run(
                    "ip", "-6" if ":" in ip else "-4", "route", "get", ip
                )
                inner = 6 if ":" in ip else 4
                if inner == 6:
                    current = snapshot()
                    windows[4] = path_delta(before, current)
                    before = current
                nonce = secrets.token_hex(12)
                try:
                    result = lab["http_proof"](ip, nonce, timeout=12)
                    assert result == {"path": "/" + nonce, "peer": source}, "wrong nonce or source"
                    assert "/" + nonce in RECEIPTS.read_text().splitlines(), "missing origin receipt"
                except (OSError, http.client.HTTPException, ValueError, AssertionError) as error:
                    # Preserve the first failure. A new request could succeed
                    # after a late handshake and hide the original outage.
                    try:
                        windows[inner] = path_delta(before, snapshot())
                    except (OSError, subprocess.SubprocessError, ValueError, TypeError,
                            KeyError, AssertionError, RuntimeError) as diag:
                        windows[inner] = type(diag).__name__
                    print("DIAG WireGuard HTTP", {
                        "afterSwitchTo": switched_to,
                        "error": type(getattr(error, "reason", error)).__name__,
                        "innerFamily": inner,
                        "outerFamily": switched_to or (6 if endpoint == peer6 else 4),
                        "guarded": guarded,
                        "cycle": cycle,
                        "packetsByInnerFamily": windows,
                        "originReceived": "/" + nonce in RECEIPTS.read_text().splitlines(),
                        "daemonAlive": service.poll() is None,
                        "peerAlive": box.poll() is None,
                        "originAlive": http_peer.poll() is None,
                        "tunPresent": "velum0" in dict(socket.if_nameindex()).values(),
                    }, flush=True)
                    raise

        def http_blocked(host, phase):
            selected = run("ip", "-6" if ":" in host else "-4", "route", "get", host)
            nonce = secrets.token_hex(12)
            try:
                reply = lab["http_proof"](host, nonce, timeout=2)
            except urllib.error.HTTPError as error:
                raise AssertionError(("unexpected HTTP status", phase, host, error.code)) from error
            except (
                ConnectionError,
                TimeoutError,
                urllib.error.URLError,
                http.client.RemoteDisconnected,
            ):
                assert "velum0" in selected, (phase, host, selected)
                assert "/" + nonce not in RECEIPTS.read_text().splitlines(), (phase, host, nonce)
                return
            raise AssertionError(("unexpected HTTP delivery",
                                  phase, host, selected, nonce, reply))

        def check_bound_path(server, reachable):
            family = socket.AF_INET6 if ":" in server else socket.AF_INET
            with socket.socket(family, socket.SOCK_DGRAM) as probe:
                probe.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, b"lab0\0")
                try:
                    probe.connect((server, 51820))
                except OSError as error:
                    assert not reachable and error.errno in (errno.ENETUNREACH, errno.EHOSTUNREACH, errno.EADDRNOTAVAIL), (
                        server, reachable, error,
                    )
                else:
                    source = probe.getsockname()[0]
                    if not reachable and family == socket.AF_INET:
                        # Linux can select the TUN's IPv4 address even for
                        # a socket bound to an uplink with no IPv4 address.
                        assert source == "172.28.0.1", (server, source)
                        owners = {
                            link["ifname"] for link in json.loads(run("ip", "-j", "-4", "addr", "show"))
                            if any(a["local"] == source for a in link.get("addr_info", []))
                        }
                        assert owners == {"velum0"}, (server, source, owners)
                        return
                    assert reachable, ("unexpected bound path", server, source)
                    assert source == ("198.18.0.1" if family == socket.AF_INET else "fd00:18::1")

        @contextlib.contextmanager
        def without_peer_subnet(host):
            lab["require_isolation"](is_peer=False)
            ip = ("ip", "-6" if ":" in host else "-4")
            fixture = {
                "fd00:18::2": ("fd00:19::2/128", "fd00:18::1/64", ("nodad",)),
                "198.18.0.2": ("198.19.0.2/32", "198.18.0.1/24", ()),
            }
            remote, address, flags = fixture[host]
            with contextlib.ExitStack() as cleanup:
                for dst in ("default", remote):
                    route = (dst, "via", host, "dev", "lab0")
                    run(*ip, "route", "del", *route)
                    cleanup.callback(run, *ip, "route", "add", *route)
                run(*ip, "addr", "del", address, "dev", "lab0")
                cleanup.callback(run, *ip, "addr", "add", address, "dev", "lab0", *flags)
                yield cleanup

        @contextlib.contextmanager
        def observe_switch_replies(family, *, phase="switch"):
            # OUTPUT sees a wrong on-link IPv6 destination even when neighbour
            # discovery fails and no UDP frame ever reaches lab1. Both client
            # addresses are valid while the previous connection winds down.
            lab["require_isolation"](is_peer=False)
            assert peer.poll() is None and os.readlink(f"/proc/{peer.pid}/ns/net") == peer_netns
            # A reused four-byte UDP address could truncate fd00:18::1 to
            # fd00:18::. Count handshake-sized replies (8 + 92) separately.
            # Match lengths including the UDP header, never packet contents.
            # Repeated 148-byte initiations suggest an unanswered handshake.
            request = "add rule inet wg_switch requests udp dport 51820"
            rule = "add rule inet wg_switch replies udp sport 51820"
            subprocess.run(
                [*net, "nft", "-f", "-"], text=True, check=True,
                input=(
                    "create table inet wg_switch\n"
                    "add chain inet wg_switch replies { type filter hook output priority -10; }\n"
                    "add chain inet wg_switch requests { type filter hook input priority -10; }\n"
                    f'{request} ip saddr 198.18.0.1 ip daddr 198.18.0.2 udp length 156 counter comment "init4"\n'
                    f'{request} ip6 saddr fd00:18::1 ip6 daddr fd00:18::2 udp length 156 counter comment "init6"\n'
                    f'{request} udp length 156 counter comment "initiation148"\n'
                    f'{request} ip saddr 198.18.0.1 ip daddr 198.18.0.2 counter return comment "from4"\n'
                    f'{request} ip6 saddr fd00:18::1 ip6 daddr fd00:18::2 counter return comment "from6"\n'
                    f'{request} counter comment "wrongRequestPath"\n'
                    f'{rule} udp length 100 counter comment "response92"\n'
                    f'{rule} ip saddr 198.18.0.2 ip daddr 198.18.0.1 udp length 100 counter comment "reply4"\n'
                    f'{rule} ip6 saddr fd00:18::2 ip6 daddr fd00:18::1 udp length 100 counter comment "reply6"\n'
                    f'{rule} ip daddr 198.18.0.1 counter return comment "to4"\n'
                    f'{rule} ip6 daddr fd00:18::1 counter return comment "to6"\n'
                    f'{rule} ip6 daddr fd00:18:: udp length 100 counter comment "truncated92"\n'
                    f'{rule} ip6 daddr fd00:18:: counter comment "truncated"\n'
                    f'{rule} counter comment "wrongDestination"\n'
                ),
            )
            try:
                yield snapshot()
            finally:
                assert peer.poll() is None and os.readlink(f"/proc/{peer.pid}/ns/net") == peer_netns
                table = json.loads(run(*net, "nft", "-j", "list", "table", "inet", "wg_switch"))
                run(*net, "nft", "delete", "table", "inet", "wg_switch")
                counts = {
                    entry["rule"]["comment"]: expr["counter"]
                    for entry in table["nftables"] if "rule" in entry
                    for expr in entry["rule"]["expr"] if "counter" in expr
                }
                issue = peer_issue(family, {key: value["packets"] for key, value in counts.items()})
                print("DIAG WireGuard peer UDP", phase, family, issue or "handshake sizes observed", counts, flush=True)
            assert not issue, (phase, family, issue)

        def check_peer_switch(target, settings):
            lab["require_isolation"](is_peer=False)
            host = target.rsplit(":", 1)[0].strip("[]")
            candidate = {"uri": profile_uri(target), "settings": settings}
            old = api("status")
            assert old["endpoint"]["ip"] != host
            index = socket.if_nametoindex("velum0")
            pid = owned_core_pid()
            outside = "198.18.0.3" if ":" in host else "fd00:18::3"
            check_bound_path(host, True)
            # Only the prospective peer is unreachable. The old core can
            # still carry HTTP over both inner families throughout the test.
            with without_peer_subnet(host):
                check_bound_path(host, False)
                proof()
                protected = lab["routing_snapshot"]()
                refused = api("connect", candidate, 400)
                http_blocked(outside, f"failed peer switch to {host}")
                proof()
                assert refused["state"] == "running"
                assert refused["activeProfile"] == old["activeProfile"]
                assert refused["connectedAt"] == old["connectedAt"]
                assert refused["endpoint"]["ip"] == old["endpoint"]["ip"]
                assert socket.if_nametoindex("velum0") == index and owned_core_pid() == pid
                assert lab["routing_snapshot"]() == protected
            check_bound_path(host, True)
            family = 6 if ":" in host else 4
            with observe_switch_replies(family) as before:
                switched = api("connect", candidate)
                assert switched["state"] == "running" and switched["endpoint"]["ip"] == host
                assert switched["activeProfile"] == hashlib.sha256(candidate["uri"].encode()).hexdigest()[:16]
                proof(switched_to=family, before=before)
                http_blocked(outside, f"restored route to {host}")
            print(f"PASS retained working TUN on refusal, then switched peer to {host}", flush=True)

        def check_ipv6_route_loss():
            lab["require_isolation"](is_peer=False)
            old = api("status")
            host = old["endpoint"]["ip"]
            index, pid = socket.if_nametoindex("velum0"), owned_core_pid()
            before = lab["routing_snapshot"]()
            # Change only the route to this peer. The selected interface,
            # its link state and all local addresses remain unchanged.
            assert host == "fd00:18::2"
            ip = ("ip", "-6")
            rule = ("priority", "500", "to", host + "/128", "unreachable")
            check_bound_path(host, True)
            run(*ip, "rule", "add", *rule)
            try:
                check_bound_path(host, False)
                wait(lambda: api("status")["endpoint"]["needsReconnect"], service)
                warning = api("status")
                assert not warning["verified"] and warning["endpoint"]["message"]
                blocked = lab["routing_snapshot"]()
                refused = api("reconnect", {}, 400)
                assert refused["state"] == "running" and refused["endpoint"]["needsReconnect"]
                assert refused["activeProfile"] == old["activeProfile"]
                assert refused["connectedAt"] == old["connectedAt"]
                http_blocked("198.18.0.3", "route-only loss")
                assert lab["routing_snapshot"]() == blocked
            finally:
                run(*ip, "rule", "del", *rule)
            check_bound_path(host, True)
            wait(lambda: not api("status")["endpoint"]["needsReconnect"], service)
            restored = api("status")
            assert restored["state"] == "running" and not restored["endpoint"]["message"]
            assert restored["activeProfile"] == old["activeProfile"]
            assert restored["connectedAt"] == old["connectedAt"]
            assert socket.if_nametoindex("velum0") == index and owned_core_pid() == pid
            assert lab["routing_snapshot"]() == before
            proof()
            print(f"PASS route-only loss and recovery for {host} on the same core", flush=True)

        def check_ipv6_handover(fingerprint):
            lab["require_isolation"](is_peer=False)
            old = api("status")
            server = "fd00:18::2"
            assert old["endpoint"]["ip"] == server
            index = socket.if_nametoindex("velum0")
            # Keep lab0 UP and IPv4 fully reachable. Replace only this
            # fixture's IPv6 address, with no route to the peer at first.
            with without_peer_subnet(server) as cleanup:
                replacement = ("fd00:18::4/128", "dev", "lab0")
                temporary = cleanup.enter_context(contextlib.ExitStack())
                run("ip", "-6", "addr", "add", *replacement, "nodad")
                temporary.callback(run, "ip", "-6", "addr", "del", *replacement)
                check_bound_path(server, False)
                wait(lambda: api("status")["endpoint"]["needsReconnect"], service)
                http_blocked("198.18.0.3", "no IPv6 peer route")
                protected = lab["routing_snapshot"]()
                refused = api("reconnect", {}, 400)
                # Check the data plane before trusting a retained status or
                # profile. A failed replacement must not open IPv4 egress.
                http_blocked("198.18.0.3", "failed IPv6 reconnect")
                assert refused["state"] == "running" and not refused["verified"]
                assert refused["activeProfile"] == fingerprint
                assert refused["connectedAt"] == old["connectedAt"]
                assert socket.if_nametoindex("velum0") == index
                assert lab["routing_snapshot"]() == protected

                temporary.close()
                restored_address = ("fd00:18::4/64", "dev", "lab0")
                run("ip", "-6", "addr", "add", *restored_address, "nodad")
                cleanup.callback(run, "ip", "-6", "addr", "del", *restored_address)
                route = ("default", "via", server, "dev", "lab0")
                run("ip", "-6", "route", "add", *route)
                cleanup.callback(run, "ip", "-6", "route", "del", *route)
                # lab1 also owns ::3 for the direct-traffic probe. The peer
                # must answer the new client from its configured address ::2.
                assert peer.poll() is None and os.readlink(f"/proc/{peer.pid}/ns/net") == peer_netns
                reply_route = ("fd00:18::4/128", "dev", "lab1", "src", server)
                run(*net, "ip", "-6", "route", "add", *reply_route)
                cleanup.callback(run, *net, "ip", "-6", "route", "del", *reply_route)
                assert f"src {server}" in run(*net, "ip", "-6", "route", "get", "fd00:18::4")
                before = snapshot()
                restored = api("reconnect", {})
                assert restored["state"] == "running" and restored["activeProfile"] == fingerprint
                assert not restored["endpoint"]["needsReconnect"]
                assert "src fd00:18::4" in run("ip", "-6", "route", "get", server)
                proof(before=before)
                http_blocked("198.18.0.3", "restored IPv6 peer route")
            print("PASS failed IPv6 reconnect retained TUN and blocked IPv4, new source restored HTTP4/6", flush=True)

        def owned_core_pid():
            # The daemon owns the guardian, which owns the only client-side
            # sing-box. Never signal the peer, an unrelated command or a host PID.
            matches = []
            for proc in Path("/proc").glob("[0-9]*"):
                try:
                    if not (proc / "exe").samefile(core):
                        continue
                    guardian = Path("/proc") / (proc / "stat").read_text().split()[3]
                    if not (guardian / "exe").samefile(daemon):
                        continue
                    if int((guardian / "stat").read_text().split()[3]) == service.pid:
                        matches.append(int(proc.name))
                except FileNotFoundError:
                    continue
            if len(matches) != 1:
                raise RuntimeError("No unique managed WireGuard core")
            return matches[0]

        def check_long_outage():
            lab["require_isolation"](is_peer=False)
            old = api("status")
            assert old["endpoint"]["ip"] == "fd00:18::2"
            index = socket.if_nametoindex("velum0")
            pid = owned_core_pid()
            routes = lab["routing_snapshot"]()

            def same_session():
                assert all(child.poll() is None for child in children)
                assert os.readlink(f"/proc/{peer.pid}/ns/net") == peer_netns
                current = api("status")
                assert current["state"] == "running"
                for key in ("activeProfile", "connectedAt", "reconnectAttempts"):
                    assert current[key] == old[key], key
                assert socket.if_nametoindex("velum0") == index and owned_core_pid() == pid
                assert lab["routing_snapshot"]() == routes

            def peer_counts():
                table = json.loads(run(*net, "nft", "-j", "list", "table", "inet", "wg_outage"))
                counts = {"requests": [], "replies": [], "outage": []}
                for entry in table["nftables"]:
                    if "rule" in entry:
                        rule = entry["rule"]
                        for expr in rule["expr"]:
                            if "counter" in expr:
                                counts[rule["chain"]].append(expr["counter"]["packets"])
                for chain in ("requests", "replies"):
                    expected, other = counts[chain]
                    assert expected > 0 and other == 0, ("unexpected outer path", counts)
                return counts["requests"][0], counts["replies"][0], counts["outage"]

            # At each hook count the expected address pair first and any
            # other WireGuard path separately. A later input chain drops
            # all WireGuard requests during the outage, including roaming.
            same_session()
            subprocess.run(
                [*net, "nft", "-f", "-"], text=True, check=True,
                input=(
                    "create table inet wg_outage\n"
                    "add chain inet wg_outage requests { type filter hook input priority -10; }\n"
                    "add chain inet wg_outage replies { type filter hook output priority -10; }\n"
                    "add chain inet wg_outage outage { type filter hook input priority 0; }\n"
                    'add rule inet wg_outage requests iifname "lab1" ip6 saddr fd00:18::1 '
                    "ip6 daddr fd00:18::2 udp dport 51820 counter accept\n"
                    "add rule inet wg_outage requests udp dport 51820 counter\n"
                    'add rule inet wg_outage replies oifname "lab1" ip6 saddr fd00:18::2 '
                    "ip6 daddr fd00:18::1 udp sport 51820 counter accept\n"
                    "add rule inet wg_outage replies udp sport 51820 counter\n"
                ),
            )
            try:
                proof()
                peer_counts()
                before = RECEIPTS.read_bytes()
                assert before
                run(*net, "nft", "add", "rule", "inet", "wg_outage", "outage",
                    "udp", "dport", "51820", "counter", "drop")
                start = time.monotonic()
                deadline = start + OUTAGE_SECONDS
                _, _, (initial,) = peer_counts()
                first_drop = None
                print(f"Testing peer outage for at least {OUTAGE_SECONDS}s", flush=True)
                while True:
                    now = time.monotonic()
                    for host in ("10.77.0.1", "fd20::1", "198.18.0.3", "fd00:18::3"):
                        http_blocked(host, "peer outage")
                    same_session()
                    assert RECEIPTS.read_bytes() == before, "HTTP reached the peer during outage"
                    requests, replies, (dropped,) = peer_counts()
                    assert dropped > initial, "WireGuard traffic did not reach the drop rule"
                    if first_drop is None:
                        first_drop = dropped
                    if now >= deadline:
                        assert dropped > first_drop, "No retries during sustained outage"
                        break
                    time.sleep(max(0, min(20, deadline - time.monotonic())))
                elapsed = time.monotonic() - start
                run(*net, "nft", "flush", "chain", "inet", "wg_outage", "outage")
                proof()
                resumed_requests, resumed_replies, drop_rules = peer_counts()
                assert not drop_rules and resumed_requests > requests and resumed_replies > replies
                assert len(RECEIPTS.read_bytes().splitlines()) >= len(before.splitlines()) + 2
                same_session()
            finally:
                assert peer.poll() is None and os.readlink(f"/proc/{peer.pid}/ns/net") == peer_netns
                run(*net, "nft", "delete", "table", "inet", "wg_outage")

            print(f"PASS {elapsed:.1f}s peer outage, {dropped} drops, HTTP4/6 resumed on the same core", flush=True)

        def profile_uri(endpoint):
            conf = f"[Interface]\nPrivateKey={ck}\nAddress=10.77.0.2/32,fd20::2/128\nDNS=10.77.0.1\n[Peer]\nPublicKey={sp}\nPresharedKey={psk}\nEndpoint={endpoint}\nAllowedIPs=10.77.0.1/32,fd20::1/128\n"
            ep = api("wireguard", {"config": conf})["endpoint"]
            assert ep == endpoint
            return (
                "wireguard://"
                + ep
                + "/"
                + base64.urlsafe_b64encode(conf.encode()).decode().rstrip("=")
            )

        # Keep the plain TUN cases first. A firewall drop would otherwise
        # mask an AllowedIPs or Linux policy-routing regression.
        peer4, peer6 = "198.18.0.2:51820", "[fd00:18::2]:51820"
        guard = prepare_guard(run)
        for endpoint, guarded in [(peer4, False), (peer6, False), (peer4, True), (peer6, True)]:
            cycle = None
            if guarded:
                if service.poll() is not None:
                    service = start_service()
                address = "fd00:18::2" if endpoint == peer6 else "198.18.0.2"
                locked = guard(
                    "enable", "--confirm-network-lock", "--interface", "lab0",
                    "--endpoint", address, "--protocol", "udp", "--port", "51820",
                )
                assert locked["state"] == "locked" and locked["uplinkPresent"]
                if endpoint == peer6:
                    # The prior unguarded traffic populated the neighbor cache.
                    # Force discovery while OUTPUT is already locked.
                    target = ["fd00:18::2", "dev", "lab0"]
                    if run("ip", "-6", "neigh", "show", "to", *target).strip():
                        run("ip", "-6", "neigh", "del", *target)
                    assert not run("ip", "-6", "neigh", "show", "to", *target).strip()
                check_direct_dns_blocked()
            uri = profile_uri(endpoint)
            fingerprint = hashlib.sha256(uri.encode()).hexdigest()[:16]
            settings = {"mode": "tun", "ipv6": True, "reconnect": True}
            before = snapshot()
            status = api("connect", {"uri": uri, "settings": settings})
            assert (
                status["state"] == "running" and status["activeProfile"] == fingerprint
            )
            if guarded:
                assert guard("allow-tun")["tunPresent"]
                proof(before=before)
                check_direct_dns_blocked()
                before = snapshot()
                assert api("reconnect", {})["activeProfile"] == fingerprint
                assert not guard("status")["tunPresent"]
                check_direct_dns_blocked()
                assert guard("allow-tun")["tunPresent"]
                proof(before=before)
                service.kill()
                assert service.wait(timeout=10) == -signal.SIGKILL
                wait(lambda: lab["routing_snapshot"]() == baseline)
                state = guard("recover")
                assert state["state"] == "locked" and not state["tunPresent"]
                check_direct_dns_blocked()
                assert guard("disable")["state"] == "disabled"
                check_physical()
                print("PASS WireGuard with guard, TUN reselection, SIGKILL and recovery for", endpoint, flush=True)
                continue
            proof(before=before)
            for host in OUTSIDE:
                http_blocked(host, endpoint)
            index = socket.if_nametoindex("velum0")
            unsafe = {
                **settings,
                "routeMode": "rules",
                "rules": [{"type": "protocol", "action": "direct", "value": "tcp"}],
            }
            refused = api("connect", {"uri": uri, "settings": unsafe}, 400)
            assert (
                refused["state"] == "running"
                and refused["activeProfile"] == fingerprint
            )
            assert socket.if_nametoindex("velum0") == index
            proof()
            if endpoint == peer6:
                check_ipv6_route_loss()
            family = 6 if endpoint == peer6 else 4
            for cycle in range(1, cycles + 1):
                print(f"WireGuard cycle {cycle}/{cycles} from IPv{family}", flush=True)
                check_peer_switch(peer4 if endpoint == peer6 else peer6, settings)
                with observe_switch_replies(family, phase="switch-back") as before:
                    assert api("connect", {"uri": uri, "settings": settings})["activeProfile"] == fingerprint
                    proof(switched_to=family, before=before)
                if family == 4:
                    with observe_switch_replies(family, phase="reconnect") as before:
                        assert api("reconnect", {})["activeProfile"] == fingerprint
                        proof(switched_to=family, before=before)
                    print("PASS reconnect retained active profile", flush=True)
            cycle = None
            if endpoint.startswith("["):
                if long_outage:
                    check_long_outage()
                for attempt in (1, 2):
                    before = snapshot()
                    pid = owned_core_pid()
                    os.kill(pid, signal.SIGKILL)

                    def restored(expected=fingerprint, count=attempt):
                        current = api("status")
                        return (
                            current["state"] == "running"
                            and current["activeProfile"] == expected
                            and current["reconnectAttempts"] == count
                        )

                    wait(restored, service)
                    assert owned_core_pid() != pid
                    missing = foreign.difference(lab["routing_snapshot"]())
                    assert not missing, ("Foreign policy lost during recovery", missing)
                    proof(before=before)
                    print(f"PASS core SIGKILL {attempt}/2: automatic recovery, IPv4/IPv6 HTTP and foreign policy", flush=True)
                check_ipv6_handover(fingerprint)
            api("logs")
            assert not list(Path("/run").glob("velum*/config.json"))
            assert api("disconnect", {})["state"] == "disconnected"
            wait(lambda: lab["routing_snapshot"]() == baseline, service)
            check_physical()
            print(
                "PASS TUN, IPv4/IPv6 HTTP nonce, direct rejection and clean rollback for",
                endpoint,
                flush=True,
            )
    finally:
        for child in reversed(children):
            stop(child)


def main(argv):
    if argv == ["--origin"]:
        return origin()
    internal = argv[:1] == ["isolated"]
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--long-outage", action="store_true")
    parser.add_argument("--cycles", type=int, default=1, metavar="N",
                        help="repeat 4→6→4 with reconnect and 6→4→6 (1-20, default 1)")
    args = parser.parse_args(argv[1:] if internal else argv)
    if not 1 <= args.cycles <= 20:
        parser.error("--cycles must be between 1 and 20")
    (isolated if internal else frontend)(args.long_outage, args.cycles)


if __name__ == "__main__":
    main(sys.argv[1:])
