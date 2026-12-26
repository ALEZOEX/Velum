"""Windows WFP lab only. Leave inbound policy to the VM administrator."""
import hashlib
from pathlib import Path

MODULE = 'github.com/sagernet/sing-tun'
VERSION = 'v0.7.3'
CHECKSUM = 'h1:MFnAir+l24ElEyxdfwtY8mqvUUL9nPnL9TDYLkOmVes='
SOURCE = 'stack_system_windows.go'
SOURCE_HASH = '8f63d402e70818c288a54b8cfe23986fcb45bc2f1516e99052eb1ab65cb5e45b'


def patch_windows_tun(module: Path):
    """Operate only on the caller's verified private copy, never GOMODCACHE."""
    target = module / SOURCE
    data = target.read_bytes()
    if hashlib.sha256(data).hexdigest() != SOURCE_HASH:
        raise SystemExit('Review Windows firewall behavior against the pinned sing-tun source')
    # Compile this assertion even without the with_gvisor tag. Otherwise the
    # stub builds successfully and fails only when the VM starts its peer.
    require_gvisor = b'var _ GVisorTun = (*NativeTun)(nil)\n\n'
    # Keep the firewall writer disabled even for a misconfigured system or
    # mixed stack. The fixture must explicitly select stack "gvisor".
    imports = data.index(b'\t"os"')
    windows = data.index(b'\n\t"golang.org/x/sys/windows"')
    function = data.index(b'func fixWindowsFirewall')
    body = data.index(b'\tabsPath, err :=')
    end = data.index(b'\n}', body)
    target.write_bytes(data[:imports] + data[windows:function] + require_gvisor
                       + data[function:body] + b'\treturn nil' + data[end:])
