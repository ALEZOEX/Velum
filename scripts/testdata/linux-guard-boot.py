"""Observe the independent guard across a daemon crash and a real guest reboot."""
import contextlib
import json
from pathlib import Path
import pwd
import runpy
import subprocess
import sys
from types import SimpleNamespace

ROOT = Path('/mnt/velum-f2')


def direct(lab):
    for ip in (lab.ENDPOINTS[0], 'fd00:18::2'):
        lab.proof(ip, ip)


def baseline(vm):
    return vm.snapshot(), vm.run('nft', '-jans', 'list', 'ruleset')


def foreign(vm):
    return vm.snapshot(), vm.run('nft', '-jans', 'list', 'table', 'inet', 'other_vpn')


def arm(lab, guard, ip):
    state = guard('enable', '--confirm-network-lock', '--interface', lab.UPLINK,
                  '--protocol', 'udp', '--endpoint', ip, '--port', '51820')
    assert state['state'] == 'locked' and state['endpoint'] == ip and not state['tunPresent']
    lab.blocked()


def crash(vm, lab, api, guard, ready, profile, boot):
    ip = lab.ENDPOINTS[0]
    original = foreign(vm)
    arm(lab, guard, ip)
    lab.connect(api, profile, ip, interface=lab.UPLINK)
    assert guard('allow-tun')['tunPresent']
    lab.verify_guard(vm, api, 'selected', connected=True)
    lab.tunnel_proof()
    lab.blocked()

    def ownership():
        # recover verifies the rule handles against this receipt. Raw nft JSON
        # can render the same oif as a name before link removal and an index after.
        return lab.journal_snapshot(lab.GUARD_RUNTIME.glob('net-*.json'))

    saved = ownership()
    journal, = saved
    record = json.loads(journal.read_text())
    assert record['boot'] == boot and 'pending' not in record
    previous = vm.invocation()

    def restarted():
        # Probe both families on every poll through shutdown and restart.
        # vm.wait retries OS errors from the API, never retry a failed probe.
        try:
            lab.blocked()
        except OSError as error:
            raise AssertionError('Could not confirm packet denial during restart') from error
        return not vm.TUN.exists() and ready() and vm.invocation() != previous

    vm.kill_cgroup()
    vm.wait(restarted)
    lab.verify_guard(vm, api, 'stale')
    status = guard('recover')
    assert status['state'] == 'locked' and not status['tunPresent'] and status['endpoint'] == ip
    lab.blocked()
    assert ownership() == saved and foreign(vm) == original
    return record['active']['policy']['nonce']


def refuse_foreign(vm, lab, bundle):
    # A same-name foreign table without a journal must never be adopted or deleted.
    vm.run('nft', 'create', 'table', 'inet', 'velum_guard')
    vm.run('nft', 'add', 'chain', 'inet', 'velum_guard', 'foreign_chain')
    saved = baseline(vm)
    for operation in ('recover', 'disable'):
        result = subprocess.run([sys.executable, '-I', '-S', bundle / 'scripts/linux-guard/velum_guard.py',
                                 operation], text=True, capture_output=True, timeout=15)
        assert result.returncode == 1 and 'ownership journal, refusing operation' in result.stderr
        assert not list(lab.GUARD_RUNTIME.glob('net-*.json')) and baseline(vm) == saved
    # Remove only the unchanged fixture created above.
    vm.run('nft', 'delete', 'table', 'inet', 'velum_guard')


def rearm(vm, lab, api, guard, bundle, previous):
    direct(lab)
    original = baseline(vm)
    refuse_foreign(vm, lab, bundle)
    assert baseline(vm) == original
    nonces = {previous}
    for ip in lab.ENDPOINTS:
        arm(lab, guard, ip)
        lab.verify_guard(vm, api, 'pinned')
        journal, = lab.GUARD_RUNTIME.glob('net-*.json')
        nonce = json.loads(journal.read_text())['active']['policy']['nonce']
        assert nonce not in nonces
        nonces.add(nonce)
        for operation in ('disable', 'disable', 'status'):
            assert guard(operation) == {'state': 'disabled'}
        lab.verify_guard(vm, api, 'absent')
        assert baseline(vm) == original
        direct(lab)
    return original


def main():
    if Path(__file__).resolve().parent != ROOT or not ROOT.is_mount():
        raise RuntimeError('Expected the disposable guest seed')
    boot = SimpleNamespace(**runpy.run_path(str(ROOT / 'boot.py')))
    boot.require_guest()
    vm = SimpleNamespace(**runpy.run_path(str(ROOT / 'recovery.py')))
    lab = SimpleNamespace(**runpy.run_path(str(ROOT / 'guard-qa.py')))
    first = not boot.PENDING.exists()
    if first:
        # The veth is ephemeral. Pin it per connection, never in the installed unit.
        bundle, token, current = boot.install(vm)
    else:
        before = json.loads(boot.PENDING.read_text())
        user = pwd.getpwnam('velumtest')
        token = Path(user.pw_dir) / 'token'
        current = boot.check_service(vm, token)
        boot.verify_reboot(before, current)
        bundle = Path(before['bundle'])
    assert (bundle / 'bin/xray').is_file()
    api, guard, ready = lab.service_clients(vm, bundle, token)
    if not first:
        # Check before recreating any network fixture or running a mutating command.
        lab.verify_guard(vm, api, 'absent')
        assert guard('status') == {'state': 'disabled'}
        assert guard('recover') == {'state': 'disabled'}
        lab.setup_network(vm)
    else:
        lab.setup(vm)
    lab.verify_guard(vm, api, 'absent')
    with contextlib.ExitStack() as stack:
        profile = lab.wg_peer(bundle / 'bin/sing-box', stack, vm.wait)
        if first:
            direct(lab)
            nonce = crash(vm, lab, api, guard, ready, profile, current['boot'])
            current.update(bundle=str(bundle), nonce=nonce, invocation=vm.invocation())
            boot.PENDING.write_text(json.dumps(current))
            phase = 'sigkill-restart-locked-journal-intact'
        else:
            original = rearm(vm, lab, api, guard, bundle, before['nonce'])
            boot.remove(vm, user, token, before)
            assert baseline(vm) == original and guard('status') == {'state': 'disabled'}
            direct(lab)
            boot.PENDING.unlink()
            phase = 'reboot-unlocked-foreign-refused-rearmed-twice-removed'
    print('VELUM_GUARD_BOOT:' + phase + ':' + current['boot'], flush=True)


if __name__ == '__main__':
    main()
