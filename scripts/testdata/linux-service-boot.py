"""Install, reboot, observe and remove the packaged daemon in a NIC-less Debian VM."""
import errno
import hashlib
import json
import os
from pathlib import Path
import pwd
import runpy
import socket
import stat
import subprocess
from types import SimpleNamespace
import urllib.request

ROOT = Path('/mnt/velum-f2')
PENDING = Path('/root/velum-boot.json')
BOOT_ID = Path('/proc/sys/kernel/random/boot_id')
UNIT_STARTED = '39f53479d3a045ac8e11786248231fbf'  # SD_MESSAGE_UNIT_STARTED


def require_guest():
    # The original recovery fixture also rejects pre-existing installations.
    # Boot two must accept one, so repeat the isolation checks on both boots.
    if (not __debug__ or os.geteuid() != 0 or os.environ.get('VELUM_DISPOSABLE_VM') != '1'
            or Path(__file__).resolve().parent != ROOT or not ROOT.is_mount()
            or not os.statvfs(ROOT).f_flag & os.ST_RDONLY
            or Path('/run/velum-f2-disposable').read_text().strip() != 'no-host-network'
            or {name for _, name in socket.if_nameindex()} != {'lo'}
            or subprocess.check_output(['systemd-detect-virt', '--vm'], text=True).strip() not in ('kvm', 'qemu')):
        raise RuntimeError('Expected the disposable, offline KVM guest')


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def check_service(vm, token):
    client = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    request = urllib.request.Request('http://127.0.0.1:27841/v1/status',
                                     headers={'Authorization': 'Bearer ' + token.read_text().strip()})

    def ready():
        with client.open(request, timeout=2) as response:
            status = json.load(response)
        assert status['state'] == 'disconnected' and not status['activeProfile']
        assert status['serviceMode'] == 'systemd' and status['tunAllowed'] and status['xrayAvailable']
        return True

    vm.wait(ready)
    assert vm.run('systemctl', 'is-enabled', 'velum.service') == 'enabled'
    assert vm.run('systemctl', 'is-active', 'velum.service') == 'active'
    assert (vm.CONFIG / 'token').read_bytes() == token.read_bytes()
    assert {name for _, name in socket.if_nameindex()} == {'lo'}

    def prop(name):
        return vm.run('systemctl', 'show', '-p', name, '--value', 'velum.service')

    assert prop('FragmentPath') == str(vm.UNIT) and prop('NRestarts') == '0'
    pid = int(prop('MainPID'))
    assert pid > 1 and Path(f'/proc/{pid}/exe').samefile(vm.BASE / 'velumd')
    # NRestarts counts only automatic retries. Count all successful starts
    # logged by PID 1 on this boot, including any extra manual restart.
    vm.run('journalctl', '--sync')
    starts = vm.run('journalctl', '-b', '--no-pager', '-o', 'json',
                    '_PID=1', 'UNIT=velum.service', 'MESSAGE_ID=' + UNIT_STARTED)
    boot = BOOT_ID.read_text().strip()
    assert len(starts.splitlines()) == 1 and json.loads(starts)['_BOOT_ID'] == boot.replace('-', '')
    return dict(boot=boot, invocation=vm.invocation(), daemon=digest(vm.BASE / 'velumd'),
                unit=digest(vm.UNIT), token=digest(token))


def verify_reboot(before, after):
    assert before['boot'] != after['boot'] and before['invocation'] != after['invocation']
    for key in ('daemon', 'unit', 'token'):
        assert before[key] == after[key], key


def install(vm):
    vm.require_disposable_vm()
    bundle = vm.unpack_package(vm.BUNDLE / 'velum-linux-x64.tar.gz')
    vm.POLICY.parent.mkdir(parents=True, exist_ok=True)
    user, token = vm.gui_token()
    vm.run(bundle / 'scripts/install-linux-service.sh', '--user', user.pw_name, '--token-file', token)
    before = check_service(vm, token)
    assert before['daemon'] == digest(bundle / 'bin/velumd')
    return bundle, token, before


def remove(vm, user, token, before):
    vm.run(vm.BASE / 'uninstall-service.sh')
    for path in (vm.BASE, vm.CONFIG, vm.UNIT, vm.POLICY, vm.UNIT.parent / 'multi-user.target.wants/velum.service'):
        assert not path.exists() and not path.is_symlink(), path
    assert vm.run('systemctl', 'show', '-p', 'LoadState', '--value', 'velum.service') == 'not-found'
    assert vm.run('systemctl', 'show', '-p', 'ActiveState', '--value', 'velum.service') == 'inactive'
    assert not list(vm.BASE.parent.glob('.velum-remove-*'))
    assert not list(vm.CONFIG.parent.glob('.velum-recovery-*'))
    assert not list(vm.RUNTIME.glob('net-*/journal.json')) and not vm.TUN.exists()
    with socket.socket() as probe:
        probe.settimeout(2)
        assert probe.connect_ex(('127.0.0.1', 27841)) == errno.ECONNREFUSED
    assert token.lstat().st_uid == user.pw_uid and stat.S_IMODE(token.lstat().st_mode) == 0o600
    assert digest(token) == before['token']


def main():
    require_guest()
    vm = SimpleNamespace(**runpy.run_path(str(ROOT / 'recovery.py')))
    if not PENDING.exists():
        _, _, before = install(vm)
        PENDING.write_text(json.dumps(before))
        print('VELUM_BOOT:installed', flush=True)
        return

    # No install, start or restart is allowed to help the second boot.
    user = pwd.getpwnam('velumtest')
    token = Path(user.pw_dir) / 'token'
    before = json.loads(PENDING.read_text())
    verify_reboot(before, check_service(vm, token))
    print('VELUM_BOOT:autostart-once', flush=True)
    remove(vm, user, token, before)
    PENDING.unlink()
    print('VELUM_BOOT:removed', flush=True)


if __name__ == '__main__':
    main()
