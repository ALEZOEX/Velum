#!/usr/bin/env python3
"""Build a personal offline ZIP from geoexport --bundle --all and a local license."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import posixpath
import re
import zipfile


ROOT = Path(__file__).resolve().parents[1]
CATALOG_SIZE = 47
LICENSE_SHA = '3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986'
PROFILES = {
    'docs/examples/routing/ru-direct.json': (),
    'docs/examples/routing/games-proxy-ru-direct.json': ('steam', 'epicgames'),
    'docs/examples/routing/five-games-proxy-ru-direct.json': (
        'epicgames', 'steam', 'riot', 'xbox', 'playstation'),
}
FILES = (
    'LICENSE', 'NOTICE', 'docs/help/geo-quickstart-ru.md', 'docs/examples/routing/README.md',
    *PROFILES,
)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def catalog():
    source = (ROOT / 'daemon/geodata/catalog.go').read_text(encoding='utf-8')
    revision, = re.findall(r'^\s*Version\s*= "([0-9a-f]{40})"$', source, re.M)
    block, = re.findall(r'^var catalog = \[\.\.\.\]source\{\n(.*?)^\}$', source, re.M | re.S)
    pins = {}
    for line in block.splitlines():
        row = re.fullmatch(r'\s*\{Entry\{"((?:geoip|geosite):[a-z0-9-]+)", Version, '
                           r'"([0-9a-f]{64})", [0-9]+, [0-9]+\}, [^{}]+\},', line)
        if not row:
            raise ValueError('Unrecognized catalog row')
        name, sha = row.groups()
        if name in pins or sha in pins.values():
            raise ValueError('Duplicate catalog ID or SHA-256')
        pins[name] = sha
    if len(pins) != CATALOG_SIZE:
        raise ValueError(f'Expected {CATALOG_SIZE} active catalog entries')
    return revision, pins


def verify_bundle(path, pins):
    with path.open('rb') as stream:
        raw = stream.read(2**21 + 1)
    if len(raw) > 2**21:
        raise ValueError('Bundle exceeds 2 MiB')
    items = json.loads(raw.decode('utf-8'))
    if not isinstance(items, list) or len(items) != len(pins) + 1 or items[0] != 'velum-geo-v1':
        raise ValueError('Expected a complete velum-geo-v1 bundle')
    # --all uses catalog order. Each item contains source text without an ID.
    for (name, sha), item in zip(pins.items(), items[1:]):
        if not isinstance(item, str) or digest(item.encode('utf-8')) != sha:
            raise ValueError(f'Wrong SHA-256 for {name}')
    # Match Go json.Marshal, including HTML escapes. Reject hidden whitespace.
    encoded = json.dumps(items, ensure_ascii=False, separators=(',', ':'))
    for char in '&<>\u2028\u2029':
        encoded = encoded.replace(char, f'\\u{ord(char):04x}')
    if encoded.encode('utf-8') != raw:
        raise ValueError('Expected canonical geoexport encoding')
    return raw


def offline_file(name):
    data = (ROOT / name).read_bytes()
    if not name.endswith('.md'):
        return data

    # Keep checklists readable without a checkout. For references outside
    # the archive, retain the label instead of shipping a broken link.
    def link(match):
        destination = match[2].partition('#')[0]
        path = posixpath.normpath(posixpath.join(posixpath.dirname(name), destination))
        return match[0] if path in FILES else match[1]

    return re.sub(r'\[([^\]]+)\]\(([^)]+)\)', link, data.decode()).encode()


def verify_profiles(files, pins):
    def unique_fields(pairs):
        fields = dict(pairs)
        if len(pairs) != len(fields):
            raise ValueError('Duplicate routing profile field')
        return fields

    for name, sites in PROFILES.items():
        rules = [{'type': 'geosite', 'value': site, 'action': 'proxy'} for site in sites]
        rules.append({'type': 'geoip', 'value': 'ru', 'action': 'direct'})
        for rule in rules:
            dependency = f"{rule['type']}:{rule['value']}"
            if dependency not in pins:
                raise ValueError(f'{name} requires {dependency}')
        profile = json.loads(files[name].decode('utf-8'), object_pairs_hook=unique_fields)
        if (not isinstance(profile, dict) or set(profile) != {'format', 'name', 'routeMode', 'rules'}
                or not isinstance(profile['name'], str) or not profile['name'].strip()
                or profile['format'] != 'velum-routing' or profile['routeMode'] != 'rules'
                or profile['rules'] != rules):
            raise ValueError(f'Unexpected routing profile in {name}')


def package(bundle, upstream_license, output):
    revision, pins = catalog()
    data = verify_bundle(bundle, pins)
    with upstream_license.open('rb') as stream:
        license_text = stream.read(128 * 1024)
    if digest(license_text) != LICENSE_SHA:
        raise ValueError('Unexpected MetaCubeX license SHA-256')
    files = {name: offline_file(name) for name in FILES}
    verify_profiles(files, pins)
    files['velum-geo-bundle.json'] = data
    files['MetaCubeX-LICENSE.txt'] = license_text
    files['README.md'] = f"""# Velum Geo для личной проверки

Распакуйте архив. Отключитесь и импортируйте velum-geo-bundle.json в разделе «Геобазы».
См. [инструкцию для Android](docs/help/geo-quickstart-ru.md) и
[сравнение трёх профилей](docs/examples/routing/README.md).
Все три профиля допускают прямые подключения с вашего IP к адресам GeoIP RU.

[Источник {len(pins)} наборов](https://github.com/MetaCubeX/meta-rules-dat/tree/{revision}/geo)
и [лицензия MetaCubeX](https://github.com/MetaCubeX/meta-rules-dat/blob/master/LICENSE).
LICENSE и NOTICE относятся к Velum. Перед распространением проверьте условия
использования исходных данных.
""".encode('utf-8')
    files['SHA256SUMS'] = ''.join(
        f'{digest(files[name])}  {name}\n' for name in sorted(files)
    ).encode('ascii')
    archive = io.BytesIO()
    with zipfile.ZipFile(archive, 'w') as target:
        for name in sorted(files):
            target.writestr(zipfile.ZipInfo(name), files[name], compress_type=zipfile.ZIP_DEFLATED)
    with output.open('xb') as stream:
        stream.write(archive.getbuffer())


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', required=True, type=Path)
    parser.add_argument('--upstream-license', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    try:
        package(args.bundle, args.upstream_license, args.output)
    except (OSError, ValueError, RecursionError) as error:
        parser.exit(1, f'Geo packaging failed: {error}\n')
