#!/usr/bin/env python3
"""Compare local snapshot roots (each containing geo/geosite/*.json).

Run alongside TestGeoSnapshotDiff for pin, probe and regex allowlist checks.
This read-only report compares literal coverage. Regexes may mask
differences and are never executed. Profile order decides the first match.
"""
import argparse
import json
from pathlib import Path
import re
from typing import NamedTuple


class Coverage(NamedTuple):
    exact: set[str]
    suffix: set[str]

    def matches(self, name):
        return name in self.exact or covered(name, self.suffix)


def covered(name, suffixes):
    while name:
        if name in suffixes:
            return True
        name = name.partition(".")[2]
    return False


def normalize(name):
    # Mirror daemon/geodata.domain, including ASCII-only punycode input.
    if (len(name) > 253 or not re.search("[a-zA-Z]", name)
            or any(not re.fullmatch(r"[a-zA-Z0-9-]{1,63}", label)
                   or label.startswith("-") or label.endswith("-")
                   for label in name.split("."))):
        raise ValueError("invalid domain")
    return name.lower()


def unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate key")
    return result


def read_rule(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("expected regular file")
    with path.open("rb") as stream:
        raw = stream.read((2 << 20) + 1)
    if len(raw) > 2 << 20:
        raise ValueError("file too large")
    doc = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object)
    if (not isinstance(doc, dict) or doc.keys() != {"version", "rules"}
            or type(doc["version"]) is not int or doc["version"] not in (2, 3)
            or not isinstance(doc["rules"], list) or len(doc["rules"]) != 1):
        raise ValueError("expected a single version 2 or 3 rule")
    rule = doc["rules"][0]
    if not isinstance(rule, dict) or not rule or rule.keys() - {"domain", "domain_suffix", "domain_regex"}:
        raise ValueError("unsupported rule")
    count = 0
    for key, values in rule.items():
        if isinstance(values, str):
            values = rule[key] = [values]
        if not isinstance(values, list) or not values or not all(isinstance(v, str) and v for v in values):
            raise ValueError("invalid rule values")
        count += len(values)
    if count > 65536:
        raise ValueError("too many entries")
    exact = set(map(normalize, rule.get("domain", [])))
    suffix = set(map(normalize, rule.get("domain_suffix", [])))
    return doc["version"], rule.get("domain_regex", []), Coverage(exact, suffix)


def minimal(rule):
    return Coverage(
        {x for x in rule.exact if not covered(x, rule.suffix)},
        {x for x in rule.suffix if not covered(x.partition(".")[2], rule.suffix)},
    )


def within(name, root):
    return name == root or name.endswith("." + root)


def difference(left, right, peers):
    """Describe left minus right, retaining holes in widened/narrowed trees."""
    changes = []
    for name in sorted(left.exact):
        if not right.matches(name):
            changes.append({"exact": name, "also_matches": sorted(
                key for key, other in peers.items() if other.matches(name))})
    for root in sorted(left.suffix):
        if covered(root, right.suffix):
            continue
        overlap = []
        for key, other in peers.items():
            if covered(root, other.suffix) or any(
                within(x, root) and not covered(x, right.suffix) for x in other.suffix
            ) or any(within(x, root) and not right.matches(x) for x in other.exact):
                overlap.append(key)
        changes.append({
            "suffix": root,
            "except_exact": sorted(x for x in right.exact if within(x, root)),
            "except_suffix": sorted(x for x in right.suffix if within(x, root)),
            "overlaps": sorted(overlap),
        })
    return changes


def review(base, candidate, names):
    before, after, report = {}, {}, {}
    for name in sorted(names):
        try:
            v1, regex1, a = read_rule(base / "geo/geosite" / (name + ".json"))
            v2, regex2, b = read_rule(candidate / "geo/geosite" / (name + ".json"))
            if v1 != v2 or sorted(regex1) != sorted(regex2):
                raise ValueError("format or regex list changed")
        except (ValueError, OSError, RecursionError) as error:
            raise ValueError(f"{name}: {error}") from error
        before[name], after[name] = minimal(a), minimal(b)
        report[name] = {
            "normalized_exact_added": len(b.exact - a.exact),
            "normalized_exact_removed": len(a.exact - b.exact),
            "normalized_suffix_added": len(b.suffix - a.suffix),
            "normalized_suffix_removed": len(a.suffix - b.suffix),
            "regex_count": len(regex1),
            "regex_order_changed": regex1 != regex2,
        }
    for name, row in report.items():
        row["gained"] = difference(after[name], before[name],
                                   {k: v for k, v in after.items() if k != name})
        row["lost"] = difference(before[name], after[name],
                                 {k: v for k, v in before.items() if k != name})
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()
    catalog = Path(__file__).resolve().parents[1] / "daemon/geodata/catalog.go"
    try:
        # Select only the GeoSite files Velum ships metadata for, never GeoIP.
        names = set(re.findall(r'"geosite:([a-z0-9-]+)"', catalog.read_text(encoding="utf-8")))
        if len(names) != 26:
            raise ValueError("review the changed GeoSite catalog before comparing snapshots")
        rows = review(args.base, args.candidate, names)
    except (OSError, ValueError) as error:
        parser.error(str(error))
    print(json.dumps({"literal_coverage_only": True, "first_match_wins": True,
                      "sets": rows}, indent=2))


if __name__ == "__main__":
    main()
