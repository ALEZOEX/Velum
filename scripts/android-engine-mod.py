"""Prepare private copies for the Android build only. Never edit GOMODCACHE."""
import base64
import hashlib
import json
from pathlib import Path
import runpy
import shutil
import subprocess
import sys


WG = runpy.run_path(str(Path(__file__).resolve().with_name('wireguard_compat.py')))
DNS = runpy.run_path(str(Path(__file__).resolve().with_name('dns_transport_compat.py')))
BUILD_DIR = './.velum-android-modules'


def module_path(dest):
    # Notice generation uses a separate directory and never follows a link
    # from the checkout. Only a build writes these paths into a shared object.
    if dest.parent == Path(BUILD_DIR):
        return f'{BUILD_DIR}/{dest.name}'
    return str(dest.resolve())


def verify_library(library):
    info = json.loads(subprocess.check_output(['go', 'version', '-m', '-json', library]))
    if not any(d['Path'] == 'github.com/xtls/xray-core' for d in info['Deps']):
        raise SystemExit(f'Missing Xray in {library}')
    wireguard = [d for d in info['Deps'] if d['Path'] == WG['MODULE']]
    expected = {'Path': WG['MODULE'], 'Version': WG['VERSION'],
                'Replace': {'Path': f"{BUILD_DIR}/wireguard-go", 'Version': '(devel)'}}
    if wireguard != [expected]:
        raise SystemExit(f'Expected the patched WireGuard dependency in {library}')


def checked_source(module, version, checksum):
    metadata = json.loads(subprocess.check_output(
        ['go', 'mod', 'download', '-json', f'-modfile={modfile}', module]))
    if metadata.get('Version') != version or metadata.get('Sum') != checksum:
        raise SystemExit(f'Review Android dependency before updating {module}')
    # Recompute Go's h1 over the extracted files. The cached .ziphash alone
    # cannot detect a local edit to the source used by copytree or the linker.
    src = Path(metadata['Dir'])
    digest = hashlib.sha256()
    for name in sorted(p.relative_to(src).as_posix() for p in src.rglob('*') if p.is_file()):
        sha = hashlib.sha256((src / name).read_bytes()).hexdigest()
        digest.update(f"{sha}  {metadata['Path']}@{version}/{name}\n".encode())
    if 'h1:' + base64.b64encode(digest.digest()).decode() != checksum:
        raise SystemExit(f'Unexpected Android dependency contents in {module}')
    return metadata


def private_copy(module, version, checksum):
    metadata = checked_source(module, version, checksum)
    dest = folder / Path(module).name
    # Copy file data, never hardlink or chmod shared dependencies.
    shutil.copytree(metadata['Dir'], dest, copy_function=shutil.copyfile)
    subprocess.run(['go', 'mod', 'edit', f'-modfile={modfile}', f'-replace={module}={module_path(dest)}'], check=True)
    return dest


def patch(name, version, checksum, source, digest, old, new):
    target = private_copy(f'github.com/sagernet/{name}', version, checksum) / source
    data = target.read_bytes()
    if hashlib.sha256(data).hexdigest() != digest or data.count(old) != 1:
        raise SystemExit(f'Unexpected {target.name} in {name}')
    target.write_bytes(data.replace(old, new))


def scope_xhttp(metadata):
    # A standalone Xray process exits on disconnect. The Android process lives
    # across profiles, so its client pools and sockets need a session lifetime.
    dest = folder / 'xray'
    shutil.copytree(metadata['Dir'], dest, copy_function=shutil.copyfile)
    subprocess.run(['go', 'mod', 'edit', f'-modfile={modfile}',
                    f'-replace=github.com/xtls/xray-core={module_path(dest)}'], check=True)
    split = dest / 'transport/internet/splithttp'
    split.chmod(0o700)
    shutil.copyfile(Path(__file__).parent / 'android-xray/session.go', split / 'velum_session.go')
    dialer = split / 'dialer.go'
    data = dialer.read_text()
    for before, after in (
        ('globalDialerMap    map[dialerConf]*XmuxManager', ''),
        ('if globalDialerMap == nil {\n\t\tglobalDialerMap = make(map[dialerConf]*XmuxManager)\n\t}',
         'pool := poolFrom(ctx)\n\tglobalDialerMap := pool.clients'),
        ('return createHTTPClient(dest, streamSettings)', 'return pool.createHTTPClient(dest, streamSettings)'),
        ('func createHTTPClient(', 'func (pool *sessionPool) createHTTPClient('),
        ('internet.DialSystem(ctxInner, dest,', 'pool.dial(ctxInner, dest,'),
        ('internet.DialSystem(ctx, dest,', 'pool.dial(ctx, dest,'),
        ('(stat.Connection, error) {', '(stat.Connection, error) {\n'
         '\tif pool := poolFrom(ctx); pool == nil || pool.ctx.Err() != nil { return nil, context.Canceled }'),
    ):
        if data.count(before) != 1:
            raise SystemExit('Review XHTTP session lifetime against the pinned source')
        data = data.replace(before, after)
    dialer.write_text(data)

    worker = dest / 'app/proxyman/inbound/worker.go'
    data = worker.read_text()
    callback = 'func (w *tcpWorker) callback(conn stat.Connection) {'
    if data.count(callback) != 1:
        raise SystemExit('Review Xray SOCKS association lifetime')
    # Capture the original socket before any stats wrapper changes conn.
    worker.write_text(data.replace(callback, callback + '\n\toriginal := conn'
                      '\n\tdefer context.AfterFunc(w.ctx, func() { _ = original.Close() })()'))


def android_probe_deadline(source):
    # SOCKS, CONNECT and Upgrade clients can block on replies after
    # TCP connect. Interrupt only marked, single-use diagnostic sockets.
    # A transport may reset deadlines during its handshake, so always
    # close the underlying TCP socket at cancellation.
    if hashlib.sha256(source).hexdigest() != 'f4b5c6e915edf3b8ec3946a604ae051889cd6cce9e1df85fa3f9d3d787f96f13':
        raise SystemExit('Review probe deadlines against the pinned dialer')
    target = b'func (d *DefaultDialer) DialContext(ctx context.Context, network string, address M.Socksaddr) (net.Conn, error) {'
    if source.count(target) != 1:
        raise SystemExit('Unexpected Android dialer source')
    return source.replace(target, b'''type probeDeadlineKey struct{}

func WithProbeDeadline(ctx context.Context) context.Context {
\treturn context.WithValue(ctx, probeDeadlineKey{}, ctx)
}

func (d *DefaultDialer) DialContext(ctx context.Context, network string, address M.Socksaddr) (net.Conn, error) {
\tconn, err := d.dialContext(ctx, network, address)
\tif probe, ok := ctx.Value(probeDeadlineKey{}).(context.Context); ok && err == nil && N.NetworkName(network) == N.NetworkTCP {
\t\tcontext.AfterFunc(probe, func() { _ = conn.Close() })
\t}
\treturn conn, err
}

func (d *DefaultDialer) dialContext(ctx context.Context, network string, address M.Socksaddr) (net.Conn, error) {''')


def android_pool_lifetime(box):
    # HTTP/2 sends its preface before publishing the connection in the pool.
    # A reset only sees published clients. Bind the physical dial to the
    # service context, including cleartext gRPC, never to one probe.
    http = box / 'transport/v2rayhttp'
    # copytree preserves the read-only module directory in this private copy.
    http.chmod(0o700)
    source = Path(__file__).resolve().with_name('android-singbox') / 'pool.go'
    with (http / 'velum_pool.go').open('xb') as dest:
        dest.write(source.read_bytes())
    for module, digest, before, after in (
        ('v2raygrpclite', 'c499c71ef4eb9eacaa558f3fbfd505d9963149917077c298dec08f0013e909e1',
         '\tvar host string', '\tdialer = v2rayhttp.BindPool(ctx, dialer)\n\tvar host string'),
        ('v2rayhttp', '41c800d36133319e4ec087579713ce3c0e78b5ddd7f2690b1c84c82e9c013d6c',
         '\t\ttransport = &http2.Transport{',
         '\t\tdialer = BindPool(ctx, dialer)\n\t\ttransport = &http2.Transport{'),
    ):
        path = box / 'transport' / module / 'client.go'
        if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            raise SystemExit(f'Review Android session shutdown for {module}')
        client = path.read_text()
        if client.count(before) != 1:
            raise SystemExit(f'Unexpected Android pool setup for {module}')
        client = client.replace(before, after)
        if module == 'v2rayhttp':
            # ResetTransport returns the same HTTP/2 transport. Reassigning
            # that field concurrently with a pending RoundTrip is a race.
            reset = '\tc.transport = ResetTransport(c.transport)'
            if client.count(reset) != 1:
                raise SystemExit('Unexpected Android HTTP/2 transport reset')
            client = client.replace(reset, '\tif c.http2 {\n\t\tResetTransport(c.transport)\n\t} else {\n\t'
                                    + reset + '\n\t}')
        path.write_text(client)


def android_stream_setup(box):
    # RoundTrip publishes the response concurrently with Read and Close.
    # Let cancellation publish net.ErrClosed first when needed. Dispose of
    # a late response without closing the pooled HTTP/2 socket. Server-side
    # connections already have their reader and never use this path.
    for module, name, setup, reader, digest in (
        ('v2rayhttp', 'HTTP2Conn', 'Setup', 'reader',
         '268c2859984d9826edf89eaa82950abfa9570d92eee642cfe0b478d6048c04c9'),
        ('v2raygrpclite', 'GunConn', 'setup', 'rawReader',
         'ed1e07be25106995544b6711a52e1b2a82b53b2e9dc93f69995513e405bb75db'),
    ):
        path = box / 'transport' / module / 'conn.go'
        if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            raise SystemExit(f'Review Android stream setup for {module}')
        source = path.read_text()
        if module == 'v2raygrpclite':
            source = source.replace('\t"os"', '\t"os"\n\t"sync"')
        start = f'func (c *{name}) {setup}(reader io.Reader, err error) {{\n'
        end = f'\treturn common.Close(c.{reader}, c.writer)'
        for old, new in (
            (f'type {name} struct {{', f'type {name} struct {{\n\tpublish *sync.Once'),
            ('create: make(chan struct{}),', 'create: make(chan struct{}),\n\t\tpublish: new(sync.Once),'),
            (start, start + '\tc.publish.Do(func() {\n'),
            ('\tclose(c.create)', '\tclose(c.create)\n\treader = nil\n\t})\n'
             '\tif reader != nil { _ = common.Close(reader) }'),
            ('if c.reader == nil {\n\t\t<-c.create', 'if c.create != nil {\n\t\t<-c.create'),
            (end, f'\tif c.create != nil {{ c.{setup}(nil, net.ErrClosed) }}\n' + end),
        ):
            if source.count(old) != 1:
                raise SystemExit(f'Unexpected Android stream setup for {module}')
            source = source.replace(old, new)
        path.write_text(source)


def android_wireguard(source):
    # In v1.12.12 NewEndpoint allocates a gVisor stack, but the endpoint
    # manager skips Close before Start (CheckConfig and abandoned candidates).
    # Hold the validated options until Start. Only the userspace device is
    # supported: its Start just queues EventUp, which ignores Up's bind error.
    # Call Up synchronously instead so a refused Android protect aborts Start.
    # Keep one device per endpoint and pin its configured IP and port before
    # IpcSet creates peers. Authenticated roaming cannot change the destination.
    # A peer address change requires importing its updated .conf.
    # See TestWireGuardCandidateLifetime, TestWireGuardProtectRefusal and
    # TestWireGuardPinnedPeerAndSingleDevice.
    if hashlib.sha256(source).hexdigest() != 'd561007a77d5029c26c644c85318504c7c45ac1da09041525db8c3689834c5f6':
        raise SystemExit('Review Android WireGuard lifecycle against the pinned source')
    data = source.decode()
    for before, after in (
        ('\t"strings"\n', '\t"strings"\n\t"sync"\n'),
        ('\ttunDevice      Device', '\tdeviceOptions  DeviceOptions\n\ttunDevice      Device\n'
         '\tstartOnce      sync.Once\n\tstartErr       error'),
        ('\ttunDevice, err := NewDevice(deviceOptions)\n\tif err != nil {\n'
         '\t\treturn nil, E.Cause(err, "create WireGuard device")\n\t}',
         '\tif options.System {\n\t\treturn nil, E.New("Android requires userspace WireGuard")\n\t}'),
        ('\t\ttunDevice:      tunDevice,', '\t\tdeviceOptions:  deviceOptions,'),
        ('\tvar bind conn.Bind', '\te.startOnce.Do(func() { e.startErr = e.startDevice() })\n'
         '\treturn e.startErr\n}\n\nfunc (e *Endpoint) startDevice() error {\n\tvar bind conn.Bind'),
        ('\terr := e.tunDevice.Start()', '\tvar err error\n\te.tunDevice, err = NewDevice(e.deviceOptions)'),
        ('\terr = wgDevice.IpcSet(ipcConf)', '\twgDevice.DisableSomeRoamingForBrokenMobileSemantics()\n'
         '\terr = wgDevice.IpcSet(ipcConf)'),
        ('\t\treturn E.Cause(err, "setup wireguard: \\n", ipcConf)',
         '\t\twgDevice.Close()\n\t\treturn E.New("invalid WireGuard configuration")\n\t}\n'
         '\tif err = wgDevice.Up(); err != nil {\n\t\twgDevice.Close()\n'
         '\t\treturn E.Cause(err, "open WireGuard sockets")'),
    ):
        if data.count(before) != 1:
            raise SystemExit('Unexpected Android WireGuard endpoint source')
        data = data.replace(before, after)
    return data.encode()


def prepare_xray():
    # The v26.10.31 tag is not a valid Go version for this module path.
    xray = checked_source('github.com/xtls/xray-core', 'v1.260327.1-0.20261031132019-a4a3dff5b20c',
                          'h1:XijTasBJ2fImHZo1GoAgSfHuDqloQGYHEADLy9CgrJ8=')
    origin = json.loads(Path(xray['Info']).read_text()).get('Origin', {})
    if origin.get('Hash') != 'a4a3dff5b20c2faae567b742c172c7b95e75c083':
        raise SystemExit('Unexpected Xray v26.10.31 commit')
    scope_xhttp(xray)
    checked_source('golang.org/x/net', 'v0.61.0',
                   'h1:RR+6j/BTBCrggOLugxa+66R8FvoN6MHlzDlZIbN9YFw=')
    checked_source('github.com/quic-go/qpack', 'v0.6.0',
                   'h1:g7W+BMYynC1LbYLSqRt8PBg5Tgwxn214ZZR34VIOjz8=')
    checked_source('velum/qpack051', 'v0.5.1',
                   'h1:giqksBPnT/HDtZ6VhtFKgoLOWmlyo9Ei6u9PqzIMbhI=')

    # Xray needs qpack 0.6, while the sing-box fork still calls DecodeFull
    # from 0.5.1. Change only the import paths in the verified private fork.
    quic = private_copy('github.com/sagernet/quic-go', 'v0.52.0-sing-box-mod.3',
                        'h1:ySqffGm82rPqI1TUPqmtHIYd12pfEGScygnOxjTL56w=')
    old = b'"github.com/quic-go/qpack"'
    for name in ('client', 'conn', 'headers', 'http_stream', 'request_writer', 'response_writer', 'server'):
        path = quic / 'http3' / f'{name}.go'
        data = path.read_bytes()
        if data.count(old) != 1:
            raise SystemExit(f'Unexpected qpack import in {path.name}')
        path.write_bytes(data.replace(old, b'"velum/qpack051"'))


if __name__ == '__main__':
    folder = Path(sys.argv[1])
    if len(sys.argv) == 4 and sys.argv[2] == '--verify':
        verify_library(sys.argv[3])
        sys.exit(0)
    modfile = folder / 'mobile.mod'
    shutil.copyfile('xray.mod', modfile)
    shutil.copyfile('xray.sum', folder / 'mobile.sum')
    prepare_xray()
    # Match the sing-box v1.12.12 endpoint implementation used on desktop.
    WG['patch_wireguard'](private_copy(WG['MODULE'], WG['VERSION'], WG['CHECKSUM']))
    box = private_copy('github.com/sagernet/sing-box', 'v1.12.12',
                       'h1:brSb4zdL5CfqXB0ss1jrT+srPUbKanyWhbswkte/z5Y=')
    DNS['patch_dns_transport'](box)
    android_stream_setup(box)
    android_pool_lifetime(box)
    dialer = box / 'common/dialer/default.go'
    dialer.write_bytes(android_probe_deadline(dialer.read_bytes()))
    endpoint = box / 'transport/wireguard/endpoint.go'
    endpoint.write_bytes(android_wireguard(endpoint.read_bytes()))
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
