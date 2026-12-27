import json
from pathlib import Path
import runpy
import tempfile
import unittest


module = runpy.run_path(str(Path(__file__).resolve().parents[1] / "review-geosite.py"))
review = module["review"]


class GeoSiteReviewTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name) / "base"
        self.next = Path(tmp.name) / "next"
        for root in (self.base, self.next):
            (root / "geo/geosite").mkdir(parents=True)

    def write(self, root, name="main", **rule):
        path = root / "geo/geosite" / (name + ".json")
        path.write_text(json.dumps({"version": 2, "rules": [rule]}), encoding="utf-8")
        return path

    def test_review_expanded_catalog(self):
        names = module["catalog_names"]("geosite")
        self.assertEqual(len(names), 35)
        self.assertTrue({"category-ads", "win-spy", "playstation", "primevideo", "riot",
                         "roblox", "slack", "viber", "xbox"} <= set(names))
        for root in (self.base, self.next):
            for name in names:
                self.write(root, name, domain=name + ".test")
        self.assertEqual(set(review(self.base, self.next, names)), set(names))

    def test_normalization_and_label_boundaries(self):
        self.write(self.base, domain=["a.test", "A.TEST", "b.a.test", "ba.test"],
                   domain_suffix=["a.Test", "b.a.test"])
        self.write(self.next, domain_suffix="a.test")
        row = review(self.base, self.next, ["main"])["main"]
        self.assertEqual(row["normalized_exact_removed"], 3)
        self.assertEqual(row["lost"], [{"exact": "ba.test", "also_matches": []}])
        self.assertEqual(row["gained"], [])

    def test_expansion_excludes_old_matches_and_flags_first_match_conflicts(self):
        self.write(self.base, domain="example.test", domain_suffix="old.example.test")
        self.write(self.next, domain_suffix="example.test")
        for root in (self.base, self.next):
            self.write(root, "unchanged", domain=["example.test", "a.old.example.test"])
            self.write(root, "shared", domain_suffix="example.test")
            self.write(root, "subset", domain="new.example.test")
        names = ["main", "unchanged", "shared", "subset"]
        gained = [{"suffix": "example.test", "except_exact": ["example.test"],
                   "except_suffix": ["old.example.test"], "overlaps": ["shared", "subset"]}]
        self.assertEqual(review(self.base, self.next, names)["main"]["gained"], gained)
        self.assertEqual(review(self.next, self.base, names)["main"]["lost"], gained)

    def test_regex_order_requires_review_and_new_expressions_stop_comparison(self):
        self.write(self.base, domain_regex=["^one$", "^two$"])
        self.write(self.next, domain_regex=["^two$", "^one$"])
        row = review(self.base, self.next, ["main"])["main"]
        self.assertTrue(row["regex_order_changed"])
        self.assertEqual(row["gained"], [])
        self.write(self.next, domain_regex=["^one$", ".*"])
        with self.assertRaisesRegex(ValueError, "regex"):
            review(self.base, self.next, ["main"])

    def test_invalid_or_missing_data_cannot_look_like_a_removal(self):
        self.write(self.base, domain="a.test")
        with self.assertRaises(ValueError):
            review(self.base, self.next, ["main"])
        for name in ("*.test", "bad.test.", "1.2.3.4", "K.test", "-a.test", "a..test"):
            self.write(self.next, domain=name)
            with self.assertRaises(ValueError):
                review(self.base, self.next, ["main"])
        path = self.write(self.next, domain="a.test")
        path.write_text('{"version":2,"version":2,"rules":[{"domain":"a.test"}]}', encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "duplicate"):
            review(self.base, self.next, ["main"])


if __name__ == "__main__":
    unittest.main()
