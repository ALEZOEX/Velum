"""Run installer and TUN recovery tests in a disposable, NIC-less QEMU VM."""
import argparse
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--image', required=True, type=Path, help='Verified Debian 13 genericcloud qcow2')
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--core', type=Path, help='Statically built pinned FD core for TUN recovery')
    mode.add_argument('--gui-package', type=Path, help='Test the GUI controller with a trusted Linux tar.gz and mocked pkexec')
    parser.add_argument('--daemon', type=Path, help='Statically built Linux daemon, required with --core')
    parser.add_argument('--xray', type=Path, help='Exercise the XHTTP companion on profile switch')
    parser.add_argument('--log', required=True, type=Path)
    args = parser.parse_args()
    if os.geteuid() == 0:
        parser.error('Run as an ordinary user without sudo')

    if args.core and not args.daemon:
        parser.error('--core requires --daemon')
    if args.gui_package and (args.daemon or args.xray):
        parser.error('--gui-package uses only binaries from the archive')

    image = args.image.resolve(strict=True)
    probe = ROOT / 'scripts/testdata/linux_gui_vm.dart'
    bundle = {'velum-linux-x64.tar.gz': args.gui_package} if args.gui_package else {
        'bin/sing-box': args.core,
        'bin/velumd': args.daemon,
        'scripts/install-linux-service.sh': ROOT / 'scripts/install-linux-service.sh',
        'scripts/uninstall-linux-service.sh': ROOT / 'scripts/uninstall-linux-service.sh',
        'scripts/linux_service_installer.py': ROOT / 'scripts/linux_service_installer.py',
        'packaging/linux/velum-service-control': ROOT / 'packaging/linux/velum-service-control',
        'packaging/linux/app.velum.service.policy': ROOT / 'packaging/linux/app.velum.service.policy',
    }
    if args.xray:
        bundle['bin/xray'] = args.xray
    fixture = ROOT / 'scripts/testdata/linux-systemd-recovery.py'
    inputs = [image, fixture, *bundle.values()]
    if args.gui_package:
        inputs.append(probe)
    if args.log.exists() and any(args.log.samefile(path) for path in inputs):
        parser.error('The diagnostic log must not overwrite an input file')

    with tempfile.TemporaryDirectory(prefix='velum-systemd-vm-') as tmp:
        work = Path(tmp)
        seed = work / 'seed'
        for name, source in bundle.items():
            dest = seed / 'bundle' / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(source.resolve(strict=True), dest)
        if args.gui_package:
            subprocess.run(['dart', 'compile', 'exe', str(probe), '-o', str(seed / 'bundle/gui-qa')], check=True)
        shutil.copyfile(fixture, seed / 'recovery.py')
        (seed / 'meta-data').write_text('instance-id: velum-f2-systemd\nlocal-hostname: velum-f2-disposable\n')
        (seed / 'network-config').write_text('version: 2\nethernets: {}\n')
        (seed / 'user-data').write_text('''#cloud-config
runcmd:
  - mkdir -p /mnt/velum-f2
  - mount -o ro,nosuid,nodev /dev/sr0 /mnt/velum-f2
  - echo no-host-network > /run/velum-f2-disposable
  - systemctl mask --runtime --now serial-getty@ttyS0.service
  - sh -c 'env VELUM_DISPOSABLE_VM=1 python3 -I /mnt/velum-f2/recovery.py > /dev/ttyS0 2>&1; echo GUEST_EXIT:$? > /dev/ttyS0'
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
            subprocess.run([
                'qemu-system-x86_64', '-accel', 'kvm', '-cpu', 'host', '-m', '1024', '-smp', '2',
                '-display', 'none', '-serial', 'stdio', '-monitor', 'none', '-no-reboot', '-nic', 'none',
                '-drive', 'file=disk.qcow2,if=virtio,format=qcow2',
                '-drive', 'file=seed.iso,media=cdrom,readonly=on',
            ], cwd=work, stdout=log, stderr=subprocess.STDOUT, timeout=240, check=True)

    lines = args.log.read_text(errors='replace').splitlines()
    results = [line for line in lines if line.startswith('VELUM_SYSTEMD_RESULT:')]
    if len(results) != 1:
        raise SystemExit(f'Expected one VM test result, inspect {args.log}')
    result = json.loads(results[0].split(':', 1)[1])
    print(json.dumps(result, indent=2))
    expected = 'gui-package' if args.gui_package else 'tun-recovery'
    if (result['success'] is not True or 'GUEST_EXIT:0' not in lines or result.get('mode') != expected
            or result.get('xray') != bool(args.gui_package or args.xray)):
        raise SystemExit(f'VM fixture failed, inspect {args.log}')


if __name__ == '__main__':
    main()
