#!/usr/bin/env python3
"""Exercise the actual desktop daemon and Linux TUN in two private network namespaces."""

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
import urllib.error
import urllib.request
from pathlib import Path

src = Path(__file__).resolve().parents[1]
lab = runpy.run_path(str(src / "scripts/test-linux-network.py"))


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
            threading.Thread(target=server.serve_forever, daemon=True).start()
        threading.Event().wait()


def enable_guard(run):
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

    result = guard(
        "enable", "--confirm-network-lock", "--interface", "lab0",
        "--endpoint", "198.18.0.2", "--protocol", "udp", "--port", "51820",
    )
    assert result["state"] == "locked"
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


def frontend():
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
            "isolated",
        ],
        env=env,
        check=True,
        timeout=140,  # Includes the failed handover and a fresh handshake.
    )


def isolated():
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
    peer = subprocess.Popen(["unshare", "--net", "sleep", "145"])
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
            "addr add 198.19.0.2/32 dev lo",
            "-6 addr add fd00:19::2/128 dev lo nodad",
            "addr add 198.19.0.3/32 dev lo",
            "-6 addr add fd00:19::3/128 dev lo nodad",
        ]:
            run(*net, "ip", *cmd.split())
        wait(lambda: "tentative" not in run("ip", "-6", "addr", "show", "dev", "lab0"))
        baseline = lab["routing_snapshot"]()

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
        http_peer = subprocess.Popen(
            [*net, sys.executable, str(Path(__file__).resolve()), "--origin"]
        )
        children.append(http_peer)
        wait(lambda: run(*net, "ss", "-ntl").count(":8080") == len(OUTSIDE) + 2, http_peer)
        token = secrets.token_hex(32)
        tokenfile = Path("/run/token")
        tokenfile.write_text(token)
        tokenfile.chmod(0o600)
        service = subprocess.Popen(
            [
                str(daemon),
                "--tun",
                "--interface",
                "lab0",
                "--core",
                str(core),
                "--token-file",
                str(tokenfile),
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        children.append(service)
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

        wait(lambda: api("status"), service)

        def check_physical():
            for host in OUTSIDE:
                nonce = secrets.token_hex(12)
                assert lab["http_proof"](host, nonce)["path"] == "/" + nonce

        check_physical()

        def proof():
            # WireGuard retries an unanswered handshake after 5 s plus jitter.
            # Allow two tries, but never retry HTTP with a different nonce.
            for ip, source in [("10.77.0.1", "127.0.0.1"), ("fd20::1", "::1")]:
                assert "velum0" in run(
                    "ip", "-6" if ":" in ip else "-4", "route", "get", ip
                )
                nonce = secrets.token_hex(12)
                result = lab["http_proof"](ip, nonce, timeout=12)
                assert result == {"path": "/" + nonce, "peer": source}

        def outside_blocked(host, phase):
            selected = run("ip", "-6" if ":" in host else "-4", "route", "get", host)
            nonce = secrets.token_hex(12)
            try:
                reply = lab["http_proof"](host, nonce, timeout=2)
            except (
                ConnectionError,
                TimeoutError,
                urllib.error.URLError,
                http.client.RemoteDisconnected,
            ):
                assert "velum0" in selected, (phase, host, selected)
                return
            raise AssertionError(("physical origin reachable outside AllowedIPs",
                                  phase, host, selected, nonce, reply))

        def check_ipv6_handover(fingerprint):
            lab["require_isolation"](is_peer=False)
            old = api("status")
            server = "fd00:18::2"
            assert old["endpoint"]["ip"] == server
            index = socket.if_nametoindex("velum0")
            # Keep lab0 UP and IPv4 fully reachable. Replace only this
            # fixture's IPv6 address, with no route to the peer at first.
            with contextlib.ExitStack() as cleanup:
                for dst in ("default", "fd00:19::2/128"):
                    route = (dst, "via", server, "dev", "lab0")
                    run("ip", "-6", "route", "del", *route)
                    cleanup.callback(run, "ip", "-6", "route", "add", *route)
                before = ("fd00:18::1/64", "dev", "lab0")
                run("ip", "-6", "addr", "del", *before)
                cleanup.callback(run, "ip", "-6", "addr", "add", *before, "nodad")
                replacement = ("fd00:18::4/128", "dev", "lab0")
                run("ip", "-6", "addr", "add", *replacement, "nodad")
                cleanup.callback(run, "ip", "-6", "addr", "del", *replacement)
                with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as probe:
                    probe.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, b"lab0\0")
                    try:
                        probe.connect((server, 51820))
                    except OSError as error:
                        assert error.errno in (errno.ENETUNREACH, errno.EHOSTUNREACH)
                    else:
                        raise AssertionError("IPv6 peer route still available")
                wait(lambda: api("status")["endpoint"]["needsReconnect"], service)
                outside_blocked("198.18.0.3", "no IPv6 peer route")
                protected = lab["routing_snapshot"]()
                refused = api("reconnect", {}, 400)
                # Check the data plane before trusting a retained status or
                # profile. A failed replacement must not open IPv4 egress.
                outside_blocked("198.18.0.3", "failed IPv6 reconnect")
                assert refused["state"] == "running" and not refused["verified"]
                assert refused["activeProfile"] == fingerprint
                assert refused["connectedAt"] == old["connectedAt"]
                assert socket.if_nametoindex("velum0") == index
                assert lab["routing_snapshot"]() == protected

                route = (server + "/128", "dev", "lab0", "src", "fd00:18::4")
                run("ip", "-6", "route", "add", *route)
                cleanup.callback(run, "ip", "-6", "route", "del", *route)
                restored = api("reconnect", {})
                assert restored["state"] == "running" and restored["activeProfile"] == fingerprint
                assert not restored["endpoint"]["needsReconnect"]
                assert "src fd00:18::4" in run("ip", "-6", "route", "get", server)
                proof()
                outside_blocked("198.18.0.3", "restored IPv6 peer route")
            print("PASS failed IPv6 reconnect retained TUN and blocked IPv4, new source restored HTTP4/6", flush=True)

        def crash_owned_core():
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
            os.kill(matches[0], signal.SIGKILL)

        # Keep the plain TUN cases first. A firewall drop would otherwise
        # mask an AllowedIPs or Linux policy-routing regression.
        for endpoint, guarded in [
            ("198.18.0.2:51820", False),
            ("[fd00:18::2]:51820", False),
            ("198.18.0.2:51820", True),
        ]:
            if guarded:
                guard = enable_guard(run)
                check_direct_dns_blocked()
            conf = f"[Interface]\nPrivateKey={ck}\nAddress=10.77.0.2/32,fd20::2/128\nDNS=10.77.0.1\n[Peer]\nPublicKey={sp}\nPresharedKey={psk}\nEndpoint={endpoint}\nAllowedIPs=10.77.0.1/32,fd20::1/128\n"
            ep = api("wireguard", {"config": conf})["endpoint"]
            assert ep == endpoint
            uri = (
                "wireguard://"
                + ep
                + "/"
                + base64.urlsafe_b64encode(conf.encode()).decode().rstrip("=")
            )
            fingerprint = hashlib.sha256(uri.encode()).hexdigest()[:16]
            settings = {"mode": "tun", "ipv6": True, "reconnect": True}
            status = api("connect", {"uri": uri, "settings": settings})
            assert (
                status["state"] == "running" and status["activeProfile"] == fingerprint
            )
            if guarded:
                assert guard("allow-tun")["tunPresent"]
                proof()
                check_direct_dns_blocked()
                assert api("reconnect", {})["activeProfile"] == fingerprint
                assert not guard("status")["tunPresent"]
                check_direct_dns_blocked()
                assert guard("allow-tun")["tunPresent"]
                proof()
                service.kill()
                assert service.wait(timeout=10) == -signal.SIGKILL
                wait(lambda: lab["routing_snapshot"]() == baseline)
                state = guard("recover")
                assert state["state"] == "locked" and not state["tunPresent"]
                check_direct_dns_blocked()
                assert guard("disable")["state"] == "disabled"
                check_physical()
                print("PASS WireGuard with guard, TUN reselection, SIGKILL and recovery", flush=True)
                continue
            proof()
            for host in OUTSIDE:
                outside_blocked(host, endpoint)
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
            if endpoint.startswith("["):
                crash_owned_core()

                def restored(expected=fingerprint):
                    current = api("status")
                    return (
                        current["state"] == "running"
                        and current["activeProfile"] == expected
                        and current["reconnectAttempts"] == 1
                    )

                wait(restored, service)
                proof()
                print(
                    "PASS automatic recovery after the isolated client core stopped",
                    flush=True,
                )
                check_ipv6_handover(fingerprint)
            else:
                assert api("reconnect", {})["activeProfile"] == fingerprint
                proof()
                print("PASS reconnect retained active profile", flush=True)
            api("logs")
            assert not list(Path("/run").glob("velum*/config.json"))
            api("disconnect", {})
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


if __name__ == "__main__":
    if len(sys.argv) == 1:
        frontend()
    elif sys.argv[1:] == ["--origin"]:
        origin()
    elif sys.argv[1:] == ["isolated"]:
        isolated()
    else:
        raise SystemExit("Run without arguments")
