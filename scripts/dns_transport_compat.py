"""Isolate request cancellation from the lifetime of sing-box 1.12.12 UDP DNS."""
import hashlib
from pathlib import Path


SOURCE = 'dns/transport/udp.go'
SOURCE_HASH = 'c61c09b29a3cae26d6712b3ed66c86c3af2c1d4791e8cadc04d50f7011c12032'


def patch_dns_transport(module: Path):
    """Apply only to a full, verified private copy of the pinned module."""
    path = module / SOURCE
    original = path.read_bytes()
    if hashlib.sha256(original).hexdigest() != SOURCE_HASH:
        raise SystemExit('Review UDP DNS lifecycle against the pinned source')
    source = original.decode()

    def change(before, after):
        nonlocal source
        if source.count(before) != 1:
            raise SystemExit('Unexpected UDP DNS transport source')
        source = source.replace(before, after)

    # The router reuses a transport after Close on network changes. Detach
    # the exact socket under the lock before interrupting its pending reads.
    change('\tudpSize      int\n', '')
    change('\tdone         chan struct{}\n',
           '\tdone         chan struct{}\n\topening      chan struct{}\n\tcancelOpen   context.CancelFunc\n')
    change('\t\tudpSize:          2048,\n', '')
    change('''\tdefer t.access.Unlock()
\tclose(t.done)
\tt.done = make(chan struct{})
\treturn nil''', '''\tconn, cancel := t.conn, t.cancelOpen
\tt.conn, t.opening, t.cancelOpen = nil, nil, nil
\tclose(t.done)
\tt.done = make(chan struct{})
\tt.access.Unlock()
\tif cancel != nil {
\t\tcancel()
\t}
\tif conn != nil {
\t\tconn.Close(os.ErrClosed)
\t}
\treturn nil''')
    change('\tcase <-t.done:\n\t\treturn nil, os.ErrClosed\n', '')

    # Use one fixed receive buffer per open upstream. A larger EDNS request
    # must neither race the reader nor invalidate other requests on the socket.
    change('''\tt.access.Lock()
\tif edns0Opt := message.IsEdns0(); edns0Opt != nil {
\t\tif udpSize := int(edns0Opt.UDPSize()); udpSize > t.udpSize {
\t\t\tt.udpSize = udpSize
\t\t\tclose(t.done)
\t\t\tt.done = make(chan struct{})
\t\t}
\t}
\tt.access.Unlock()
''', '')
    change('''\tfor {
\t\tbuffer := buf.NewSize(t.udpSize)
\t\t_, err := buffer.ReadOnceFrom(conn)
\t\tif err != nil {
\t\t\tbuffer.Release()''', '''\tvar packet [65535]byte
\tfor {
\t\tn, err := conn.Read(packet[:])
\t\tif err != nil {''')
    change('err = message.Unpack(buffer.Bytes())\n\t\tbuffer.Release()', 'err = message.Unpack(packet[:n])')

    # Reserve the socket inside open(), not later when publishing a DNS ID.
    # Otherwise a concurrent timeout can close a just-acquired socket. Retire
    # an idle socket on timeout so an unreachable upstream can be redialled.
    change('\tqueryId   uint16\n', '\tqueryId   uint16\n\tpending   int // guarded by UDPTransport.access\n')
    start = source.index('func (t *UDPTransport) open(')
    end = source.index('func (t *UDPTransport) recvLoop(', start)
    source = source[:start] + OPEN + source[end:]
    change('\tbuffer := buf.NewSize(1 + message.Len())', '''\tvar canceled error
\tdefer func() {
\t\tt.access.Lock()
\t\tconn.pending--
\t\tdiscard := canceled != nil && conn.pending == 0 && t.conn == conn
\t\tif discard {
\t\t\tt.conn = nil
\t\t}
\t\tt.access.Unlock()
\t\tif discard {
\t\t\tconn.Close(canceled)
\t\t}
\t}()
\tbuffer := buf.NewSize(1 + message.Len())''')
    change('conn.Close(ctx.Err())\n\t\treturn nil, ctx.Err()', 'canceled = ctx.Err()\n\t\treturn nil, canceled')
    change('\t\tclose(c.done)\n\t})\n\tc.Conn.Close()', '\t\tclose(c.done)\n\t\tc.Conn.Close()\n\t})')
    path.write_bytes(source.encode())


# The only caller of DialContext owns opening until it returns. Close
# invalidates its generation immediately, even for a slow or uncancellable
# dialer. A waiter must not carry a request across a network reset.
OPEN = '''func (t *UDPTransport) open(ctx context.Context) (*dnsConnection, error) {
\tt.access.Lock()
\tepoch := t.done
\tfor {
\t\tif t.done != epoch {
\t\t\tt.access.Unlock()
\t\t\treturn nil, os.ErrClosed
\t\t}
\t\tif err := ctx.Err(); err != nil {
\t\t\tt.access.Unlock()
\t\t\treturn nil, err
\t\t}
\t\tif active := t.conn; active != nil {
\t\t\tselect {
\t\t\tcase <-active.done:
\t\t\t\tt.conn = nil
\t\t\tdefault:
\t\t\t\tactive.pending++
\t\t\t\tt.access.Unlock()
\t\t\t\treturn active, nil
\t\t\t}
\t\t}
\t\twaiting := t.opening
\t\tif waiting == nil {
\t\t\tbreak
\t\t}
\t\tt.access.Unlock()
\t\tselect {
\t\tcase <-ctx.Done():
\t\t\treturn nil, ctx.Err()
\t\tcase <-epoch:
\t\t\treturn nil, os.ErrClosed
\t\tcase <-waiting:
\t\t}
\t\tt.access.Lock()
\t}
\topening := make(chan struct{})
\tdialCtx, cancel := context.WithCancel(ctx)
\tt.opening, t.cancelOpen = opening, cancel
\tt.access.Unlock()

\tconn, err := t.dialer.DialContext(dialCtx, N.NetworkUDP, t.serverAddr)
\tcancel()
\tt.access.Lock()
\tclose(opening)
\tif epoch != t.done {
\t\terr = os.ErrClosed
\t} else {
\t\tt.opening, t.cancelOpen = nil, nil
\t\tif err == nil {
\t\t\terr = ctx.Err()
\t\t}
\t}
\tif err != nil {
\t\tt.access.Unlock()
\t\tif conn != nil {
\t\t\tconn.Close()
\t\t}
\t\treturn nil, err
\t}
\tdnsConn := &dnsConnection{
\t\tConn:      conn,
\t\tpending:   1,
\t\tdone:      make(chan struct{}),
\t\tcallbacks: make(map[uint16]*dnsCallback),
\t}
\tt.conn = dnsConn
\tt.access.Unlock()
\tgo t.recvLoop(dnsConn)
\treturn dnsConn, nil
}

'''
