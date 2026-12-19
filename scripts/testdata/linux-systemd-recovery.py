"""Destructive fixture: run only inside the disposable QEMU VM wrapper."""
import hashlib
import json
import os
import pwd
import runpy
import secrets
import shutil
import stat
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from xml.etree import ElementTree

BUNDLE = Path('/mnt/velum-f2/bundle')
BASE = Path('/usr/local/lib/velum')
UNIT = Path('/etc/systemd/system/velum.service')
POLICY = Path('/usr/share/polkit-1/actions/app.velum.service.policy')
CONFIG = Path('/etc/velum')
RUNTIME = Path('/run/velum-tun')
TUN = Path('/sys/class/net/velum0')
HAS_XRAY = (BUNDLE / 'bin/xray').is_file()
VISION = ('vless://00000000-0000-4000-8000-000000000001@192.0.2.2:443?security=reality'
          '&sni=example.com&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd&flow=xtls-rprx-vision')
XHTTP = ('vless://00000000-0000-4000-8000-000000000001@192.0.2.3:443?security=reality'
         '&sni=example.com&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd'
         '&type=xhttp&path=%2Fxhttp-test&mode=auto&fp=chrome')


def run(*args, check=True):
    print('VM command:', args, flush=True)
    p = subprocess.run(args, check=False, text=True, capture_output=True)
    if check and p.returncode:
        raise RuntimeError(f'{args}: {p.returncode}: {p.stdout} {p.stderr}')
    return p.stdout.strip()


def require_disposable_vm():
    if not __debug__ or os.geteuid() != 0 or os.environ.get('VELUM_DISPOSABLE_VM') != '1':
        raise RuntimeError('Run only via the disposable VM wrapper with assertions enabled')
    if (run('systemd-detect-virt', '--vm') not in ('kvm', 'qemu')
            or Path('/run/velum-f2-disposable').read_text().strip() != 'no-host-network'
            or Path(__file__).resolve().parent != BUNDLE.parent or not BUNDLE.parent.is_mount()
            or not os.statvfs(BUNDLE.parent).f_flag & os.ST_RDONLY
            or {p.name for p in Path('/sys/class/net').iterdir()} != {'lo'}):
        raise RuntimeError('Expected an isolated QEMU guest with loopback only')
    for path in (BASE, CONFIG, UNIT, POLICY):
        if path.exists() or path.is_symlink():
            raise RuntimeError(f'Unexpected pre-existing state: {path}')


def wait(check):
    end = time.monotonic() + 20
    while time.monotonic() < end:
        try:
            if check():
                return
        except (OSError, ValueError):
            pass
        time.sleep(.1)
    raise RuntimeError('VM operation timed out')


def snapshot():
    rows = []
    for family in ('-4', '-6'):
        for kind in ('rule', 'route'):
            args = ['ip', '-j', '-N', family, kind, 'show']
            if kind == 'route':
                args += ['table', 'all']
            rows += [kind + family + json.dumps(r, sort_keys=True) for r in json.loads(run(*args))]
    return sorted(rows)


def prepare_network():
    run('ip', 'link', 'add', 'f2uplink', 'type', 'dummy')
    run('ip', 'link', 'set', 'f2uplink', 'up')
    for fam, address in [('-4', '192.0.2.1/24'), ('-6', 'fd00:2::1/64')]:
        args = ['ip', fam, 'addr', 'add', address, 'dev', 'f2uplink']
        if fam == '-6':
            args += ['nodad']
        run(*args)
        run('ip', fam, 'route', 'add', 'default', 'dev', 'f2uplink')
        run('ip', fam, 'rule', 'add', 'pref', '9000', 'table', '2022')
    for fam, prefix in [('-4', '198.51.100.0/24'), ('-6', 'fd00:51::/64')]:
        run('ip', fam, 'route', 'add', prefix, 'dev', 'f2uplink', 'table', '2022')
    return snapshot()


def gui_token():
    run('useradd', '--create-home', 'velumtest')
    user = pwd.getpwnam('velumtest')
    path = Path(user.pw_dir) / 'token'
    path.write_text(secrets.token_hex(32) + '\n')
    path.chmod(0o600)
    os.chown(path, user.pw_uid, user.pw_gid)
    return user, path


def check_install(user, token_file):
    assert run('systemctl', 'is-enabled', 'velum.service') == 'enabled'
    assert run('systemctl', 'is-active', 'velum.service') == 'active'
    assert run('systemctl', 'show', '-p', 'FragmentPath', '--value', 'velum.service') == str(UNIT)
    assert ' --interface f2uplink\n' in UNIT.read_text()
    assert POLICY.read_bytes() == (BUNDLE / 'packaging/linux/app.velum.service.policy').read_bytes()
    assert (CONFIG / 'token').read_bytes() == token_file.read_bytes()
    assert json.loads((BASE / 'manifest.json').read_text())['gui_uid'] == user.pw_uid
    assert (BASE / 'xray').exists() == HAS_XRAY
    for path, mode in [(CONFIG, 0o700), (CONFIG / 'token', 0o600), (UNIT, 0o644),
                       (POLICY, 0o644), (BASE, 0o755), (RUNTIME, 0o700)]:
        info = path.lstat()
        assert info.st_uid == 0 and stat.S_IMODE(info.st_mode) == mode, path


def journal():
    files = list(RUNTIME.glob('net-*/journal.json'))
    assert len(files) == 1, files
    return files[0]


def invocation():
    value = run('systemctl', 'show', 'velum.service', '-p', 'InvocationID', '--value')
    assert value
    return value


def kill_cgroup():
    # Stop every process first, then kill the cgroup. No Go defer can run.
    run('systemctl', 'kill', '--kill-whom=all', '--signal=SIGSTOP', 'velum.service')
    run('systemctl', 'kill', '--kill-whom=all', '--signal=SIGKILL', 'velum.service')


def unpack_package(archive):
    directory = Path('/opt/Velum QA')
    directory.mkdir(mode=0o755)
    with tarfile.open(archive, 'r:gz') as package:
        for member in package:
            if not (member.isfile() or member.isdir()) or Path(member.name).parts[:1] != ('bundle',):
                raise RuntimeError(f'Unexpected package entry: {member.name}')
        package.extractall(directory, filter='data')
    bundle = directory / 'bundle'
    assert (bundle / 'velum').is_file()
    return bundle


def test_gui_package(archive):
    """Run the packaged service scripts only after matching the controller's exact request."""
    bundle = unpack_package(archive)
    probe = bundle / 'gui-qa'
    assert not probe.exists()
    shutil.copy(BUNDLE / 'gui-qa', probe)
    POLICY.parent.mkdir(parents=True, exist_ok=True)
    run('useradd', '--create-home', 'velumtest')
    user = pwd.getpwnam('velumtest')
    as_user = ['runuser', '-u', user.pw_name, '--']
    run(*as_user, 'python3', bundle / 'scripts/init-client.py')
    original = Path(user.pw_dir) / '.config/velum/token'
    original_bytes = original.read_bytes()
    helper = BASE / 'velum-service-control'
    http = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    results = []

    def ready(token):
        req = urllib.request.Request('http://127.0.0.1:27841/v1/status',
                                     headers={'Authorization': 'Bearer ' + token.read_text().strip()})
        with http.open(req, timeout=2) as response:
            status = json.load(response)
        assert status['state'] == 'disconnected' and status['serviceMode'] == 'systemd', status
        assert status['tunAllowed'] and status['xrayAvailable'], status
        return True

    def command(action, token=original, *, bootstrap=False, refuse=False):
        args = [*as_user, probe, action]
        if action == 'install':
            args.append(token)
        with subprocess.Popen(args, cwd='/', text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            if refuse:
                output, _ = child.communicate(input='', timeout=10)
                assert not output and child.returncode == 42, 'Expected rejection before pkexec'
                results.append('refused-untrusted-' + action)
                return
            expected = ([str(bundle / 'scripts/install-linux-service.sh')] if bootstrap else [str(helper), action])
            if action == 'install':
                expected += ['--token-file', str(token)]
            request = json.loads(child.stdout.readline())
            if request != ['/usr/bin/pkexec', *expected]:
                raise RuntimeError('Unexpected GUI command or arguments')
            print('VM mock pkexec:', expected, flush=True)
            # Do not execute data from the unprivileged process or inherit its environment.
            result = subprocess.run(expected, env={'PKEXEC_UID': str(user.pw_uid), 'HOME': '/root',
                                    'PATH': '/usr/bin:/bin', 'LANG': 'C', 'USER': 'root'},
                                    cwd='/', text=True, capture_output=True, timeout=40, check=False)
            reply = {'code': result.returncode, 'stdout': result.stdout, 'stderr': result.stderr}
            output, _ = child.communicate(input=json.dumps(reply) + '\n', timeout=10)
            assert not output and result.returncode == child.returncode == 0, (action, result.stderr)

        if action == 'stop':
            assert run('systemctl', 'is-active', 'velum.service', check=False) == 'inactive'
        elif action == 'uninstall':
            assert not any(p.exists() or p.is_symlink() for p in (BASE, CONFIG, UNIT, POLICY))
            assert original.read_bytes() == original_bytes and token.stat().st_uid == user.pw_uid
        else:
            wait(lambda: ready(token))
            assert (CONFIG / 'token').read_bytes() == token.read_bytes()
            assert json.loads((BASE / 'manifest.json').read_text())['gui_uid'] == user.pw_uid
            policy = ElementTree.parse(POLICY)
            annotation = policy.find('./action/annotate[@key="org.freedesktop.policykit.exec.path"]')
            assert annotation is not None and annotation.text == str(helper)
        assert {p.name for p in Path('/sys/class/net').iterdir()} == {'lo'}
        results.append('bootstrap-install' if bootstrap else 'installed-' + action)

    os.chown(bundle, user.pw_uid, user.pw_gid)
    command('install', refuse=True)
    os.chown(bundle, 0, 0)
    command('install', bootstrap=True)
    for action in ('status', 'stop', 'start', 'restart'):
        command(action)
    # This path must arrive as one literal argument, without shell expansion.
    token = original.with_name('new $HOME token')
    token.write_text(secrets.token_hex(32) + '\n')
    token.chmod(0o600)
    os.chown(token, user.pw_uid, user.pw_gid)
    command('install', token)
    helper.chmod(0o775)
    command('start', refuse=True)
    helper.chmod(0o755)
    command('uninstall', token)
    return {'mode': 'gui-package', 'passed': results, 'xray': True, 'pkexec': 'mocked'}


def test():
    baseline = prepare_network()
    user, token_file = gui_token()
    token = token_file.read_text().strip()
    http = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def api(path, body=None):
        req = urllib.request.Request('http://127.0.0.1:27841/v1/' + path,
            data=None if body is None else json.dumps(body).encode(),
            headers={'Authorization': 'Bearer ' + token, 'Content-Type': 'application/json'})
        try:
            with http.open(req, timeout=20) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            raise RuntimeError(f'{path}: HTTP {error.code}: {error.read()!r}') from error

    def disconnected():
        wait(lambda: api('status')['state'] == 'disconnected')
        status = api('status')
        assert status['serviceMode'] == 'systemd' and status['tunAllowed'] is True, status
        assert status['xrayAvailable'] == HAS_XRAY and not status['activeProfile'], status

    def start():
        # Isolate manual starts between scenarios. Leave the production limit
        # and restart counters alone during each crash and automatic recovery.
        run('systemctl', 'reset-failed', 'velum.service')
        run('systemctl', 'start', 'velum.service')
        disconnected()

    def connect(uri=VISION, *, reconnect=False):
        result = api('reconnect', {}) if reconnect else api('connect', {
            'uri': uri, 'exclusions': ['203.0.113.0/24', 'fd00:113::/64']})
        for status in (result, api('status')):
            assert status['state'] == 'running' and status['mode'] == 'tun', status
            assert status['activeProfile'] == hashlib.sha256(uri.encode()).hexdigest()[:16], status
            assert status['engine'] == ('sing-box+xray' if uri == XHTTP else 'sing-box'), status
            assert status['endpoint']['ip'] == urllib.parse.urlsplit(uri).hostname, status
            assert status['endpoint']['interface'] == 'f2uplink', status
        assert stat.S_IMODE(journal().stat().st_mode) == 0o600
        return (TUN / 'ifindex').read_text().strip()

    def clean():
        now = snapshot()
        assert now == baseline, f'extra={set(now) - set(baseline)} missing={set(baseline) - set(now)}'
        assert not TUN.exists()
        assert not list(RUNTIME.glob('net-*/journal.json'))
        assert RUNTIME.is_dir(), 'RuntimeDirectory was lost'

    def hooks():
        return run('systemctl', 'show', 'velum.service', '-p', 'ExecStartPre', '-p', 'ExecStopPost',
                   '-p', 'RuntimeDirectory', '-p', 'RuntimeDirectoryPreserve', '-p', 'ControlGroup', '-p', 'Result')

    results = []
    # The minimal cloud image may lack the Polkit package. Test policy placement, not GUI authorization.
    POLICY.parent.mkdir(parents=True, exist_ok=True)
    options = ['--user', user.pw_name, '--token-file', str(token_file)]
    run(BUNDLE / 'scripts/install-linux-service.sh', *options, '--interface', 'f2uplink')
    check_install(user, token_file)
    disconnected()
    clean()
    results.append('bundle-install-enabled-authenticated-disconnected')

    first = connect()
    second = connect(reconnect=True)
    assert second != first, 'Reconnect did not recreate TUN'
    replacement = XHTTP if HAS_XRAY else VISION.replace('192.0.2.2', '192.0.2.3')
    assert connect(replacement) != second, 'Active profile switch did not recreate TUN'
    assert api('disconnect', {})['state'] == 'disconnected'
    disconnected()
    clean()
    results.append('connect-reconnect-switch-' + ('xhttp' if HAS_XRAY else 'vision') + '-disconnect')

    connect()
    previous = invocation()
    run(BASE / 'velum-service-control', 'restart')
    disconnected()
    assert invocation() != previous
    clean()
    results.append('installed-control-restart-active-TUN')

    connect()
    previous = invocation()
    old_unit = UNIT.read_bytes()
    old_manifest = (BASE / 'manifest.json').read_bytes()
    run(BASE / 'install-service.sh', *options)
    check_install(user, token_file)
    disconnected()
    assert invocation() != previous
    assert UNIT.read_bytes() == old_unit and (BASE / 'manifest.json').read_bytes() == old_manifest
    clean()
    results.append('installed-reinstall-active-TUN-preserves-interface-and-manifest')

    connect()
    assert 'f2uplink' in run('ip', '-4', 'route', 'get', '203.0.113.8', 'from', '192.0.2.1', 'uid', '0')
    assert 'velum0' in run('ip', '-4', 'route', 'get', '203.0.113.8', 'from', '192.0.2.1', 'uid', '1000'), 'Ordinary user source-bind escaped TUN'
    run('systemctl', 'stop', 'velum.service')
    clean()
    print('SYSTEMD HOOKS normal:', hooks(), flush=True)
    results.append('real-unit-normal-stop-and-RuntimeDirectory')

    # Another VPN claims our priorities/table after startup. Exact cleanup preserves it.
    start()
    connect()
    sentinels = [('-4', '203.0.113.0/24'), ('-6', 'fd00:113::/64')]
    for fam, prefix in sentinels:
        run('ip', fam, 'rule', 'add', 'pref', '27841', 'table', '12022', 'protocol', '250')
        run('ip', fam, 'route', 'add', prefix, 'dev', 'f2uplink', 'table', '27841', 'proto', '250', 'metric', '42')
    run('systemctl', 'stop', 'velum.service')
    for fam, prefix in sentinels:
        rules = json.loads(run('ip', '-j', '-N', fam, 'rule', 'show'))
        routes = json.loads(run('ip', '-j', '-N', fam, 'route', 'show', 'table', '27841'))
        assert any(r.get('priority') == 27841 and str(r.get('table')) == '12022' for r in rules)
        assert any(r.get('dst') == prefix and r.get('metric') == 42 for r in routes)
        run('ip', fam, 'rule', 'del', 'pref', '27841', 'table', '12022', 'protocol', '250')
        run('ip', fam, 'route', 'del', prefix, 'dev', 'f2uplink', 'table', '27841', 'proto', '250', 'metric', '42')
    clean()
    results.append('foreign-same-priority-and-table-dual-stack')

    # Prove StopPost independently: no new main process may help recovery.
    dropin = Path('/run/systemd/system/velum.service.d/f2-test.conf')
    dropin.parent.mkdir(parents=True, exist_ok=True)
    dropin.write_text('[Service]\nRestart=no\n')
    run('systemctl', 'daemon-reload')
    start()
    connect()
    kill_cgroup()
    wait(lambda: run('systemctl', 'is-active', 'velum.service', check=False) == 'failed')
    clean()
    post = run('systemctl', 'show', 'velum.service', '-p', 'ExecStopPost', '--value')
    assert 'code=exited' in post and 'status=0' in post and 'pid=0 ' not in post, post
    print('SYSTEMD StopPost without restart:', post, flush=True)
    results.append('ExecStopPost-alone-after-cgroup-SIGKILL')
    dropin.unlink()
    run('systemctl', 'daemon-reload')

    start()
    connect()
    print('VM cgroup before kill:', run('systemctl', 'show', 'velum.service', '-p', 'ControlGroup', '-p', 'MainPID'),
          'test pid:', os.getpid(), Path('/proc/self/cgroup').read_text(), flush=True)
    previous = invocation()
    kill_cgroup()
    wait(lambda: run('systemctl', 'is-active', 'velum.service', check=False) == 'active' and invocation() != previous)
    disconnected()
    clean()
    print('SYSTEMD HOOKS killed cgroup:', hooks(), flush=True)
    connect()
    run('systemctl', 'stop', 'velum.service')
    clean()
    results.append('SIGKILL-cgroup-ExecStopPost-auto-restart')

    # Isolate ExecStartPre: deliberately suppress StopPost for this one crash.
    dropin.write_text('[Service]\nExecStopPost=\nRestart=no\n')
    run('systemctl', 'daemon-reload')
    start()
    connect()
    kill_cgroup()
    wait(lambda: run('systemctl', 'is-active', 'velum.service', check=False) == 'failed')
    stale = journal()
    saved = stale.read_bytes()
    assert snapshot() != baseline and not TUN.exists()
    # A corrupt journal must block ExecStartPre without network mutation.
    before = snapshot()
    stale.write_bytes(b'{broken')
    dropin.unlink()
    run('systemctl', 'daemon-reload')
    failed = subprocess.run(['systemctl', 'start', 'velum.service'], check=False, capture_output=True, text=True)
    assert failed.returncode != 0, 'Corrupt recovery was accepted'
    pre = run('systemctl', 'show', 'velum.service', '-p', 'ExecStartPre', '--value')
    assert '--recover-tun' in pre and 'code=exited' in pre and 'status=0' not in pre, pre
    assert snapshot() == before and stale.read_bytes() == b'{broken'
    run('systemctl', 'stop', 'velum.service')  # Cancel Restart=on-failure for deterministic repair.
    # A failed recovery must leave the installation available for repair.
    for command in ([BASE / 'install-service.sh', *options], [BASE / 'uninstall-service.sh']):
        refused = subprocess.run(command, check=False, text=True, capture_output=True)
        assert refused.returncode != 0 and 'Unresolved TUN recovery journal' in refused.stderr, refused
        assert UNIT.read_bytes() == old_unit and (BASE / 'manifest.json').read_bytes() == old_manifest
        assert run('systemctl', 'is-enabled', 'velum.service') == 'enabled'
        assert snapshot() == before and stale.read_bytes() == b'{broken'
    results.append('unresolved-journal-blocks-reinstall-and-uninstall')
    stale.write_bytes(saved)
    stale.chmod(0o600)
    # A second Pre command checks production Pre before main's own recovery can run.
    # Place the guard outside the manifest-managed installation.
    guard = BASE.parent / 'velum-f2-pre-check'
    guard.write_text('#!/bin/sh\nexec /bin/test ! -e ' + str(stale) + '\n')
    guard.chmod(0o755)
    dropin.write_text(f'[Service]\nExecStartPre={guard}\n')
    run('systemctl', 'daemon-reload')
    start()
    clean()
    dropin.unlink()
    run('systemctl', 'daemon-reload')
    guard.unlink()
    print('SYSTEMD HOOKS recovered StartPre:', hooks(), flush=True)
    results.extend(['SIGKILL-journal-preserved-without-StopPost', 'corrupt-journal-safe-refusal', 'ExecStartPre-stale-recovery'])
    for _ in range(3):
        connect()
        assert api('disconnect', {})['state'] == 'disconnected'
        clean()
    run('systemctl', 'stop', 'velum.service')
    clean()
    results.append('repeated-connect-disconnect-after-recovery')

    start()
    connect(replacement)
    run(BASE / 'uninstall-service.sh')
    clean()
    for path in (BASE, CONFIG, UNIT, POLICY, UNIT.parent / 'multi-user.target.wants/velum.service'):
        assert not path.exists() and not path.is_symlink(), path
    assert run('systemctl', 'show', 'velum.service', '-p', 'LoadState', '--value') == 'not-found'
    assert token_file.read_text().strip() == token and token_file.stat().st_uid == user.pw_uid
    results.append('installed-uninstall-active-TUN-preserves-GUI-token')
    return {'mode': 'tun-recovery', 'passed': results, 'xray': HAS_XRAY}


if __name__ == '__main__':
    require_disposable_vm()
    try:
        archive = BUNDLE / 'velum-linux-x64.tar.gz'
        guard = BUNDLE.parent / 'guard-qa.py'
        resolved = BUNDLE.parent / 'resolved-qa.py'
        if resolved.is_file():
            result = runpy.run_path(str(resolved))['test_resolved'](sys.modules[__name__], unpack_package(archive))
        elif guard.is_file():
            result = runpy.run_path(str(guard))['test_guard'](sys.modules[__name__], unpack_package(archive))
        else:
            result = test_gui_package(archive) if archive.is_file() else test()
        result.update(systemd=run('systemctl', '--version').splitlines()[0],
                      kernel=run('uname', '-r'), os=Path('/etc/os-release').read_text())
        print('VELUM_SYSTEMD_RESULT:' + json.dumps({'success': True, **result}), flush=True)
    except BaseException as e:
        if not (BUNDLE.parent / 'guard-qa.py').exists():
            print(run('journalctl', '-u', 'velum.service', '--no-pager', '-n', '100', check=False), flush=True)
        print('VELUM_SYSTEMD_RESULT:' + json.dumps({'success': False, 'error': repr(e)}), flush=True)
        raise
