"""Offline v2 profiles.json fixture for a disposable Velum desktop home."""

import json
from tempfile import NamedTemporaryFile
from pathlib import Path
from urllib.parse import quote


def stable_id(value):
    # Match stableId in app/lib/models.dart.
    result = 0xcbf29ce484222325
    for byte in value.encode():
        result = ((result ^ byte) * 0x100000001b3) & 0xffffffffffffffff
    return f'{result:016x}'


def xray_feed():
    """Unconverted JSON for the real paste and preview path."""
    return json.dumps([
        dict(remarks=f'Offline {index:03}', protocol='vless',
             settings=dict(address=f'node{index}.invalid', port=443,
                           id=f'00000000-0000-4000-8000-{index:012}'),
             streamSettings=dict(network='xhttp' if index % 2 else 'tcp', security='tls'))
        for index in range(1, 195)
    ])


def library():
    subscriptions = []
    profiles = []
    for title, count in [('Atlas', 6), ('Boreal', 180), ('Cedar', 4), ('Delta', 4)]:
        url = f'https://{title.lower()}.invalid/list'
        source = 'sub-' + stable_id(url)
        subscription = dict(id=source, title=title, url=url, autoUpdate=False)
        # imports.dart converts Xray JSON outbounds into ordinary profile URIs.
        if title == 'Boreal':
            subscription['importFormat'] = 'xray'
        subscriptions.append(subscription)
        for index in range(1, count + 1):
            name = f'{title} {index:03}'
            host = f'node{index}.{title.lower()}.invalid'
            uuid = f'00000000-0000-4000-8000-{len(profiles) + 1:012}'
            if title == 'Delta':
                endpoint = f'socks5://{host}:1080'
            elif title == 'Cedar' or (title == 'Atlas' and index == 2):
                endpoint = f'trojan://fixture@{host}:443?security=tls'
            else:
                network = 'xhttp' if title == 'Boreal' and index % 2 else 'tcp'
                endpoint = f'vless://{uuid}@{host}:443?type={network}&security=tls&encryption=none'
            uri = endpoint + '#' + quote(name)
            profiles.append(dict(id=stable_id(f'{source}|{uri}'), uri=uri,
                                 subscriptionId=source, name=name, favorite=False))
    return dict(version=2, profiles=profiles, subscriptions=subscriptions,
                selected=0, settings={'autoConnect': False}, exclusions='')


def seed(path):
    """Run after closing Velum in the isolated GUI test home."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_symlink() or path.name != 'profiles.json':
        raise ValueError('Expected a regular profiles.json test path')
    if path.exists():
        previous = json.loads(path.read_text())
        if previous.get('profiles') != [] or previous.get('subscriptions') != []:
            raise ValueError('Expected empty library after CRUD')
    with NamedTemporaryFile(mode='w', dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            json.dump(library(), stream)
            stream.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def matches(path, selected_name):
    """Allow extra defaults written by the client and a reordered library."""
    try:
        actual = json.loads(Path(path).read_text())
        expected = library()
        if actual['version'] != 2:
            return False
        for key in ('profiles', 'subscriptions'):
            rows = actual[key]
            if len(rows) != len(expected[key]):
                return False
            by_id = {row['id']: row for row in rows}
            for row in expected[key]:
                if not row.items() <= by_id[row['id']].items():
                    return False
        selected = actual['selected']
        return (type(selected) is int and selected >= 0 and
                actual['profiles'][selected]['name'] == selected_name)
    except (OSError, ValueError, TypeError, KeyError, IndexError):
        return False
