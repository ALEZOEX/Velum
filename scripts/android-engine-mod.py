"""Prepare private copies for the Android build only. Never edit GOMODCACHE."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys


def patch(name, version, checksum, source, digest, old, new):
    module = f'github.com/sagernet/{name}'
    metadata = json.loads(subprocess.check_output(['go', 'mod', 'download', '-json', module]))
    if metadata.get('Version') != version or metadata.get('Sum') != checksum:
        raise SystemExit(f'Review Android detach fix before updating {module}')
    dest = folder / name
    # Copy file data, never hardlink or chmod shared dependencies.
    shutil.copytree(metadata['Dir'], dest, copy_function=shutil.copyfile)
    target = dest / source
    data = target.read_bytes()
    if hashlib.sha256(data).hexdigest() != digest or data.count(old) != 1:
        raise SystemExit(f'Unexpected {target.name} in {module}')
    target.write_bytes(data.replace(old, new))
    subprocess.run(['go', 'mod', 'edit', f'-modfile={modfile}', f'-replace={module}={dest}'], check=True)


if __name__ == '__main__':
    folder = Path(sys.argv[1]).resolve()
    modfile = folder / 'mobile.mod'
    shutil.copyfile('go.mod', modfile)
    shutil.copyfile('go.sum', folder / 'mobile.sum')
    patch('sing-tun', 'v0.7.3', 'h1:MFnAir+l24ElEyxdfwtY8mqvUUL9nPnL9TDYLkOmVes=',
          'stack_gvisor_filter.go', '9fc5164671a89a8aec5c2d9929af360e774a2a74f38364ac512d268ad23ede4b',
          b'\tw.LinkEndpoint.Attach(&networkDispatcherFilter',
          b'\tif dispatcher == nil {\n\t\tw.LinkEndpoint.Attach(nil)\n\t\treturn\n\t}\n'
          b'\tw.LinkEndpoint.Attach(&networkDispatcherFilter')
    # The Android TUN always uses the readv dispatcher. Its stop event must
    # remain open until the reader exits. This block runs once per attachment.
    patch('gvisor', 'v0.0.0-20250325023245-7a9c0f5725fb', 'h1:pprQtDqNgqXkRsXn+0E8ikKOemzmum8bODjSfDene38=',
          'pkg/tcpip/link/fdbased/endpoint.go', '4fc926e0708cccfb33961bffb46a86e7589508732276963c6875c5ba92d96006',
          b'\t\te.Wait()\n\t\treturn',
          b'\t\te.Wait()\n\t\tfor _, d := range e.inboundDispatchers {\n'
          b'\t\t\tif reader, ok := d.(*readVDispatcher); ok {\n'
          b'\t\t\t\t_ = unix.Close(reader.EFD)\n\t\t\t}\n\t\t}\n\t\treturn')
