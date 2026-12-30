"""Run installer and TUN recovery tests in a disposable, NIC-less QEMU VM."""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# Exact Debian 13.8 packages for the NIC-less guest. SHA256 from the signed
# trixie/main amd64 package index, 2026-11-21. Never install on the host.
NFT_DEBS = {
    'libbsd0': 'e5a85986fa6bec3307ab1bc860736b478b331882bc45e17675a7bdf88eecb43a',
    'libedit2': 'b002ea172b9c1e34a67bc497c523c67bb74c3f0a4e98113cb083990a1f1d3bfe',
    'libjansson4': '60707a62fe6c1228c3389b12a13ca4efd76defc5532473e547a29e99cf7d2a6e',
    'libmd0': '7244ec3839b61fac0c1884fe08aaa040f26e8f1f35f1f5d3482eacefd30d1b44',
    'libnftables1': 'c7cbee3dce8452ae5c3c4269f6f52e96b896d36a46ea3c490e0e11e8ff359896',
    'nftables': '2ddfa61baaf3a76e2c499db9e521ba6affb226f85af0b6fef739f346ac5f0c39',
}
POLKIT_DEBS = {
    'pkexec': '04e7b9595d8e96ac6bd64b3f92cce00fdd3ae5546b3adf86d30b1b3b1b801314',
}
RESOLVED_DEBS = {
    'systemd-resolved': 'cd8c1bf424def250b2c289859ee4513ddbe8b103b4fa0211dec21fe0d97e5f69',
}
# NetworkManager and nmcli runtime libraries absent from the pinned guest.
NM_DEBS = {
    'network-manager': '1e1f7aab8916b1346d39c844688409184a589a9e7f8377f9932ad95ebb7aafea',
    'libcurl3t64-gnutls': '9475c591b338b81859ee6d06bf2a9fbb01b52f184c235afa7f6e7f1652136e55',
    'libngtcp2-16': '627eec81ebbd48c4e6091f5cd9dc5070b792b7075000eed60ab08c7daa961caf',
    'libngtcp2-crypto-gnutls8': '2a7f109c0c4db6a800e4661c5e5e34e1f1f83c8162482276183d1ada9da7c96c',
    'libndp0': '0fb30f4ea50198ead2a49d594b0951c455ac351051cb7dd7d2df5ce3e6d4954d',
    'libnm0': '6d394ef5bf05c82e10abc5a79c96f9aeb5719601212a9728b43c006e4d4ad146',
}
NM_SCENARIOS = [
    'nm-primary-physical-a-aaaa',
    'nm-locked-wireguard-a-aaaa',
    'nm-renewed-primary-wireguard-a-aaaa',
    'nm-primary-disconnect-still-locked',
    'nm-unlock-restores-primary-a-aaaa',
    'nm-reconnected-wireguard-a-aaaa',
    'nm-replacement-uplink-no-direct-dns',
    'nm-renewed-replacement-no-direct-dns',
    'nm-disconnect-still-locked',
    'nm-unlock-restores-replacement-a-aaaa',
    'nm-foreign-routes-and-rules-intact',
]
NM_COUNTERS = ('primaryTunnelDNS', 'primaryBlockedDNS', 'primaryRestoredDNS',
               'replacementTunnelDNS', 'blockedDNS', 'restoredDNS')
DHCP_SCENARIOS = [
    *NM_SCENARIOS[:2],
    'nm-dhcp-primary-wireguard-a-aaaa',
    *NM_SCENARIOS[3:7],
    'nm-dhcp-replacement-no-direct-dns',
    *NM_SCENARIOS[8:],
]
DHCP_LEASES = [
    {'address': f'198.{net}.0.1/24', 'gateway': f'198.{net}.0.2', 'dns': f'198.{net}.0.3'}
    for net in (18, 19)
]
FAILOVER_SCENARIOS = [
    'primary-dhcp-http-udp-ipv4-ipv6-a-aaaa',
    'locked-wireguard-http-udp-ipv4-ipv6-a-aaaa',
    'backup-dhcp-defaults-guard-blocks-data-and-dns',
    'primary-dhcp-same-tunnel-http-udp-ipv4-ipv6-a-aaaa',
    'disconnected-still-locked',
    'unlocked-primary-http-udp-ipv4-ipv6-a-aaaa',
    'foreign-routes-rules-and-firewall-intact',
]
FAILOVER_MINIMUM = dict(primaryTunnelDNS=2, outageTunnelDNS=2, recoveredTunnelDNS=2,
                       blockedDNS=2, restoredDNS=2, primaryWG=1, recoveredWG=1,
                       outageIPv4=1, outageIPv6=1)


def failover_evidence(result):
    return (result.get('passed') == FAILOVER_SCENARIOS
            and result.get('dhcpLeases') == [*DHCP_LEASES, DHCP_LEASES[0]]
            and all(type(result.get(key)) is int and result[key] >= minimum
                    for key, minimum in FAILOVER_MINIMUM.items())
            and all(type(result.get(key)) is int and result[key] == 0
                    for key in ('directDNS', 'directData', 'backupWG')))


PROCESS_ROUTING = [
    f'{mode}-{role}-{proto}-{source}'
    for mode, selected, other in [('direct', 'direct', 'proxy'),
                                  ('only', 'proxy', 'direct'),
                                  ('name', 'direct', 'proxy'),
                                  ('excluded', 'direct', 'direct'),
                                  ('proxy', 'proxy', 'proxy')]
    for addresses in [dict(direct='198.18.0.1', proxy='198.19.0.2'),
                      dict(direct='fd00:18::1', proxy='fd00:19::2')]
    for role, source in [('probe', addresses[selected]), ('control', addresses[other])]
    for proto in ('tcp', 'udp')
]
GUI_SCENARIOS = [
    'refused-untrusted-install', 'bootstrap-install', 'installed-status', 'installed-stop',
    'installed-start', 'installed-restart', 'installed-install', 'refused-untrusted-start',
    'installed-uninstall',
]
UPGRADE_SCENARIOS = ['legacy-install', 'bundle-upgrade', 'installed-uninstall']
POLKIT_SCENARIOS = [
    'bootstrap-pkexec',
    'installed-restart-denied-without-agent',
    'installed-stop-authenticated',
    'installed-start-authenticated',
    'installed-restart-authenticated',
    'installed-reinstall-authenticated',
    'installed-stop-before-uninstall',
    'installed-uninstall-preserves-user-token',
]
POLKIT_UPDATE_SCENARIOS = [
    *POLKIT_SCENARIOS[:2],
    'installed-restart-interrupted-at-password',
    *POLKIT_SCENARIOS[2:6],
    'updated-token-revoked-old-access',
    'updated-restart-authenticated',
    *POLKIT_SCENARIOS[6:],
    'removed-unit-policy-and-api',
]
GUARD_SCENARIOS = [
    'wireguard-enable-http-udp-ipv4-ipv6-dns',
    'lock-survived-cgroup-sigkill-and-restart',
    'wireguard-set-endpoint-http-udp-ipv4-ipv6-dns',
    'systemd-guard-verify-read-only-across-sessions',
    'managed-wireguard-unapproved-reply-blocked',
    'managed-wireguard-sigkill-restart-reconnect-http-udp-ipv4-ipv6-dns',
    'uninstall-refused-until-explicit-unlock-and-foreign-resources',
]
RESOLVED_SCENARIOS = [
    'split-and-default-physical-a-aaaa',
    'wireguard-default-a-aaaa-without-guard',
    'locked-wireguard-default-and-split-no-direct-dns',
    'peer-loss-and-carrier-loss-no-direct-dns',
    'wireguard-dns-restored-on-same-tun',
    'cgroup-restart-removes-tun-dns-lock-survives',
    'reconnect-disconnect-unlock-restores-split-a-aaaa',
]
SPLIT_MATRIX_SCENARIOS = ['ipv4-route-only', 'ipv4-search', 'ipv6-route-only', 'ipv6-search']
SPLIT_PROBE_SCENARIOS = RESOLVED_SCENARIOS[:2] + ['wireguard-split-a-aaaa-without-guard']
SPLIT_RECOVERY_SCENARIOS = [
    *RESOLVED_SCENARIOS[:3],
    'locked-wireguard-split-a-aaaa',
    RESOLVED_SCENARIOS[3],
    'split-peer-and-carrier-loss-no-direct-dns',
    RESOLVED_SCENARIOS[4],
    'wireguard-split-restored-a-aaaa-on-same-tun',
    RESOLVED_SCENARIOS[5],
    'wireguard-split-reconnected-a-aaaa',
    RESOLVED_SCENARIOS[6],
]


def stage_debs(source, destination, pins, *, max_size=2_000_000):
    destination.mkdir()
    for package, digest in pins.items():
        name = package + '.deb'
        path = source / name
        if path.is_symlink() or not path.is_file() or path.stat().st_size > max_size:
            raise ValueError(f'Expected a regular Debian package {name}')
        data = path.read_bytes()
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError(f'Unexpected SHA-256 for {name}')
        (destination / name).write_bytes(data)


def resolver_evidence(result):
    """Keep the route-only finding visible independently of firewall enforcement."""
    numbers = ('wgDrops', 'directDNS', 'restoredDNS', 'boundRouteENETUNREACH', 'boundSocketRefusals',
               'boundTCPTraceDrops')
    if any(type(result.get(key)) is not int for key in numbers):
        return False
    denied = result['boundRouteENETUNREACH']
    expected = SPLIT_RECOVERY_SCENARIOS if result.get('mode') == 'split-recovery' else RESOLVED_SCENARIOS
    return (result.get('passed') == expected
            and result['wgDrops'] >= 1 and result['directDNS'] == 0 and result['restoredDNS'] >= 4
            and 0 <= result['boundTCPTraceDrops'] <= 4
            and result['boundSocketRefusals'] + result['boundTCPTraceDrops'] == 8 and 0 <= denied <= 8
            and result.get('boundRouteCheck') == ('PASS' if denied == 8 else 'FAIL'))


GUARD_BOOT_PHASES = ['sigkill-restart-locked-journal-intact', 'reboot-unlocked-foreign-refused-rearmed-twice-removed']
GUARD_BOOT_CLOUD = """#cloud-config
write_files:
  - path: /var/lib/cloud/scripts/per-boot/velum-guard
    permissions: '0700'
    content: |
      #!/bin/sh
      set -eu
      mkdir -p /mnt/velum-f2
      mount -o ro,nosuid,nodev /dev/sr0 /mnt/velum-f2
      echo no-host-network > /run/velum-f2-disposable
      systemctl mask --runtime --now serial-getty@ttyS0.service
      action=reboot
      if [ -f /root/velum-boot.json ]; then action=poweroff; fi
      status=0
      env VELUM_DISPOSABLE_VM=1 python3 -IB /mnt/velum-f2/guard-boot.py > /dev/ttyS0 2>&1 || status=$?
      echo GUEST_EXIT:$status > /dev/ttyS0
      if [ "$status" != 0 ]; then action=poweroff; fi
      systemctl "$action"
"""


def read_guard_boot(log):
    lines = [line for line in log.read_text(errors='replace').splitlines()
             if line.startswith(('VELUM_GUARD_BOOT:', 'VELUM_SYSTEMD_RESULT:', 'GUEST_EXIT:'))]
    boots = []
    for phase, line in zip(GUARD_BOOT_PHASES, lines[::2]):
        match = re.fullmatch('VELUM_GUARD_BOOT:' + phase + ':([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})', line)
        if match:
            boots.append(match[1])
    if len(set(boots)) != 2 or lines[1::2] != ['GUEST_EXIT:0'] * 2 or len(lines) != 4:
        raise SystemExit(f'Expected two distinct, ordered guard boots and successful guest exits, inspect {log}')
    return dict(success=True, mode='guard-reboot', xray=True, passed=GUARD_BOOT_PHASES, boots=boots)


def archive_digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def valid_service_pair(before, after):
    names = {'velum.service', 'velum-owner.service'}
    for sample in (before, after):
        units = sample.get('units')
        if (not isinstance(units, dict) or units.keys() != names
                or type(sample.get('socketInode')) is not int or sample['socketInode'] <= 0):
            return False
        seen = set()
        for unit in units.values():
            if not isinstance(unit, dict) or any(type(unit.get(k)) is not int or unit[k] < 0
                                                 for k in ('usageUs', 'fd', 'mainPid')):
                return False
            members = unit.get('members')
            if (not isinstance(members, dict) or str(unit['mainPid']) not in members or seen.intersection(members)
                    or any(type(pid) is not str or not pid.isascii() or not pid.isdecimal() or int(pid) <= 1
                           or str(int(pid)) != pid or type(start) is not int or start < 0
                           for pid, start in members.items())):
                return False
            seen.update(members)
        daemon = units['velum.service']
        if (daemon['mainPid'] != sample['pid'] or daemon['members'][str(sample['pid'])] != sample['startTicks']
                or type(sample.get('totalFd')) is not int or sample['totalFd'] != sum(u['fd'] for u in units.values())):
            return False
    if before['socketInode'] != after['socketInode']:
        return False
    for name in names:
        first, last = before['units'][name], after['units'][name]
        if (first['members'] != last['members'] or first['mainPid'] != last['mainPid']
                or first['usageUs'] > last['usageUs']):
            return False
    return True


def valid_udp_series(series):
    expected = {}
    for item in PROCESS_ROUTING:
        mode, role, proto, source = item.split('-')
        if mode in ('direct', 'only') and proto == 'udp':
            version = 6 if ':' in source else 4
            expected[f'{mode}-{role}-udp{version}'] = source
    if not isinstance(series, dict) or series.keys() != expected.keys():
        return False
    for key, source in expected.items():
        row = series[key]
        if (not isinstance(row, dict) or row.get('source') != source
                or row.get('sent') != 80 or row.get('lost') != 0
                or any(type(row.get(k)) not in (int, float) or not 0 <= row[k] < float('inf')
                       for k in ('cpuMs', 'totalCpuMs', 'durationMs', 'p50Us', 'p95Us', 'maxUs'))
                or not row['p50Us'] <= row['p95Us'] <= row['maxUs'] or row['durationMs'] <= 0):
            return False
        for sample in (row.get('before'), row.get('after')):
            if not isinstance(sample, dict) or any(type(sample.get(k)) is not int or sample[k] < 0
                                                    for k in ('pid', 'startTicks', 'fd', 'cpuTicks')):
                return False
        before, after = row['before'], row['after']
        if (before['pid'] <= 1 or before['pid'] != after['pid'] or before['startTicks'] != after['startTicks']
                or before['cpuTicks'] > after['cpuTicks']):
            return False
        if not valid_service_pair(before, after):
            return False
        usage = sum(unit['usageUs'] - before['units'][name]['usageUs'] for name, unit in after['units'].items())
        if (row['totalCpuMs'] != usage / 1000 or type(row.get('totalFdDelta')) is not int
                or row['totalFdDelta'] != after['totalFd'] - before['totalFd']):
            return False
    return True


def read_result(log, mode, xray, isolate_time=False, upgrade_sha256=None, udp_series=False):
    lines = log.read_text(errors='replace').splitlines()
    results = [line for line in lines if line.startswith('VELUM_SYSTEMD_RESULT:')]
    exits = [line for line in lines if line.startswith('GUEST_EXIT:')]
    if len(results) != 1 or exits != ['GUEST_EXIT:0']:
        if mode == 'unguarded-matrix' and len(results) == 1:
            if 'Physical DNS egress without guard' in results[0]:
                raise SystemExit(f'Physical DNS egress without guard in split matrix, inspect {log}')
            if 'No verified WireGuard answer without guard' in results[0]:
                raise SystemExit(f'No verified WireGuard answer in split matrix, inspect {log}')
        if mode == 'unguarded-split' and len(results) == 1 and 'Physical DNS egress without guard' in results[0]:
            raise SystemExit(f'Physical DNS egress without guard for the split domain, inspect {log}')
        raise SystemExit(f'Expected one VM result and successful guest exit, inspect {log}')
    result = json.loads(results[0].split(':', 1)[1])
    if udp_series:
        rows = [json.loads(line.split(':', 1)[1]) for line in lines if line.startswith('VELUM_UDP_ROW:')]
        if len(rows) != 8 or 'udpSeries' in result:
            raise SystemExit(f'Expected eight separate UDP rows, inspect {log}')
        result['udpSeries'] = dict(rows)
    polkit_steps = POLKIT_UPDATE_SCENARIOS if mode == 'polkit-update' else POLKIT_SCENARIOS
    if mode == 'polkit-update' and upgrade_sha256:
        polkit_steps = [*polkit_steps[:6], 'bundle-upgrade-pkexec', *polkit_steps[6:]]
    if (result.get('success') is not True or result.get('mode') != mode
            or udp_series and (mode != 'gui-package' or not valid_udp_series(result.get('udpSeries')))
            or result.get('xray') is not xray
            or mode in ('resolved-package', 'unguarded-split', 'unguarded-matrix', 'dns-containment-matrix', 'split-recovery')
            and result.get('isolatedGuestTime') is not isolate_time
            or mode in ('network-manager', 'network-manager-dhcp') and (
                result.get('passed') != (DHCP_SCENARIOS if mode == 'network-manager-dhcp' else NM_SCENARIOS)
                or mode == 'network-manager-dhcp' and result.get('dhcpLeases') != DHCP_LEASES
                or type(result.get('directDNS')) is not int or result['directDNS'] != 0
                or any(type(result.get(key)) is not int or result[key] < 2 for key in NM_COUNTERS))
            or mode == 'network-manager-failover' and not failover_evidence(result)
            or mode in ('gui-package', 'tun-recovery') and (
                result.get('processRouting') != PROCESS_ROUTING or lines.index(results[0]) > lines.index(exits[0]))
            or mode == 'gui-package' and (
                result.get('passed') != (GUI_SCENARIOS[:1] + UPGRADE_SCENARIOS + GUI_SCENARIOS[1:]
                                         if upgrade_sha256 else GUI_SCENARIOS)
                or result.get('upgradeFromSha256') != upgrade_sha256 or result.get('pkexec') != 'mocked')
            or mode == 'polkit-update' and (
                set(result) != ({'success', 'mode', 'xray', 'passed', 'controller', 'agent', 'action', 'pkexec',
                                'deniedExit', 'invalidTokenStatus', 'interruptExit', 'oldTokenStatus'}
                                | ({'upgradeFromSha256'} if upgrade_sha256 else set()))
                or result.get('upgradeFromSha256') != upgrade_sha256
                or lines.index(results[0]) > lines.index(exits[0])
                or type(result.get('interruptExit')) is not int or result['interruptExit'] not in (-2, 126, 130, 254)
                or type(result.get('oldTokenStatus')) is not int or result['oldTokenStatus'] != 401)
            or mode in ('polkit-package', 'polkit-update') and (
                result.get('controller') != 'LinuxServiceController'
                or type(result.get('deniedExit')) is not int or type(result.get('invalidTokenStatus')) is not int
                or result.get('passed') != polkit_steps
                or result.get('pkexec') != 'real'
                or result.get('agent') != 'text' or result.get('action') != 'app.velum.service.control'
                or result.get('deniedExit') != 127 or result.get('invalidTokenStatus') != 401)
            or mode == 'guard-package' and result.get('passed') != GUARD_SCENARIOS
            or mode == 'guard-polkit' and (
                result.get('passed') != [*GUARD_SCENARIOS, 'inactive-denied-active-enable-unlock']
                or result.get('controller') != 'LinuxServiceController' or result.get('pkexec') != 'real'
                or result.get('action') != 'app.velum.guard.control' or result.get('agent') != 'text'
                or type(result.get('deniedExit')) is not int or result['deniedExit'] != 127
                or result.get('session') != 'local-active' or lines.index(results[0]) > lines.index(exits[0]))
            or mode in ('unguarded-matrix', 'dns-containment-matrix') and (
                result.get('passed') != SPLIT_MATRIX_SCENARIOS
                or type(result.get('directDNS')) is not int or result['directDNS'] != 0)
            or mode == 'dns-containment-matrix' and (
                type(result.get('sessionBoundSockets')) is not int or result['sessionBoundSockets'] != 8)
            or mode == 'unguarded-split' and result.get('passed') != SPLIT_PROBE_SCENARIOS
            or mode in ('resolved-package', 'split-recovery') and not resolver_evidence(result)):
        raise SystemExit(f'VM fixture failed, inspect {log}')
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--image', required=True, type=Path, help='Verified Debian 13 genericcloud qcow2')
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--core', type=Path, help='Statically built pinned FD core for TUN recovery')
    mode.add_argument('--gui-package', type=Path, help='Test the GUI controller with a trusted Linux tar.gz and mocked pkexec')
    parser.add_argument('--udp-series', action='store_true', help='Measure repeated UDP4/6 echoes with --gui-package')
    parser.add_argument('--upgrade-from', type=Path, help='Trusted source Linux tar.gz for --gui-package or --polkit-update')
    parser.add_argument('--upgrade-from-sha256', help='Required trusted SHA-256 of --upgrade-from')
    mode.add_argument('--polkit-package', type=Path,
                      help='Test the GUI controller with real text authentication, a trusted archive and --polkit-debs')
    parser.add_argument('--polkit-update', action='store_true',
                        help='Interrupt a real prompt and rotate the client token during --polkit-package reinstall')
    parser.add_argument('--polkit-debs', type=Path, help='Directory with pinned Debian 13.8 pkexec.deb')
    mode.add_argument('--guard-package', type=Path, help='Exercise the packaged guard and WireGuard with real systemd')
    parser.add_argument('--guard-polkit', action='store_true',
                        help='Use real active-seat authorization for the GUI lock in --guard-package')
    parser.add_argument('--guard-reboot', action='store_true',
                        help='Check guard survival after SIGKILL and expiry on reboot with --guard-package')
    parser.add_argument('--nft-debs', type=Path, help='Directory with verified Debian nftables packages for --guard-package')
    parser.add_argument('--resolved-debs', type=Path, help='Run the separate systemd-resolved scenario with --guard-package')
    split = parser.add_mutually_exclusive_group()
    split.add_argument('--network-manager-debs', type=Path,
                       help='Switch two NetworkManager profiles under the guard, requires --resolved-debs')
    parser.add_argument('--network-manager-dhcp', action='store_true',
                        help='Obtain IPv4 leases from the isolated peer, requires --network-manager-debs')
    parser.add_argument('--network-manager-failover', action='store_true',
                        help='Check pinned guard refusal on backup and recovery on primary carrier return, '
                             'requires --network-manager-dhcp')
    split.add_argument('--probe-unguarded-split', action='store_true',
                       help='Diagnose physical split DNS without the guard, requires --resolved-debs')
    split.add_argument('--probe-unguarded-matrix', action='store_true',
                       help='Test IPv4/IPv6 search and route-only DNS without guard, requires --resolved-debs')
    split.add_argument('--dns-containment-matrix', action='store_true',
                       help='Require WireGuard default DNS and unavailable private zones in TUN, requires --resolved-debs')
    split.add_argument('--split-recovery', action='store_true',
                       help='Test a matching TUN split domain under the guard, requires --resolved-debs')
    parser.add_argument('--isolate-guest-time', action='store_true',
                        help='Stop guest timesyncd only for the unguarded stage, requires --resolved-debs')
    parser.add_argument('--daemon', type=Path, help='Statically built Linux daemon, required with --core')
    parser.add_argument('--xray', type=Path, help='Exercise the XHTTP companion on profile switch')
    parser.add_argument('--log', required=True, type=Path)
    args = parser.parse_args()
    if os.geteuid() == 0:
        parser.error('Run as an ordinary user without sudo')

    if args.udp_series and not args.gui_package:
        parser.error('--udp-series requires --gui-package')
    if args.upgrade_from or args.upgrade_from_sha256 is not None:
        if not ((args.gui_package or args.polkit_update) and args.upgrade_from and args.upgrade_from.is_file()
                and re.fullmatch('[0-9a-f]{64}', args.upgrade_from_sha256 or '')):
            parser.error('Use --gui-package or --polkit-update with a regular --upgrade-from file and --upgrade-from-sha256 (64 lowercase hex digits)')
    if args.core and not args.daemon:
        parser.error('--core requires --daemon')
    if not args.core and (args.daemon or args.xray):
        parser.error('Package checks use only binaries from the archive')
    if args.polkit_update and not args.polkit_package:
        parser.error('--polkit-update requires --polkit-package')
    if args.guard_polkit and (not args.guard_package or args.resolved_debs or args.guard_reboot):
        parser.error('--guard-polkit requires --guard-package without resolver or reboot options')
    if bool(args.polkit_debs) != bool(args.polkit_package or args.guard_polkit):
        parser.error('Use --polkit-debs with --polkit-package or --guard-polkit')
    if bool(args.nft_debs) != bool(args.guard_package):
        parser.error('Use --guard-package and --nft-debs together')
    if args.guard_reboot and (not args.guard_package or args.resolved_debs):
        parser.error('--guard-reboot requires --guard-package and excludes --resolved-debs')
    if args.resolved_debs and not args.guard_package:
        parser.error('--resolved-debs requires --guard-package and --nft-debs')
    if (args.probe_unguarded_split or args.probe_unguarded_matrix or args.dns_containment_matrix
            or args.split_recovery or args.isolate_guest_time) and not args.resolved_debs:
        parser.error('DNS diagnostics require --resolved-debs')

    if args.network_manager_debs and (not args.resolved_debs or args.isolate_guest_time):
        parser.error('--network-manager-debs requires --resolved-debs and excludes --isolate-guest-time')
    if args.network_manager_dhcp and not args.network_manager_debs:
        parser.error('--network-manager-dhcp requires --network-manager-debs')

    if args.network_manager_failover and not args.network_manager_dhcp:
        parser.error('--network-manager-failover requires --network-manager-dhcp')

    image = args.image.resolve(strict=True)
    probe = ROOT / 'scripts/testdata/linux_gui_vm.dart'
    package = args.gui_package or args.guard_package or args.polkit_package
    bundle = {'velum-linux-x64.tar.gz': package} if package else {
        'bin/sing-box': args.core,
        'bin/velumd': args.daemon,
        'scripts/install-linux-service.sh': ROOT / 'scripts/install-linux-service.sh',
        'scripts/uninstall-linux-service.sh': ROOT / 'scripts/uninstall-linux-service.sh',
        'scripts/linux-guard/velum_guard.py': ROOT / 'scripts/linux-guard/velum_guard.py',
        'scripts/linux_service_installer.py': ROOT / 'scripts/linux_service_installer.py',
        'packaging/linux/velum-service-control': ROOT / 'packaging/linux/velum-service-control',
        'packaging/linux/app.velum.service.policy': ROOT / 'packaging/linux/app.velum.service.policy',
    }
    if args.upgrade_from:
        bundle['legacy.tar.gz'] = args.upgrade_from
    if args.xray:
        bundle['bin/xray'] = args.xray
    fixture = ROOT / 'scripts/testdata/linux-systemd-recovery.py'
    inputs = [image, fixture, *bundle.values()]
    if args.gui_package or args.polkit_debs:
        inputs.append(probe)
    if args.polkit_debs:
        polkit_fixture = ROOT / 'scripts/testdata/linux-polkit.py'
        inputs.extend([polkit_fixture, args.polkit_debs / 'pkexec.deb'])
    if args.guard_package:
        guard_fixture = ROOT / 'scripts/testdata/linux-guard-recovery.py'
        inputs.extend([guard_fixture, *(args.nft_debs / (key + '.deb') for key in NFT_DEBS)])
    if args.guard_reboot:
        boot_fixture = ROOT / 'scripts/testdata/linux-service-boot.py'
        guard_boot_fixture = ROOT / 'scripts/testdata/linux-guard-boot.py'
        inputs.extend([boot_fixture, guard_boot_fixture])
    if args.resolved_debs:
        resolved_fixture = ROOT / 'scripts/testdata/linux-resolved-recovery.py'
        inputs.extend([resolved_fixture, *(args.resolved_debs / (key + '.deb') for key in RESOLVED_DEBS)])
    if args.network_manager_debs:
        inputs.extend(args.network_manager_debs / (key + '.deb') for key in NM_DEBS)
    if args.log.exists() and any(args.log.samefile(path) for path in inputs):
        parser.error('The diagnostic log must not overwrite an input file')

    with tempfile.TemporaryDirectory(prefix='velum-systemd-vm-') as tmp:
        work = Path(tmp)
        seed = work / 'seed'
        for name, source in bundle.items():
            dest = seed / 'bundle' / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(source.resolve(strict=True), dest)
        if args.upgrade_from:
            # Verify the exact bytes destined for the read-only ISO.
            digest = archive_digest(seed / 'bundle/legacy.tar.gz')
            if digest != args.upgrade_from_sha256:
                parser.error('Source archive SHA-256 mismatch')
            if digest == archive_digest(seed / 'bundle/velum-linux-x64.tar.gz'):
                parser.error('Upgrade requires distinct archives')
        if args.guard_package:
            stage_debs(args.nft_debs, seed / 'nft-debs', NFT_DEBS)
            shutil.copyfile(guard_fixture, seed / 'guard-qa.py')
        if args.resolved_debs:
            stage_debs(args.resolved_debs, seed / 'resolved-debs', RESOLVED_DEBS)
            shutil.copyfile(resolved_fixture, seed / 'resolved-qa.py')
            if args.network_manager_debs:
                stage_debs(args.network_manager_debs, seed / 'nm-debs', NM_DEBS, max_size=2_500_000)
                if args.network_manager_dhcp:
                    (seed / 'nm-dhcp').touch()
                if args.network_manager_failover:
                    (seed / 'nm-failover').touch()
            if args.probe_unguarded_split:
                (seed / 'probe-unguarded-split').touch()
            if args.dns_containment_matrix:
                (seed / 'dns-containment-matrix').touch()
            if args.probe_unguarded_matrix:
                (seed / 'probe-unguarded-matrix').touch()
            if args.split_recovery:
                (seed / 'split-recovery').touch()
            if args.isolate_guest_time:
                (seed / 'isolate-guest-time').touch()
        if args.udp_series:
            (seed / 'udp-series').touch()
        shutil.copyfile(fixture, seed / 'recovery.py')
        entry = 'recovery.py'
        if args.polkit_debs:
            stage_debs(args.polkit_debs, seed / 'polkit-debs', POLKIT_DEBS)
            if args.polkit_update:
                (seed / 'polkit-update').touch()
            if args.polkit_package:
                entry = 'polkit-qa.py'
            shutil.copyfile(polkit_fixture, seed / 'polkit-qa.py')
        if args.gui_package or args.polkit_debs:
            subprocess.run(['dart', 'compile', 'exe', str(probe), '-o', str(seed / 'bundle/gui-qa')], check=True)
        (seed / 'meta-data').write_text('instance-id: velum-f2-systemd\nlocal-hostname: velum-f2-disposable\n')
        (seed / 'network-config').write_text('version: 2\nethernets: {}\n')
        if args.guard_reboot:
            shutil.copyfile(boot_fixture, seed / 'boot.py')
            shutil.copyfile(guard_boot_fixture, seed / 'guard-boot.py')
        (seed / 'user-data').write_text(GUARD_BOOT_CLOUD if args.guard_reboot else f'''#cloud-config
runcmd:
  - mkdir -p /mnt/velum-f2
  - mount -o ro,nosuid,nodev /dev/sr0 /mnt/velum-f2
  - echo no-host-network > /run/velum-f2-disposable
  - systemctl mask --runtime --now serial-getty@ttyS0.service
  - sh -c 'env VELUM_DISPOSABLE_VM=1 python3 -I /mnt/velum-f2/{entry} > /dev/ttyS0 2>&1; echo GUEST_EXIT:$? > /dev/ttyS0'
  - systemctl poweroff
''')
        # Rationalized Rock Ridge gives root-owned, read-only files while retaining execute bits.
        subprocess.run(['genisoimage', '-quiet', '-output', str(work / 'seed.iso'),
                        '-volid', 'cidata', '-joliet', '-r', str(seed)], check=True)
        subprocess.run(['qemu-img', 'create', '-q', '-f', 'qcow2', '-F', 'qcow2',
                        '-b', str(image), str(work / 'disk.qcow2')], check=True)
        args.log.parent.mkdir(parents=True, exist_ok=True)
        # No TAP, host forwarding, bridge, shared host filesystem, or external NIC.
        with args.log.open('w') as log:
            # The NIC-less image waits for networking before cloud-init. The
            # resolver scenario then deliberately waits out negative lookups
            # across a peer outage, carrier loss and service restart.
            timeout = 480 if args.resolved_debs or args.guard_reboot or args.guard_polkit or args.upgrade_from else 240
            if args.udp_series:
                timeout += 70
            subprocess.run([
                'qemu-system-x86_64', '-accel', 'kvm', '-cpu', 'host', '-m', '1024', '-smp', '2',
                '-display', 'none', '-serial', 'stdio', '-monitor', 'none', '-nic', 'none',
                *([] if args.guard_reboot else ['-no-reboot']),
                '-drive', 'file=disk.qcow2,if=virtio,format=qcow2',
                '-drive', 'file=seed.iso,media=cdrom,readonly=on',
            ], cwd=work, stdout=log, stderr=subprocess.STDOUT, timeout=timeout, check=True)

    if args.guard_reboot:
        print(json.dumps(read_guard_boot(args.log), indent=2))
        return
    expected = 'guard-package' if args.guard_package else 'gui-package' if args.gui_package else 'tun-recovery'
    if args.guard_polkit:
        expected = 'guard-polkit'
    if args.polkit_package:
        expected = 'polkit-update' if args.polkit_update else 'polkit-package'
    if args.resolved_debs:
        expected = 'unguarded-split' if args.probe_unguarded_split else 'resolved-package'
        if args.dns_containment_matrix:
            expected = 'dns-containment-matrix'
        if args.probe_unguarded_matrix:
            expected = 'unguarded-matrix'
        if args.split_recovery:
            expected = 'split-recovery'
        if args.network_manager_debs:
            expected = 'network-manager-dhcp' if args.network_manager_dhcp else 'network-manager'
            if args.network_manager_failover:
                expected = 'network-manager-failover'
    result = read_result(args.log, expected, bool(package or args.xray), args.isolate_guest_time,
                         args.upgrade_from_sha256, args.udp_series)
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
