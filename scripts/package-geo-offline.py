#!/usr/bin/env python3
"""Build a personal offline ZIP from geoexport --bundle --all and a local license."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import zipfile


ROOT = Path(__file__).resolve().parents[1]
LICENSE_SHA = '3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986'
FILES = (
    'LICENSE', 'NOTICE', 'docs/geodata.md', 'docs/examples/routing/README.md',
    'docs/examples/routing/ru-direct.json',
    'docs/examples/routing/games-proxy-ru-direct.json',
    'docs/examples/routing/five-games-proxy-ru-direct.json',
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
    if len(pins) != 45:
        raise ValueError('Expected 45 active catalog entries')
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


def package(bundle, upstream_license, output):
    revision, pins = catalog()
    data = verify_bundle(bundle, pins)
    license_text = upstream_license.read_bytes()
    if digest(license_text) != LICENSE_SHA:
        raise ValueError('Unexpected MetaCubeX license SHA-256')
    files = {name: (ROOT / name).read_bytes() for name in FILES}
    files['velum-geo-bundle.json'] = data
    files['MetaCubeX-LICENSE.txt'] = license_text
    files['README.md'] = f"""# Velum Geo для личной проверки

Распакуйте архив. Отключитесь и импортируйте velum-geo-bundle.json в разделе
«Маршрутизация → Геобазы». Инструкции и примеры — в [README](docs/examples/routing/README.md).
Все три профиля допускают прямые подключения с вашего IP к адресам GeoIP RU.

[Источник 45 наборов](https://github.com/MetaCubeX/meta-rules-dat/tree/{revision}/geo)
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
            target.writestr(zipfile.ZipInfo(name), files[name])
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
