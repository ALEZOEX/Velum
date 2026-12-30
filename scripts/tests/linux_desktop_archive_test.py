"""Offline checks for dispatch boundaries. Never start a guest or desktop."""
from pathlib import Path
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'scripts/test-linux-archive-ci.sh'


class DesktopArchiveTest(unittest.TestCase):
    def test_refuse_local_use_before_accessing_the_archive(self):
        result = subprocess.run(['/bin/bash', str(SCRIPT), 'desktop-ui'], env={},
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 2)
        self.assertIn('Requires the hosted', result.stderr)

    def test_consume_current_build_without_publishing(self):
        workflow = (ROOT / '.github/workflows/build.yml').read_text()
        job = workflow.split('\n  linux-desktop-ui:\n')[1].split('\n  linux-package-runtime:')[0]
        self.assertIn('needs: desktop', job)
        self.assertIn("github.event_name == 'workflow_dispatch' && !inputs.publish", job)
        self.assertIn("inputs.linux_vm == 'desktop-ui' || inputs.linux_vm == 'recovery-suite'", job)
        self.assertIn('actions/download-artifact@v4', job)
        self.assertIn('name: desktop-linux', job)
        self.assertIn('path: dist', job)
        self.assertIn('persist-credentials: false', job)
        self.assertIn(' libgles2', job)
        self.assertIn(' xdotool ', job)
        self.assertIn('repository: MetaCubeX/meta-rules-dat', job)
        self.assertIn('ref: ${{ steps.catalog.outputs.revision }}', job)
        self.assertIn('sparse-checkout-cone-mode: false', job)
        self.assertIn('/geo/geoip/ru.json', job)
        self.assertIn('/geo/geosite/epicgames.json', job)
        self.assertIn('scripts/tests/linux_desktop_https_test.py', job)
        self.assertIn('scripts/tests/linux_desktop_traffic_test.py', job)
        self.assertLess(job.index('CDLL("libGLESv2.so.2")'),
                        job.index('bash scripts/test-linux-archive-ci.sh desktop-ui'))
        self.assertIn('bash scripts/test-linux-archive-ci.sh desktop-ui', job)
        for unexpected in ('run-id:', 'upload-artifact', 'secrets.', 'continue-on-error'):
            self.assertNotIn(unexpected, job)

    def test_private_namespace_and_mounts_precede_unpack_and_launch(self):
        script = SCRIPT.read_text()
        prefix, inner = script.split("<<'DESKTOP'\n", 1)
        body, rest = inner.split('\nDESKTOP\n', 1)
        subprocess.run(['/bin/bash', '-n'], input=body, text=True, check=True)
        self.assertLess(prefix.index('sha256sum "$archive"'), prefix.index('unshare --user'))
        self.assertIn('--map-root-user --mount --net --pid', prefix)
        self.assertIn('--fork --mount-proc --kill-child=KILL env -i', prefix)
        self.assertLess(prefix.index('for scenario in local subscription original jump traffic auto alias renamed; do'),
                        prefix.index('unshare --user'))
        self.assertIn('bash -seu -- "$archive" "$scenario"', prefix)
        setup, launch = body.split('tar --no-same-owner -xzf "dist/$1" -C /tmp')
        for guard in ('test "$$" = 1', 'test "$HOST_NET" !=', 'test "$HOST_MNT" !=',
                      'mount --make-rprivate /', 'tmpfs /run', 'tmpfs /tmp'):
            self.assertIn(guard, setup)
        self.assertLess(setup.index('mount --make-rprivate /'), setup.index('tmpfs /dev/net'))
        self.assertLess(setup.index('tmpfs /dev/net'), setup.index('test ! -e /dev/net/tun'))
        tun_passes = 'if test "$2" = traffic || test "$2" = auto || test "$2" = alias || test "$2" = renamed; then'
        self.assertLess(setup.index('test "$HOST_NET" !='), setup.index(tun_passes))
        traffic, offline = setup.split(tun_passes, 1)[1].split('else', 1)
        self.assertIn('test -c /dev/net/tun', traffic)
        self.assertIn('test "$(ip -o link | wc -l)" = 1', traffic)
        self.assertIn('test ! -e /dev/net/tun', offline)
        self.assertIn('traffic) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" --subscription-traffic', launch)
        self.assertIn('auto) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" --subscription-traffic --subscription-auto ;;', launch)
        self.assertIn('alias) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" '
                      '--subscription-traffic --subscription-alias-refresh ;;', launch)
        self.assertIn('jump) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" --subscription-jump ;;', launch)
        self.assertIn('renamed) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" '
                      '--subscription-traffic --subscription-renamed-refresh ;;', launch)
        self.assertEqual(launch.count('--subscription-traffic'), 4)
        self.assertEqual(launch.count('--subscription-jump'), 1)
        self.assertEqual(launch.count('--subscription-renamed-refresh'), 1)
        self.assertEqual(launch.count('--subscription-alias-refresh'), 1)
        self.assertEqual(launch.count('--subscription-auto'), 1)
        self.assertIn('test-linux-desktop-ui.py --bundle /tmp/bundle', launch)
        self.assertIn('subscription) set -- --subscription-catalog "$PWD/.velum-geo-source/geo"', launch)
        self.assertIn('original) set -- --subscription-catalog "$PWD/.velum-geo-source/geo" --subscription-original-json ;;', launch)
        self.assertEqual(launch.count('--subscription-original-json'), 1)
        self.assertIn('local) set -- ;;', launch)
        self.assertIn('--diagnostic "$@"', launch)
        self.assertNotIn('sudo', body)
        self.assertNotIn('curl', body)
        self.assertIn('exit 0\nfi\n[[ -c /dev/kvm', rest)


if __name__ == '__main__':
    unittest.main()
