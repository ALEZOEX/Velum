#!/usr/bin/env python3
"""Offline coverage checks for the GeoIP snapshot reviewer."""
import importlib.util
from ipaddress import ip_network
from pathlib import Path
import tempfile
import unittest


spec = importlib.util.spec_from_file_location('review', Path(__file__).resolve().parents[1] / 'review-geoip.py')
review = importlib.util.module_from_spec(spec)
spec.loader.exec_module(review)


def nets(*values):
    return [ip_network(v) for v in values]


class CoverageTest(unittest.TestCase):
    def test_review_includes_all_current_geoip_sets(self):
        names = review.catalog_names("geoip")
        self.assertEqual(len(names), 12)
        self.assertIn("twitter", names)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / "geo/geoip"
            folder.mkdir(parents=True)
            for name in names:
                (folder / (name + ".json")).write_text(
                    '{"version":2,"rules":[{"ip_cidr":["192.0.2.0/24"]}]}', encoding="utf-8")
            self.assertEqual(set(review.review(root, root)),
                             {f"{name}/IPv{v}" for name in names for v in (4, 6)})
            (folder / "twitter.json").unlink()
            with self.assertRaises(FileNotFoundError):
                review.review(root, root)

    def test_catalog_layout_changes_cannot_silently_drop_a_set(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "catalog.go"
            pin = '{Entry{"geoip:one", Version, "digest", 10, 1}, "probe", nil},'
            for extra in (pin, 'otherSource,', pin.replace("one", "../bad"), pin + pin):
                with self.subTest(extra=extra), self.assertRaises(ValueError):
                    path.write_text("var catalog = [...]source{\n" + pin + "\n" + extra + "\n}\n")
                    review.catalog_names("geoip", path)

    def test_duplicates_overlap_and_reaggregation(self):
        old = nets('8.0.0.0/24', '8.0.0.0/25', '8.0.0.0/24')
        new = nets('8.0.0.128/25', '8.0.0.0/25')
        result = review.compare(4, old, new)
        self.assertEqual((256, 256, 0, 0), tuple(result[k] for k in ('old', 'new', 'added', 'removed')))

    def test_equal_totals_can_hide_a_change(self):
        old = nets('2001:4860::/32')
        new = nets('2001:4860:8000::/33', '2001:4861::/33')
        result = review.compare(6, old, new)
        self.assertEqual(result['added'], 2**95)
        self.assertEqual(result['removed'], 2**95)
        self.assertEqual(result['added_cidrs'], ['2001:4861::/33'])
        self.assertEqual(result['removed_cidrs'], ['2001:4860::/33'])

    def test_watch_intersection_interior_and_last_address(self):
        result = review.compare(4, nets('8.0.0.0/6'), nets('255.255.255.255/32'))
        self.assertEqual(result['watch_old_cidrs'], ['10.0.0.0/8'])
        self.assertEqual(result['watch_new'], 1)
        self.assertEqual(result['removed_cidrs'], ['8.0.0.0/6'])
        result = review.compare(6, [], nets('::/128', 'ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff/128'))
        self.assertEqual(result['watch_new'], 2)
        self.assertEqual(result['added_cidrs'][0], '::/128')

    def test_read_requires_a_single_unambiguous_rule(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'test.json'
            data = '{"version":2,"rules":[{"ip_cidr":["8.0.0.0/8","2001:4860::/32"]}]}'
            path.write_text(data)
            self.assertEqual(review.read(path), {4: nets('8.0.0.0/8'), 6: nets('2001:4860::/32')})
            for bad in (data.replace('2,', '2,"version":3,'),
                        data.replace('8.0.0.0', '8.1.0.0'),
                        data.replace('"ip_cidr"', '"invert":true,"ip_cidr"'),
                        data.replace(']}]}', ']},{}]}')):
                with self.subTest(bad=bad), self.assertRaises(ValueError):
                    path.write_text(bad)
                    review.read(path)


if __name__ == '__main__':
    unittest.main()
