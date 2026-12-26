"""Offline checks for the WireGuard namespace wrapper and peer diagnostics."""

import contextlib
import importlib.util
import io
from pathlib import Path
import unittest
from unittest.mock import patch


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
