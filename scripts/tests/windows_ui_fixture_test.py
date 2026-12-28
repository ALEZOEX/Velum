import json
from pathlib import Path
import subprocess
import sys
import unittest
from urllib.parse import parse_qs, urlsplit
from uuid import UUID


class WindowsFixtureTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        script = Path(__file__).resolve().parents[1] / "testdata/windows_ui_fixture.py"
        output = subprocess.check_output([sys.executable, "-IB", str(script)], timeout=10)
        cls.doc = json.loads(output.decode("ascii"))
        cls.rows = cls.doc["profiles"]

    def test_selection_and_groups(self):
        self.assertEqual(self.doc["version"], 2)
        self.assertEqual(self.doc["selected"], 0)
        self.assertEqual(len(self.rows), 194)
        self.assertEqual(len({row["id"] for row in self.rows}), 194)
        providers = self.doc["subscriptions"]
        ids = [sub["id"] for sub in providers]
        self.assertEqual(len(providers), 4)
        self.assertEqual(len(set(ids)), 4)
        self.assertEqual(providers[0]["title"], "VelumProvider1")
        self.assertEqual([row["subscriptionId"] for row in self.rows],
                         [ids[0]] * 50 + [ids[1]] * 48 + [ids[2]] * 48 + [ids[3]] * 48)
        self.assertEqual([row["name"] for row in self.rows[:2]],
                         ["VelumFixtureA", "VelumFixtureB"])
        self.assertEqual(self.rows[50]["name"], "VelumFixtureC")
        self.assertEqual([row["name"] for row in self.rows if row["favorite"]],
                         ["VelumFixtureC"])

    def test_offline_xray(self):
        self.assertEqual(self.doc["settings"], dict.fromkeys(
            ["autoConnect", "reconnect", "systemProxy", "autostart",
             "geoAutoUpdate", "minimizeToTray"], False))
        for sub in self.doc["subscriptions"]:
            self.assertIs(sub["autoUpdate"], False)
            self.assertEqual(sub["importFormat"], "xray")
            url = urlsplit(sub["url"])
            self.assertEqual((url.scheme, url.hostname), ("https", "127.0.0.1"))
        transports = set()
        ports = set()
        for row in self.rows:
            uri = urlsplit(row["uri"])
            self.assertEqual((uri.scheme, uri.hostname), ("vless", "127.0.0.1"))
            self.assertEqual(str(UUID(uri.username)), uri.username)
            self.assertEqual(uri.fragment, row["name"])
            query = parse_qs(uri.query)
            self.assertEqual(query["security"], ["tls"])
            transports.update(query["type"])
            self.assertTrue(0 < uri.port <= 65535)
            ports.add(uri.port)
        self.assertEqual(transports, {"tcp", "xhttp"})
        self.assertEqual(len(ports), len(self.rows))


if __name__ == "__main__":
    unittest.main()
