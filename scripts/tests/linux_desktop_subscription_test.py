"""Offline desktop persistence samples for the Linux lab feed."""
import hashlib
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

    def matches(self, approved=False):
        self.path.write_text(json.dumps(self.state), encoding='utf-8')
        return LAB['matches'](self.path, URL, approved=approved)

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
