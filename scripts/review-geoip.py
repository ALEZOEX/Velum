#!/usr/bin/env python3
"""Compare local snapshot roots containing geo/geoip/*.json, without approving pins.

Counts are unique addresses per dataset and family, including network endpoints.
The special-use watchlist is a review aid, not a routability or ownership test.
"""
import argparse
from collections import defaultdict
import ipaddress as ip
import json
import runpy
from pathlib import Path


catalog_names = runpy.run_path(str(Path(__file__).resolve().with_name("review_catalog.py")))["catalog_names"]
WATCH = [ip.ip_network(s) for s in """
    0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16
    172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 192.31.196.0/24 192.52.193.0/24
    192.88.99.0/24 192.168.0.0/16 192.175.48.0/24 198.18.0.0/15
    198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4
    ::/3 2001::/23 2001:db8::/32 2002::/16 2620:4f:8000::/48 3fff::/20
    4000::/2 8000::/1
""".split()]


def unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate JSON key")
    return obj


def read(path):
    if path.stat().st_size > 2 << 20:
        raise ValueError(f"{path}: oversized file")
    data = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique)
    if not (isinstance(data, dict) and data.keys() == {"version", "rules"}
            and type(data["version"]) is int and data["version"] in (2, 3)
            and isinstance(data["rules"], list) and len(data["rules"]) == 1):
        raise ValueError(f"{path}: expected one rule in version 2 or 3")
    rule = data["rules"][0]
    if not (isinstance(rule, dict) and rule.keys() == {"ip_cidr"}
            and isinstance(rule["ip_cidr"], list) and 1 <= len(rule["ip_cidr"]) <= 65536):
        raise ValueError(f"{path}: expected a nonempty ip_cidr list")
    result = {4: [], 6: []}
    for value in rule["ip_cidr"]:
        if not isinstance(value, str) or "%" in value or "/" not in value:
            raise ValueError(f"{path}: expected an unscoped CIDR")
        net = ip.ip_network(value)
        if str(net) != value or not net.prefixlen:
            raise ValueError(f"{path}: noncanonical CIDR or default route")
        result[net.version].append(net)
    return result


def compare(version, old, new):
    # Sweep half-open intervals. Depth handles duplicates and nested prefixes.
    events = defaultdict(lambda: [0, 0, 0])
    for column, nets in enumerate((old, new, WATCH)):
        for net in nets:
            if net.version == version:
                start = int(net.network_address)
                events[start][column] += 1
                events[start + net.num_addresses][column] -= 1

    depth = [0, 0, 0]
    previous = 0
    totals = [0, 0]
    changes = {"added": [], "removed": [], "watch_old": [], "watch_new": []}
    for end, delta in sorted(events.items()):
        before, after, watched = map(bool, depth)
        totals[0] += before * (end - previous)
        totals[1] += after * (end - previous)
        for key, active in (("added", after and not before),
                            ("removed", before and not after),
                            ("watch_old", watched and before),
                            ("watch_new", watched and after)):
            if active:
                spans = changes[key]
                if spans and spans[-1][1] == previous:
                    spans[-1][1] = end
                else:
                    spans.append([previous, end])
        depth = [a + b for a, b in zip(depth, delta)]
        previous = end

    address = ip.IPv4Address if version == 4 else ip.IPv6Address
    report = dict(old=totals[0], new=totals[1])
    for key, spans in changes.items():
        report[key] = sum(b - a for a, b in spans)
        report[key + "_cidrs"] = [str(n) for a, b in spans
                                  for n in ip.summarize_address_range(address(a), address(b - 1))]
    return report


def review(old, new):
    rows = {}
    for name in catalog_names("geoip"):
        path = Path("geo/geoip") / (name + ".json")
        before, after = read(old / path), read(new / path)
        for v in (4, 6):
            rows[f"{name}/IPv{v}"] = compare(v, before[v], after[v])
    return rows


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("old", type=Path)
    parser.add_argument("new", type=Path)
    parser.add_argument("--details", action="store_true", help="include exact CIDRs as JSON")
    args = parser.parse_args()
    try:
        rows = review(args.old, args.new)
    except (OSError, ValueError, RecursionError) as error:
        parser.error(str(error))
    if args.details:
        print(json.dumps(rows, indent=2))
    else:
        columns = "old new added removed watch_old watch_new".split()
        print("dataset", *columns)
        for label, row in rows.items():
            print(label, *(row[k] for k in columns))
