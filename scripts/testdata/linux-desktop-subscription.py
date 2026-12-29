"""Offline replies and profiles.json checks for the Linux desktop lab."""
import base64
import hashlib
import json
from pathlib import Path
import runpy
from urllib.parse import parse_qsl, urlencode, urlsplit

PROVIDER = runpy.run_path(str(Path(__file__).parents[1] / 'test-android-provider-routing.py'))
POLICY = PROVIDER['expected_policy']('epicgames')
GROUP = 'VelumLab | Авто'


def responses():
    short, (status, data, header) = PROVIDER['responses']('epicgames')
    rows = json.loads(data)
    rows[0]['remarks'] = GROUP
    return short, (status, json.dumps(rows, ensure_ascii=False, indent=2).encode(), header)


def _expected():
    short, full = responses()
    links = base64.b64decode(short[1]).decode().splitlines()
    auto, *nodes = json.loads(full[1])
    # Desktop emits mode before path and host. Auto hashes the literal URI.
    desktop = []
    for index, node in enumerate(nodes, 1):
        template = links[(index - 1) % 4]
        query = dict(parse_qsl(urlsplit(template).query))
        query['sni'] = f'front{index}.invalid'
        if 'mode' in query:
            query['path'] = query.pop('path')
            query['host'] = query.pop('host')
        desktop.append(f"{template.partition('?')[0]}?{urlencode(query)}#{node['remarks']}")
    fields = PROVIDER['FULL']['link_fields']
    assert list(map(fields, links)) == list(map(fields, desktop[:4]))
    assert len(auto['outbounds']) == len(desktop) + 2
    return desktop


LINKS = _expected()
DIGESTS = {hashlib.sha256(link.partition('#')[0].encode()).hexdigest() for link in LINKS}
SETTINGS = dict(routeMode='global', routeProfile='Основной', rules=[], routeProfiles=[],
                dns='https://1.1.1.1/dns-query', directDns='local')


def matches(path, url, *, approved=False, links=LINKS):
    """Check a fresh lab store, including the per-provider approval boundary."""
    try:
        state = json.loads(path.read_bytes())
        sub, = state['subscriptions']
        rows = state['profiles']
        members = sub['autoTransports']
        expected = DIGESTS if links is LINKS else {
            hashlib.sha256(link.partition('#')[0].encode()).hexdigest() for link in links}
        settings = state['settings']
        return (
            isinstance(sub['id'], str) and bool(sub['id'])
            and sub['url'] == url and sub['title'] == 'VelumLab'
            and sub['fullXray'] is True and sub['importFormat'] == 'xray' and not sub.get('unsupportedRouting')
            and sub['suggestedRouting'] == POLICY
            and (sub.get('approvedRouting') == POLICY if approved else 'approvedRouting' not in sub)
            and isinstance(members, list) and len(members) == len(links)
            and sub.get('autoTitle') == GROUP
            and set(members) == expected
            and isinstance(rows, list) and len(rows) == len(links)
            and all(row['subscriptionId'] == sub['id'] and row['uri'] == link
                    and row['name'] == link.partition('#')[2]
                    for row, link in zip(rows, links))
            and all(settings[key] == value for key, value in SETTINGS.items())
        )
    except (OSError, ValueError, TypeError, KeyError, RecursionError):
        return False
