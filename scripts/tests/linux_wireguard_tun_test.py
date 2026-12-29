"""Offline checks for the WireGuard namespace wrapper and peer diagnostics."""

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch


script = Path(__file__).resolve().parents[1] / "test-linux-wireguard-tun.py"
spec = importlib.util.spec_from_file_location("wireguard_tun", script)
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)


class WireGuardLabTest(unittest.TestCase):
    def test_bad_cycle_counts_never_start_fixture(self):
        with patch.object(lab, "frontend") as frontend, patch.object(lab, "isolated") as isolated, \
                contextlib.redirect_stderr(io.StringIO()):
            for prefix in ([], ["isolated"]):
                for value in ("0", "-1", "21", "1.5"):
                    with self.subTest(prefix=prefix, value=value), self.assertRaises(SystemExit) as error:
                        lab.main([*prefix, "--cycles", value])
                    self.assertEqual(error.exception.code, 2)
            frontend.assert_not_called()
            isolated.assert_not_called()

    def test_wrapper_passes_cycles_and_budget_to_private_lab(self):
        with patch.object(lab.os, "geteuid", return_value=1000), patch.object(lab.sys, "platform", "linux"), \
                patch.object(lab.os, "readlink", return_value="host"), patch.object(lab.subprocess, "run") as run:
            lab.main([])
            self.assertEqual(run.call_args.kwargs["timeout"], 180)
            lab.main(["--cycles", "3", "--long-outage"])
            command = run.call_args.args[0]
            self.assertIn("--net", command)
            self.assertGreater(run.call_args.kwargs["timeout"], lab.timeout_for(True, 1))
            with patch.object(lab, "isolated") as isolated:
                lab.main(command[command.index("isolated"):])
                isolated.assert_called_once_with(True, 3)

    def test_repeated_cycles_cannot_bypass_namespace_guard(self):
        with patch.dict(lab.os.environ, {}, clear=True), patch.object(lab.subprocess, "run") as run, \
                patch.object(lab.os, "geteuid", return_value=0):
            with self.assertRaises(SystemExit):
                lab.main(["--cycles", "3"])
            with self.assertRaises(RuntimeError):
                lab.main(["isolated", "--cycles", "3"])
            run.assert_not_called()

    def test_path_counters_refuse_host_and_changed_peer_before_nft(self):
        peer = Mock(pid=42)
        peer.poll.return_value = None
        with patch.dict(lab.os.environ, {}, clear=True), patch.object(lab.subprocess, "run") as run:
            for install in (False, True):
                with self.assertRaises(RuntimeError):
                    lab.path_counts(peer, "peer", install=install)
                with patch.dict(lab.lab, require_isolation=Mock()):
                    for actual in ("client", "reused"):
                        with patch.object(lab.os, "readlink", return_value=actual), self.assertRaises(AssertionError):
                            lab.path_counts(peer, "client" if actual == "client" else "peer", install=install)
            run.assert_not_called()

    def test_path_counters_follow_outer_links_and_loopback_origin_without_verdicts(self):
        peer = Mock(pid=42)
        peer.poll.return_value = None
        with patch.dict(lab.lab, require_isolation=Mock()), patch.object(lab.subprocess, "run") as run, \
                patch.object(lab.os, "readlink", side_effect=["peer", "client"]):
            lab.path_counts(peer, "peer", install=True)
        client, server = run.call_args_list
        self.assertEqual(client.args[0], ["nft", "-f", "-"])
        self.assertEqual(server.args[0], ["nsenter", "-t", "42", "-n", "--", "nft", "-f", "-"])
        for call in (client, server):
            batch = call.kwargs["input"]
            self.assertNotRegex(batch, r"\b(accept|drop|reject|queue|log|return|redirect|mark|payload)\b")
            for line in batch.splitlines():
                if line.startswith("add rule"):
                    self.assertIn(" counter comment ", line)
        for family, target, origin in ((4, "10.77.0.1", "127.0.0.1"), (6, "fd20::1", "::1")):
            for call, device, outbound, inbound in ((client, "lab0", "oifname", "iifname"),
                                                      (server, "lab1", "iifname", "oifname")):
                batch = call.kwargs["input"]
                self.assertIn(f'{outbound} "{device}" meta nfproto ipv{family} udp dport 51820 udp length 156', batch)
                self.assertIn(f'{inbound} "{device}" meta nfproto ipv{family} udp sport 51820 udp length 100', batch)
            proto = "ip" if family == 4 else "ip6"
            for call, device, address, reply in ((client, "velum0", target, "iifname"),
                                                   (server, "lo", origin, "oifname")):
                batch = call.kwargs["input"]
                self.assertIn(f'oifname "{device}" {proto} daddr {address} tcp dport 8080', batch)
                self.assertIn(f'{reply} "{device}" {proto} saddr {address} tcp sport 8080', batch)
                self.assertIn(f'== (syn | ack) counter comment "synAck{family}"', batch)
                self.assertIn(f'== syn counter comment "syn{family}"', batch)
                self.assertIn(f'== ack counter comment "ack{family}"', batch)

    def test_udp_mib_keeps_only_udp_reads_and_errors_with_optional_families(self):
        with tempfile.TemporaryDirectory() as folder:
            net = Path(folder)
            (net / "snmp").write_text(
                "Tcp: InDatagrams\nTcp: 99\n"
                "Udp: NoPorts InDatagrams Unknown InErrors\nUdp: 1 5 99 2\n"
            )
            first = lab.udp_mib(net)
            self.assertEqual(first, {"udp4NoPorts": 1, "udp4InDatagrams": 5, "udp4InErrors": 2})
            (net / "snmp6").write_text(
                "Udp6InDatagrams 10\nUdp6RcvbufErrors 2\nUdp6InCsumErrors 3\nUdp6Other 99\n"
            )
            second = lab.udp_mib(net)
            self.assertEqual(second, {**first, "udp6InDatagrams": 10, "udp6RcvbufErrors": 2,
                                      "udp6InCsumErrors": 3})
            delta = lab.path_delta({"peer": first}, {"peer": second})
            self.assertNotIn("udp6InDatagrams", delta["peer"])
            (net / "snmp").write_text("Udp: broken\n")
            self.assertNotIn("udp4InDatagrams", lab.udp_mib(net))

    def test_packet_windows_exclude_previous_cycles_and_untrusted_fields(self):
        def table(**values):
            packets = dict.fromkeys(lab.path_rules(False), 20)
            packets.update(values, secret=99)
            return json.dumps({"nftables": [
                {"rule": {"comment": name, "expr": [{"counter": {"packets": count, "bytes": 123}}]}}
                for name, count in packets.items()
            ]})

        peer = Mock(pid=42)
        peer.poll.return_value = None
        read = Mock(side_effect=[
            table(), table(),
            table(syn4=21, udp6output=23), table(syn4=21, udp6input=23),
            table(syn4=21, udp6output=25, syn6=22), table(syn4=21, udp6input=25),
        ])
        with patch.dict(lab.lab, require_isolation=Mock(), run=read), \
                patch.object(lab.os, "readlink", side_effect=["peer", "client"] * 3), \
                patch.object(lab, "udp_mib", side_effect=[{"udp6InDatagrams": i} for i in range(6)]) as mib:
            start, first, failed = [lab.path_counts(peer, "peer") for _ in range(3)]
        self.assertEqual(lab.path_delta(start, first)["client"]["udp6output"], 3)
        window = lab.path_delta(first, failed)
        self.assertEqual([call.args[0] for call in mib.call_args_list],
                         [Path("/proc/self/net"), Path("/proc/42/net")] * 3)
        self.assertEqual(window["peer"]["udp6InDatagrams"], 2)
        self.assertEqual(window["client"]["syn4"], 0)
        self.assertEqual(window["client"]["syn6"], 2)
        self.assertEqual(window["peer"]["udp6input"], 2)
        self.assertEqual(window["peer"]["syn6"], 0)
        self.assertNotIn("secret", str(window))
        self.assertNotIn("bytes", str(window))

    def test_handshake_sizes_on_previous_family_cannot_mask_failed_switch(self):
        packets = dict(from4=2, from6=2, to4=2, to6=2, init4=1, init6=1, reply4=1, reply6=1,
                       wrongDestination=0, wrongRequestPath=0)
        for family in (4, 6):
            self.assertIsNone(lab.peer_issue(family, packets))
            for key, reason in (("from", "request"), ("init", "initiation"),
                                ("to", "UDP reply"), ("reply", "response-sized")):
                with self.subTest(family=family, key=key):
                    failed = {**packets, f"{key}{family}": 0}
                    self.assertIn(reason, lab.peer_issue(family, failed))
            self.assertIn("destination", lab.peer_issue(family, dict(packets, wrongDestination=1)))
            self.assertIn("request path", lab.peer_issue(family, dict(packets, wrongRequestPath=1)))


if __name__ == "__main__":
    unittest.main()
