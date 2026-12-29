"""Offline desktop persistence samples for the Linux lab feed."""
import base64
import hashlib
import io
from types import SimpleNamespace
import json
from pathlib import Path
import runpy
import tempfile
import unittest

LAB = runpy.run_path(str(Path(__file__).parents[1] / 'testdata/linux-desktop-subscription.py'))
URL = 'https://127.0.0.1:41234/velum'


def profile(node):
    proxy = node['outbounds'][0]
    endpoint, = proxy['settings']['vnext']
    user, = endpoint['users']
    stream = proxy['streamSettings']
    name = node['remarks']
    uri = (f"vless://{user['id']}@{endpoint['address']}:{endpoint['port']}"
           f"?type={stream['network']}&security={stream['security']}&encryption=none")
    if stream['network'] == 'tcp':
        config = stream['realitySettings']
        uri += (f"&sni={config['serverName']}&fp={config['fingerprint']}"
                f"&pbk={config['publicKey']}&sid={config['shortId']}")
    else:
        uri += f"&sni={stream['tlsSettings']['serverName']}&mode=stream-up&path=%2Fstream&host=edge.invalid"
    return dict(id=name, name=name, uri=uri + '#' + name, subscriptionId='lab', favorite=False)


class LinuxDesktopSubscriptionTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / 'profiles.json'
        _, full = LAB['responses']()
        profiles = [profile(node) for node in json.loads(full[1])[1:]]
        digests = [hashlib.sha256(row['uri'].partition('#')[0].encode()).hexdigest()
                   for row in profiles]
        self.sub = dict(id='lab', title='VelumLab', url=URL, importFormat='xray', fullXray=True,
                        autoTransports=digests, autoTitle='VelumLab | Авто',
                        suggestedRouting=LAB['PROVIDER']['expected_policy']('epicgames'))
        self.state = dict(version=2, selected=0, profiles=profiles, subscriptions=[self.sub],
                          settings=dict(routeMode='global', routeProfile='Основной', rules=[],
                                        routeProfiles=[], dns='https://1.1.1.1/dns-query', directDns='local'))

    def matches(self, approved=False, **kwargs):
        self.path.write_text(json.dumps(self.state), encoding='utf-8')
        return LAB['matches'](self.path, URL, approved=approved, **kwargs)

    @staticmethod
    def request(lab, server):
        handler = lab['PROVIDER']['FULL']['AutomaticProvider']
        request = handler.__new__(handler)
        request.server = server
        request.headers = {'User-Agent': 'lab', 'Host': '10.0.2.2:19443'}
        request.request_version = 'HTTP/1.1'
        request.requestline = 'GET'
        request.command = 'GET'
        request.wfile = io.BytesIO()
        return request

    def test_alias_feed(self):
        lab = runpy.run_path(str(Path(__file__).parents[1] / 'testdata/linux-desktop-https.py'))
        traffic = runpy.run_path(str(Path(__file__).parents[1] / 'testdata/linux-desktop-traffic.py'))
        _, (short, full) = traffic['live_feed'](lab['LAB'], 'fixture', alias_refresh=True)
        feed = lab['LAB']['alias_feed'](lab, (short, full))
        server = SimpleNamespace(steps=list(feed), agent='lab', unexpected=False)
        for target in ('/velum', '/velum?format=xray'):
            request = self.request(lab, server)
            request.path = target
            request.do_GET()
            headers, body = request.wfile.getvalue().split(b'\r\n\r\n', 1)
            self.assertNotIn(b'profile-title', headers.lower())
            if target == '/velum':
                lines = base64.b64decode(body, validate=True).splitlines()
                self.assertEqual(lines[:3], [
                    b'#profile-title: base64:VmVsdW1MYWI=',
                    b'#profile-update-interval: 12',
                    b'#subscription-userinfo: upload=1; download=2; total=100'])
                self.assertEqual(lines[3:], base64.b64decode(short[1]).splitlines())
                self.assertEqual(len(lines), 7)
            else:
                self.assertEqual(body, full[1])
        self.assertFalse(server.unexpected)
        self.assertEqual(server.steps, [])

    def test_inline_metadata(self):
        self.sub.update(intervalMinutes=720, autoUpdate=False, upload=1, download=2, total=100)
        self.assertTrue(self.matches(inline_metadata=True))
        for key in ('intervalMinutes', 'autoUpdate', 'upload', 'download', 'total'):
            with self.subTest(key=key):
                original = self.sub.pop(key)
                self.assertFalse(self.matches(inline_metadata=True))
                self.sub[key] = original

    def test_original_json(self):
        for traffic in (False, True):
            lab = runpy.run_path(str(Path(__file__).parents[1] / 'testdata/linux-desktop-https.py'))
            feed = LAB['responses']() if traffic else None
            url, live = lab['LAB']['original_json'](lab, feed)
            self.assertEqual(live is not None, traffic)
            steps = list(live if traffic else lab['LAB']['responses']())
            server = SimpleNamespace(steps=steps, agent='lab', unexpected=False)
            request = self.request(lab, server)
            request.path = '/velum?token=lab%2Btest%3D&sig=synthetic'
            self.assertEqual(url, 'https://10.0.2.2:19443' + request.path)
            request.do_GET()
            headers, body = request.wfile.getvalue().split(b'\r\n\r\n', 1)
            self.assertNotIn(b'profile-title', headers.lower())
            self.assertEqual(body, LAB['responses']()[1][1])
            self.assertFalse(server.unexpected)
            self.assertEqual(steps, [])
            request.path = LAB['ORIGINAL_TARGET']
            request.do_GET()
            self.assertTrue(server.unexpected)
            server.steps = list(LAB['responses']())
            server.unexpected = False
            request.path = LAB['ORIGINAL_TARGET'] + '&format=xray'
            request.do_GET()
            self.assertTrue(server.unexpected)
            self.assertEqual(len(server.steps), 2)
            self.sub.update(url=url, title='10.0.2.2', fullXray=True)
            self.path.write_text(json.dumps(self.state))
            self.assertFalse(LAB['matches'](self.path, url))
            del self.sub['fullXray']
            self.path.write_text(json.dumps(self.state))
            self.assertTrue(LAB['matches'](self.path, url))
            self.sub['originalOnly'] = True
            self.path.write_text(json.dumps(self.state))
            self.assertFalse(LAB['matches'](self.path, url))
            del self.sub['originalOnly']

    def test_review(self):
        self.assertTrue(self.matches())
        self.assertFalse(self.matches(True))
        self.sub['approvedRouting'] = self.sub['suggestedRouting']
        self.assertTrue(self.matches(True))
        self.assertFalse(self.matches())
        self.state['settings']['routeMode'] = 'rules'
        self.assertFalse(self.matches(True))

    def test_wrong_store(self):
        for obj, key, value in [
            (self.sub, 'url', URL + '?other'),
            (self.sub, 'title', 'Other'),
            (self.sub, 'fullXray', False),
            (self.state, 'subscriptions', [self.sub, self.sub]),
            (self.sub, 'autoTransports', self.sub['autoTransports'][:-1]),
            (self.sub, 'autoTitle', 'Other'),
            (self.sub['suggestedRouting'], 'rules', self.sub['suggestedRouting']['rules'][1:]),
            (self.state['profiles'][0], 'subscriptionId', 'other'),
            (self.state['profiles'][185], 'uri',
             self.state['profiles'][185]['uri'].replace('front186', 'wrong')),
        ]:
            with self.subTest(key=key):
                original = obj[key]
                obj[key] = value
                self.assertFalse(self.matches())
                obj[key] = original

    def test_incomplete(self):
        self.assertFalse(LAB['matches'](self.path, URL))
        for data in (b'{', b'null', b'{"subscriptions":[null]}', b'\xff'):
            self.path.write_bytes(data)
            self.assertFalse(LAB['matches'](self.path, URL))


if __name__ == '__main__':
    unittest.main()
