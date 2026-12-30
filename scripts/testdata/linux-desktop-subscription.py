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


ORIGINAL_TARGET = '/velum?token=lab%2Btest%3D&sig=synthetic'
ORIGINAL_URL = PROVIDER['HTTPS']['URL'].removesuffix('/velum') + ORIGINAL_TARGET


class NoTitle:
    def send_header(self, keyword, value):
        if keyword.lower() != 'profile-title':
            super().send_header(keyword, value)


class OriginalProvider(NoTitle, PROVIDER['FULL']['Provider']):
    def do_GET(self):
        self.server.expected_path = ORIGINAL_TARGET
        super().do_GET()


class AliasProvider(NoTitle, PROVIDER['FULL']['AutomaticProvider']):
    pass


def alias_feed(lab, live_feed):
    (status, data, encoding), full = live_feed
    metadata = (b'#profile-title: base64:VmVsdW1MYWI=\n'
                b'#profile-update-interval: 12\n'
                b'#subscription-userinfo: upload=1; download=2; total=100\n')
    lab['PROVIDER']['FULL']['AutomaticProvider'] = AliasProvider
    return (status, base64.b64encode(metadata + base64.b64decode(data)), encoding), full


def responses():
    short, (status, data, header) = PROVIDER['responses']('epicgames')
    rows = json.loads(data)
    rows[0]['remarks'] = GROUP
    return short, (status, json.dumps(rows, ensure_ascii=False, indent=2).encode(), header)


def original_json(lab, live_feed):
    """Configure this isolated HTTPS fixture before it starts listening."""
    _, full = responses() if live_feed is None else live_feed
    if not 2**20 < len(full[1]) < 2**23:
        raise ValueError('unexpected original JSON size')
    lab['PROVIDER']['FULL']['AutomaticProvider'] = OriginalProvider
    # peers uses live_feed presence to decide whether to prepare TUN.
    if live_feed is None:
        lab['LAB']['responses'] = lambda: (full,)
        return ORIGINAL_URL, None
    return ORIGINAL_URL, (full,)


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


def matches(path, url, *, approved=False, links=LINKS, auto_probe=False, alias_refresh=False,
            renamed_refresh=False, inline_metadata=False):
    """Check a fresh lab store, including the per-provider approval boundary."""
    try:
        state = json.loads(path.read_bytes())
        sub, = state['subscriptions']
        if inline_metadata and not alias_refresh:
            if (sub['intervalMinutes'] != 720 or sub['autoUpdate'] is not False
                    or (sub['upload'], sub['download'], sub['total']) != (1, 2, 100)
                    or sub.get('expires') is not None):
                return False
        rows = state['profiles']
        members = sub['autoTransports']
        candidates = links[:-1] if auto_probe else links
        if alias_refresh:
            # One extra standalone name, still one Auto digest per transport.
            candidates = [candidates[0], *candidates[2:]]
        expected = DIGESTS if candidates is LINKS else {
            hashlib.sha256(link.partition('#')[0].encode()).hexdigest() for link in candidates}
        settings = state['settings']
        return (
            isinstance(sub['id'], str) and bool(sub['id'])
            and (not (alias_refresh or renamed_refresh) or (type(state['selected']) is int
                 and state['selected'] == 2 and not sub.get('error')))
            and sub['url'] == url and sub['title'] == ('10.0.2.2' if url == ORIGINAL_URL else 'VelumLab')
            and sub.get('fullXray', False) is (url != ORIGINAL_URL)
            and sub.get('originalOnly', False) is False
            and sub['importFormat'] == 'xray' and not sub.get('unsupportedRouting')
            and sub['suggestedRouting'] == POLICY
            and (sub.get('approvedRouting') == POLICY if approved else 'approvedRouting' not in sub)
            and isinstance(members, list) and len(members) == len(candidates)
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
