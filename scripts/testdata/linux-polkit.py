"""Destructive test of the packaged helper via real pkexec, only in the NIC-less VM."""
import errno
import filecmp
import hashlib
import http.client
import platform
import json
import os
from pathlib import Path
import pty
import pwd
import re
import runpy
import secrets
import select
import shutil
import signal
import socket
import stat
import subprocess
import termios
import time
from types import SimpleNamespace


ACTION = 'app.velum.service.control'
GUARD_ACTION = 'app.velum.guard.control'
BOOTSTRAP = 'org.freedesktop.policykit.exec'
PKEXEC = Path('/usr/bin/pkexec')
USER = 'velumtest'
ENV = {'LC_ALL': 'C', 'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'TERM': 'dumb'}


def trusted(path, executable=True):
    for part in (*reversed(path.parents), path):
        info = part.lstat()
        assert info.st_uid == 0 and not info.st_mode & 0o022, 'Unsafe guest path'
        if part == path:
            assert stat.S_ISREG(info.st_mode) and info.st_nlink == 1
            assert not executable or info.st_mode & 0o111
        else:
            assert stat.S_ISDIR(info.st_mode)


def admin_choice(prompt):
    # A cloud image may also have an administrator created by cloud-init.
    choices = re.findall(rb'^\s*(\d+)\.\s+(?:.*\()?' + USER.encode() + rb'\)?\s*$', prompt, re.M)
    if len(choices) != 1:
        raise RuntimeError('Expected exactly one disposable administrator')
    return choices[0]


def await_private_input(fd, deadline):
    # A PTY reader can see the final prompt bytes before PAM has changed
    # the terminal flags. Never send input unless ECHO is actually clear.
    for attempt in range(51):
        if time.monotonic() >= deadline:
            break
        if not termios.tcgetattr(fd)[3] & termios.ECHO:
            if attempt:
                print('VM Polkit echo disabled after prompt', flush=True)
            return
        if attempt < 50:
            time.sleep(.01)
    raise RuntimeError('Polkit echo still enabled')


def dialogue(fd, action, password, *, interrupt_pid=None):
    # Never relay terminal contents (including PAM output) to the serial log.
    deadline = time.monotonic() + 50
    output = b''
    selected = sent = False
    while True:
        if not select.select([fd], [], [], max(0, deadline - time.monotonic()))[0]:
            raise RuntimeError('Timed out waiting for pkexec')
        try:
            block = os.read(fd, 4096)
        except OSError as error:
            if error.errno != errno.EIO:
                raise
            break
        if not block:
            break
        output += block
        if len(output) > 65536 or time.monotonic() >= deadline:
            raise RuntimeError('Unexpected pkexec output or duration')
        if password is None and interrupt_pid is None:
            continue
        prompt = re.sub(rb'\x1b\[[0-9;]*m', b'', output).replace(b'\r', b'')
        if not selected and b'Choose identity to authenticate as' in prompt:
            os.write(fd, admin_choice(prompt) + b'\n')
            selected = True
        if not sent and prompt.rstrip().endswith(b'Password:'):
            if b'==== AUTHENTICATING FOR ' + action.encode() + b' ====' not in prompt:
                raise RuntimeError('Unexpected Polkit action')
            if not (selected or re.search(rb'Authenticating as: (?:.*\()?velumtest\)?\s*$', prompt, re.M)):
                raise RuntimeError('Unexpected Polkit identity')
            await_private_input(fd, deadline)
            if interrupt_pid is not None:
                # The foreground PTY group contains the controller and its
                # inherited-stdio pkexec. Interrupt only this disposable group.
                if interrupt_pid <= 1 or os.tcgetpgrp(fd) != interrupt_pid:
                    raise RuntimeError('Unexpected foreground group')
                os.killpg(interrupt_pid, signal.SIGINT)
            else:
                os.write(fd, password + b'\n')
            sent = True
    if interrupt_pid is not None:
        if not sent or b'AUTHENTICATION COMPLETE' in output:
            raise RuntimeError('Expected interruption during authentication')
        return 'interrupted'
    if password is None:
        # Only log a fixed diagnostic category. The raw text can contain
        # details from the privileged helper if authorization was cached.
        if b'Not authorized' in output:
            return 'not-authorized'
        if b'No authentication agent found' in output:
            return 'no-agent'
        return 'unexpected-output' if output else 'empty-output'
    if not sent or b'AUTHENTICATION COMPLETE' not in output:
        # A failed controller can exit before pkexec, and a failed agent can
        # exit before the password prompt. Do not copy PTY data into CI logs.
        markers = (
            (b'Unexpected interactive arguments', 'controller-arguments'),
            (b'Unexpected interactive executable', 'controller-executable'),
            (b'Missing interactive terminal', 'controller-terminal'),
            (b'Missing interactive request', 'controller-not-invoked'),
            (b'Missing active VM session', 'session-inactive'),
            (b'Missing interactive guard receipt', 'guard-receipt'),
            (b'trusted-installer-required', 'installer-lookup'),
            ('Небезопасный путь'.encode(), 'path-rejected'),
            ('Ошибка запуска Polkit'.encode(), 'process-launch'),
            (b'Unhandled exception', 'dart-exception'),
            (b'No authentication agent found', 'agent-missing'),
            (b'Not authorized', 'access-denied'),
            (b'Authentication failed', 'authentication-failed'),
            (b'pkexec', 'pkexec'),
        )
        category = next((name for value, name in markers if value in output),
                        'other' if output else 'empty')
        print('VM authentication failure:', category, 'prompt answered:', sent, flush=True)
        raise RuntimeError('No successful interactive authentication')


def invoke(user, command, action, password=None, *, probe=None, interrupt=False, wait=None):
    """Keep an ordinary parent process alive as the Polkit subject for each request."""
    assert user.pw_uid != 0 and user.pw_name == USER
    trusted(command[0])
    trusted(command[0].parent / 'linux_service_installer.py')
    if interrupt:
        assert action == ACTION and command[1:] == ['restart'] and password is None and callable(wait)
    method = 'interrupt' if interrupt else 'interactive' if password else 'no agent'
    print('VM pkexec:', action, method, 'bootstrap' if action == BOOTSTRAP else command[1], flush=True)
    if action == BOOTSTRAP and probe is None:
        # The installed controller can only reinstall its own payload. Run
        # the new trusted bundle installer explicitly for a terminal upgrade.
        assert password and command[0].name == 'install-linux-service.sh'
        args = ['/usr/bin/python3', '-I', '-c',
                'import subprocess,sys; sys.exit(subprocess.call(sys.argv[1:]))', PKEXEC, *command]
    elif password is None and not interrupt:
        # Keep this denial independent of controller behavior and PTY fallback.
        args = ['/usr/bin/python3', '-I', '-c',
                'import subprocess,sys; sys.exit(subprocess.call(sys.argv[1:]))',
                PKEXEC, '--disable-internal-agent', *command]
    else:
        trusted(probe)
        operation = 'install' if action == BOOTSTRAP else command[1]
        args = [probe, '--polkit', operation, *command]
    pid, fd = pty.fork()
    if pid == 0:
        try:
            # A new PTY in a headless guest reports zero rows/columns.
            # Dart's stdout.hasTerminal requires a usable terminal size.
            termios.tcsetwinsize(0, (24, 80))
            os.chdir('/')
            os.initgroups(USER, user.pw_gid)
            os.setgid(user.pw_gid)
            os.setuid(user.pw_uid)
            # Replace the forked interpreter before invoking pkexec. No password,
            # token contents, PKEXEC_UID or caller-supplied PATH in argv or env.
            os.execve(args[0], args, {**ENV, 'HOME': user.pw_dir, 'USER': USER})
        finally:
            os._exit(125)
    try:
        diagnostic = dialogue(fd, action, password, interrupt_pid=pid if interrupt else None)
    finally:
        os.close(fd)
        _, status = os.waitpid(pid, 0)
        print('VM controller child exit:', os.waitstatus_to_exitcode(status), flush=True)
    code = os.waitstatus_to_exitcode(status)
    if interrupt:
        # Either SIGINT reaches the Dart parent directly, or it propagates
        # the interrupted child's status (including -2 as an unsigned byte).
        assert diagnostic == 'interrupted' and code in (-signal.SIGINT, 126, 130, 254)
        wait(lambda: group_finished(pid))
    elif password is None:
        print('VM pkexec without agent:', diagnostic, 'exit', code, flush=True)
        if action == GUARD_ACTION:
            assert diagnostic == 'not-authorized', 'Inactive sessions must not be offered authentication'
        else:
            assert diagnostic in ('not-authorized', 'no-agent'), 'Missing Polkit denial'
        assert code == 127
    else:
        assert code == 0, f'Unexpected pkexec exit {code}'
    return code


def check_service(vm, user, token, *, invalid=b'0' * 64):
    installed = vm.CONFIG / 'token'
    assert stat.S_IMODE(installed.lstat().st_mode) == 0o600
    trusted(installed, executable=False)
    assert installed.read_bytes() == token + b'\n'
    assert json.loads((vm.BASE / 'manifest.json').read_text())['gui_uid'] == user.pw_uid
    assert vm.run('systemctl', 'is-active', 'velum.service') == 'active'
    assert vm.run('systemctl', 'show', '-p', 'FragmentPath', '--value', 'velum.service') == str(vm.UNIT)

    # A direct loopback connection cannot follow redirects or use a proxy.
    def status(value):
        client = http.client.HTTPConnection('127.0.0.1', 27841, timeout=3)
        try:
            client.request('GET', '/v1/status', headers={'Authorization': 'Bearer ' + value.decode('ascii')})
            response = client.getresponse()
            if response.status == 200:
                state = json.load(response)
                assert state['serviceMode'] == 'systemd' and state['state'] == 'disconnected'
                assert state['tunAllowed'] and state['xrayAvailable']
            return response.status
        finally:
            client.close()

    vm.wait(lambda: status(token) == 200)
    rejected = status(invalid)
    assert rejected == 401
    assert {p.name for p in Path('/sys/class/net').iterdir()} == {'lo'}
    return rejected


def check_stopped(vm):
    assert vm.run('systemctl', 'is-active', 'velum.service', check=False) == 'inactive'
    assert vm.run('systemctl', 'show', '-p', 'MainPID', '--value', 'velum.service') == '0'
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as client:
        client.settimeout(3)
        assert client.connect_ex(('127.0.0.1', 27841)) == errno.ECONNREFUSED


def group_finished(pid):
    try:
        os.killpg(pid, 0)
    except ProcessLookupError:
        return True
    return False


def stage_probe(vm, bundle):
    probe = bundle / 'gui-qa'
    assert not probe.exists() and not probe.is_symlink()
    shutil.copy(vm.BUNDLE / 'gui-qa', probe)
    trusted(probe)
    return probe


def check_controls(vm, bundle):
    helper = vm.BASE / 'velum-service-control'
    for installed, source in [(helper, bundle / 'packaging/linux/velum-service-control'),
                              (vm.POLICY, bundle / 'packaging/linux/app.velum.service.policy'),
                              (vm.BASE / 'linux_service_installer.py', bundle / 'scripts/linux_service_installer.py')]:
        trusted(installed, executable=installed != vm.POLICY)
        assert installed.read_bytes() == source.read_bytes()


def check_payload(vm, bundle):
    assert vm.run('systemctl', 'is-enabled', 'velum.service') == 'enabled'
    pid = int(vm.run('systemctl', 'show', '-p', 'MainPID', '--value', 'velum.service'))
    assert pid > 1 and Path(f'/proc/{pid}/exe').samefile(vm.BASE / 'velumd')
    for name in ('velumd', 'sing-box', 'xray'):
        trusted(vm.BASE / name)
        assert filecmp.cmp(bundle / 'bin' / name, vm.BASE / name, shallow=False)


def check_removed(vm):
    link = vm.UNIT.parent / 'multi-user.target.wants/velum.service'
    assert not link.exists() and not link.is_symlink()
    assert vm.run('systemctl', 'show', '-p', 'LoadState', '--value', 'velum.service') == 'not-found'
    check_stopped(vm)
    vm.wait(lambda: ACTION not in vm.run('pkaction').splitlines())
    assert not list(vm.BASE.parent.glob('.velum-*-*'))
    assert not list(vm.CONFIG.parent.glob('.velum-recovery-*'))


def install_pkexec(vm):
    release = platform.freedesktop_os_release()
    assert release['ID'] == 'debian' and release['VERSION_ID'] == '13'
    deb = vm.BUNDLE.parent / 'polkit-debs/pkexec.deb'
    version = vm.run('dpkg-deb', '-f', deb, 'Version')
    assert vm.run('dpkg-query', '-W', '-f=${Version}', 'polkitd') == version
    vm.run('dpkg', '--install', deb)
    trusted(PKEXEC)
    assert PKEXEC.stat().st_mode & stat.S_ISUID


def guard_client(vm, bundle):
    """Only for the NIC-less guard VM, after require_disposable_vm and install."""
    assert Path(__file__).resolve() == Path('/mnt/velum-f2/polkit-qa.py')
    assert os.environ.get('VELUM_DISPOSABLE_VM') == '1' and os.geteuid() == 0
    install_pkexec(vm)
    probe = stage_probe(vm, bundle)
    helper = vm.BASE / 'velum_guard.py'
    trusted(helper)
    assert helper.read_bytes() == (bundle / 'scripts/linux-guard/velum_guard.py').read_bytes()
    vm.wait(lambda: GUARD_ACTION in vm.run('pkaction', check=False).splitlines())
    vm.run('systemctl', 'stop', 'getty@tty1.service')
    vm.run('usermod', '-aG', 'sudo', USER)
    user = pwd.getpwnam(USER)
    assert user.pw_uid != 0
    password = secrets.token_hex(24).encode()
    subprocess.run(['/usr/sbin/chpasswd'], input=USER.encode() + b':' + password + b'\n',
                   env=ENV, capture_output=True, check=True, timeout=15)
    # Give the unprivileged probe a controlling PTY for the text agent in a
    # genuine logind session. Do not edit Polkit rules or grant cached access.
    attach = ('import os, termios, fcntl, sys; '
              'assert os.geteuid() != 0; '
              'fcntl.ioctl(0, termios.TIOCSCTTY, 0); '
              'os.execv(sys.argv[1], sys.argv[1:])')

    def authorize(args, *, inactive=False):
        assert args[0] in ('enable', 'disable')
        command = [helper, *args]
        if inactive:
            return invoke(user, command, GUARD_ACTION)
        master, slave = pty.openpty()
        try:
            termios.tcsetwinsize(slave, (24, 80))
            os.fchown(slave, user.pw_uid, user.pw_gid)
            proc = subprocess.Popen([
                '/usr/bin/systemd-run', '--quiet', '--wait', '--pipe', '--collect',
                '-p', 'User=' + USER, '-p', 'PAMName=login', '-p', 'TTYPath=/dev/tty1',
                '-p', 'RuntimeMaxSec=55s', '-E', 'LC_ALL=C', '-E', 'TERM=dumb',
                '/usr/bin/python3', '-I', '-c', attach, probe, '--polkit', 'guard-' + args[0], *command,
            ], stdin=slave, stdout=slave, stderr=slave, env=ENV)
            os.close(slave)
            slave = None
            with proc:
                dialogue(master, GUARD_ACTION, password)
                assert proc.wait(timeout=10) == 0, 'Guard controller did not verify the installed receipt'
        finally:
            if slave is not None:
                os.close(slave)
            os.close(master)
        print('VM authenticated guard controller', args[0], flush=True)

    return authorize


def test_polkit(vm):
    vm.require_disposable_vm()
    install_pkexec(vm)
    bundle = vm.unpack_package(vm.BUNDLE / 'velum-linux-x64.tar.gz')
    archive = vm.BUNDLE / 'legacy.tar.gz'
    legacy = vm.unpack_package(archive, Path('/opt/Velum Legacy')) if archive.is_file() else None
    initial = legacy or bundle
    probe = stage_probe(vm, initial)
    vm.run('useradd', '--create-home', '--groups', 'sudo', USER)
    user = pwd.getpwnam(USER)
    password = secrets.token_hex(24).encode()
    subprocess.run(['/usr/sbin/chpasswd'], input=USER.encode() + b':' + password + b'\n',
                   env=ENV, capture_output=True, check=True, timeout=15)
    as_user = ['/usr/sbin/runuser', '-u', USER, '--', '/usr/bin/python3', '-I']
    trusted(initial / 'scripts/init-client.py', executable=False)
    vm.run(*as_user, initial / 'scripts/init-client.py')
    original = Path(user.pw_dir) / '.config/velum/token'

    def read_user_token():
        # Read the GUI file as its owner, never as the privileged harness.
        data = subprocess.run([*as_user, '-c', 'import sys; print(open(sys.argv[1]).read().strip())', original],
                              capture_output=True, timeout=5, check=True).stdout.strip()
        assert re.fullmatch(b'[0-9a-f]{64}', data)
        return data

    token = read_user_token()
    update = (vm.BUNDLE.parent / 'polkit-update').is_file()
    evidence = {}
    passed = []
    helper = vm.BASE / 'velum-service-control'
    options = ['--token-file', original]

    def authenticate(command, action=ACTION):
        invoke(user, command, action, password, probe=probe)

    authenticate([initial / 'scripts/install-linux-service.sh', *options], BOOTSTRAP)
    check_controls(vm, initial)
    vm.wait(lambda: ACTION in vm.run('pkaction', check=False).splitlines())
    check_service(vm, user, token)
    passed.append('bootstrap-pkexec')

    before = vm.invocation()
    try:
        denied = invoke(user, [helper, 'restart'], ACTION)
    finally:
        unchanged = vm.invocation() == before
        print('VM service unchanged without agent:', unchanged, flush=True)
    assert unchanged
    check_service(vm, user, token)
    passed.append('installed-restart-denied-without-agent')
    if update:
        check_payload(vm, initial)
        evidence['interruptExit'] = invoke(user, [helper, 'restart'], ACTION, probe=probe,
                                           interrupt=True, wait=vm.wait)
        assert vm.invocation() == before
        check_service(vm, user, token)
        passed.append('installed-restart-interrupted-at-password')
    authenticate([helper, 'stop'])
    check_stopped(vm)
    passed.append('installed-stop-authenticated')
    authenticate([helper, 'start'])
    assert vm.invocation() != before
    check_service(vm, user, token)
    passed.append('installed-start-authenticated')

    before = vm.invocation()
    authenticate([helper, 'restart'])
    assert vm.invocation() != before
    check_service(vm, user, token)
    passed.append('installed-restart-authenticated')

    before = vm.invocation()
    if legacy:
        assert update
        with archive.open('rb') as stream:
            evidence['upgradeFromSha256'] = hashlib.file_digest(stream, 'sha256').hexdigest()
        assert not filecmp.cmp(initial / 'bin/velumd', bundle / 'bin/velumd', shallow=False)
        invoke(user, [bundle / 'scripts/install-linux-service.sh', *options], BOOTSTRAP, password)
        probe = stage_probe(vm, bundle)
        trusted(bundle / 'scripts/init-client.py', executable=False)
        check_controls(vm, bundle)
        assert vm.invocation() != before
        check_service(vm, user, token)
        check_payload(vm, bundle)
        passed.append('bundle-upgrade-pkexec')
        before = vm.invocation()
    if update:
        # Rotate only the disposable user's file, using the packaged generator.
        old_token = token
        vm.run(*as_user, '-c', 'import os,sys; os.unlink(sys.argv[1])', original)
        vm.run(*as_user, bundle / 'scripts/init-client.py')
        token = read_user_token()
        assert token != old_token
        check_service(vm, user, old_token, invalid=token)
    authenticate([helper, 'install', *options])
    assert vm.invocation() != before
    rejected = check_service(vm, user, token)
    passed.append('installed-reinstall-authenticated')
    if update:
        check_payload(vm, bundle)
        evidence['oldTokenStatus'] = check_service(vm, user, token, invalid=old_token)
        passed.append('updated-token-revoked-old-access')
        before = vm.invocation()
        authenticate([helper, 'restart'])
        assert vm.invocation() != before
        check_service(vm, user, token, invalid=old_token)
        passed.append('updated-restart-authenticated')
    authenticate([helper, 'stop'])
    check_stopped(vm)
    passed.append('installed-stop-before-uninstall')
    authenticate([helper, 'uninstall'])
    assert not any(path.exists() or path.is_symlink() for path in (vm.BASE, vm.CONFIG, vm.UNIT, vm.POLICY))
    assert read_user_token() == token
    passed.append('installed-uninstall-preserves-user-token')
    if update:
        check_removed(vm)
        passed.append('removed-unit-policy-and-api')
    return dict(mode='polkit-update' if update else 'polkit-package', **evidence,
                pkexec='real', agent='text', action=ACTION, xray=True,
                controller='LinuxServiceController',
                passed=passed, deniedExit=denied, invalidTokenStatus=rejected)


if __name__ == '__main__':
    if (not __debug__ or os.geteuid() != 0 or os.environ.get('VELUM_DISPOSABLE_VM') != '1'
            or Path(__file__).resolve() != Path('/mnt/velum-f2/polkit-qa.py')):
        raise SystemExit('Run only via the disposable VM wrapper')
    vm = SimpleNamespace(**runpy.run_path('/mnt/velum-f2/recovery.py'))
    try:
        result = test_polkit(vm)
    except Exception as error:
        # Keep terminal output, subprocess data and exception details out of the log.
        trace = error.__traceback__
        while trace.tb_next:
            trace = trace.tb_next
        print('VELUM_SYSTEMD_RESULT:' + json.dumps(dict(success=False, error=type(error).__name__,
                                                       line=trace.tb_lineno)), flush=True)
        raise SystemExit(1)
    print('VELUM_SYSTEMD_RESULT:' + json.dumps(dict(success=True, **result)), flush=True)
