"""Read only the active pins used by the offline GeoIP and GeoSite reviewers."""
from pathlib import Path
import re


CATALOG = Path(__file__).resolve().parents[1] / "daemon/geodata/catalog.go"


def catalog_names(kind, path=CATALOG):
    # Fail on a layout change instead of returning a partial report. Ignore
    # historical pins and examples outside the current catalog declaration.
    source = path.read_text(encoding="utf-8")
    blocks = re.findall(r"^var catalog = \[\.\.\.\]source\{\n(.*?)^\}$", source, re.M | re.S)
    if len(blocks) != 1:
        raise ValueError("unrecognized GeoIP/GeoSite catalog declaration")
    names = {"geoip": set(), "geosite": set()}
    for line in blocks[0].splitlines():
        row = re.fullmatch(r'\s*\{Entry\{"(geoip|geosite):([a-z0-9-]+)", [^{}]+\}, [^{}]+\},', line)
        if not row:
            raise ValueError("unrecognized GeoIP/GeoSite catalog row")
        family, name = row.groups()
        if name in names[family]:
            raise ValueError(f"duplicate catalog ID: {family}:{name}")
        names[family].add(name)
    if not names[kind]:
        raise ValueError(f"empty {kind} catalog")
    return sorted(names[kind])
